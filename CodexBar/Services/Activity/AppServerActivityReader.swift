import Foundation
import os

nonisolated struct ActivityUpdate {
    enum Phase {
        case bootstrapStart
        case snapshotEvents
        case bootstrapEnd
        case live
        case sourceUnavailable
        case lifecycleChanged
    }

    let revision: UInt64
    let phase: Phase
    let graph: ActivityTaskGraph
    let transitions: [ActivityTransition]
    let terminalEvents: [ActivityTerminalEvent]
    let backfilledTasks: Set<ActivityTaskKey>
    var isComplete = true
    let recoveryID: UUID
}

nonisolated enum ActivityEventDrainResult: Sendable {
    case update(ActivityUpdate)
    case sourceUnavailable
    case cancelled
}

/// 连接和解析状态只由这个 actor 访问, 界面只接收任务快照和本轮变化
actor AppServerActivityReader {
    /// 只排除已确认无需采集的来源, 缺失或未知来源继续正常处理
    private static let ignoredThreadSources: Set<String> = ["thread_title"]

    private var taskGraph = ActivityTaskGraph()
    private var revision: UInt64 = 0
    private var latestUpdate: ActivityUpdate?
    private var isReconciliationComplete = false
    private let onConnectionFailure: @MainActor @Sendable (any Error) -> Void
    private let onAccountChange: @MainActor @Sendable (AccountChange) -> Void
    private var pendingAccountChange: AccountChange?
    private let onBatch: @MainActor @Sendable (ActivityUpdate) -> Void
    private let socketURL: URL
    private let logStorage: AppServerLogStore?
    private let tokenUsageHistory: TokenUsageHistoryStore
    private let activityDataRecorder: ActivityDataRecorder
    private var session: AppServerSession?
    private var connectedAt = Date.distantFuture
    private var reducer = AppServerActivityReducer()
    private var subscribed = Set<String>()
    private var ignoredThreads = Set<String>()
    private var loop: Task<Void, Never>?
    private var storageTask: Task<Void, Never>?
    private var tokenUsageRefreshTask: Task<Void, Error>?
    private var generation = 0
    private var reconciledAt = Date.distantPast
    private var lastTokenUsageRefresh = Date.distantPast
    private var isRunning = false
    private var isStopping = false
    private var stopWaiters: [CheckedContinuation<Bool, Never>] = []
    private var stateChanged = false
    private var lastPublished = Date.distantPast
    private var isTokenUsageWriter = false
    private var writerRetryAfter = Date.distantPast
    private var drainWaiters: [DrainWaiter] = []
    private var recoveryID = UUID()
    private var pendingEvents: [(event: ActivityDataRecord, bytes: Int)] = []
    private var pendingPublication: [ActivityDataRecord] = []
    private var pendingSamples: [(sample: TokenUsageSample, bytes: Int)] = []
    private var pendingStorageBytes = 0
    private var deferredNotifications: [ActivityInput] = []
    private var verifiedTurns: [ActivityTurnReference: Date] = [:]
    private var turnScans: [String: TurnScan] = [:]
    private var turnRevisions: [ActivityTurnReference: Int] = [:]
    private let backfill: AppServerActivityBackfill
    private var backfillTask: Task<Void, Never>?
    private var backfillEpoch = UUID()
    private var backfillScans: [ActivityTurnReference: BackfillScan] = [:]
    private var backfillRoots = Set<ActivityTurnReference>()
    private var backfillThreads: [String: Date] = [:]
    private var liveStartedTurns = Set<ActivityTurnReference>()
    private var tokenUsageRestorations: [String: Task<Void, Never>] = [:]

    private struct TurnScan {
        var targets: Set<String>
        var cursor: String?
        var exhausted = false
        var visitedCursors = Set<String>()
    }

    private struct ReadCheckpoint {
        let started = Date()
        let threadRevision: Int
        let turns: [ActivityTurnReference: Int]
        var lifecycleID: UUID?
    }

    private struct ThreadLifecycleChange {
        let id = UUID()
        var kind: ActivityInput.Kind?
    }

    private enum ReadInvalidated: Error { case lifecycle }

    private var lifecycleChanges: [String: ThreadLifecycleChange] = [:]
    private var discoveryRevision = 0

    private struct DrainWaiter {
        let recoveryID: UUID
        let continuation: CheckedContinuation<ActivityEventDrainResult, Never>
    }

    private struct BackfillScan {
        let id = UUID()
        var completed = false
        let createdAt = Date()
        var cursor: String?
        var limit = 20
        var visitedCursors = Set<String>()
        var failures = 0
        var retryAfter = Date.distantPast
        var checkedAt = Date.distantPast
    }

    private var threadChecks: [String: ThreadCheck] = [:]
    private var revisions: [String: Int] = [:]
    private var preparingThread: String?
    private var invalidThreads = Set<String>()
    private var storageRetryAfter = Date.distantPast
    private var historyRecordingPause: LogDuration?
    private var tokenUsageRetryAfter = Date.distantPast
    private let maximumPendingEvents: Int
    private let maximumPendingBytes: Int
    private let maximumLoadedPages: Int
    private let reconciliationTimeout: TimeInterval
    private let discoveryInterval: TimeInterval
    private let reconciliationClock: @Sendable () -> ContinuousClock.Instant
    private let waitBeforeReconnect: @Sendable (Duration) async throws -> Void

    init(
        socketURL: URL = CodexPaths.appServerSocket(),
        logStorage: AppServerLogStore?,
        tokenUsageHistory: TokenUsageHistoryStore = TokenUsageHistoryStore(),
        activityDataRecorder: ActivityDataRecorder = ActivityDataRecorder(),
        maximumPendingEvents: Int = 4096,
        maximumPendingBytes: Int = 8 * 1024 * 1024,
        maximumLoadedPages: Int = 100,
        reconciliationTimeout: TimeInterval = 30,
        discoveryInterval: TimeInterval = 2,
        reconciliationClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        waitBeforeReconnect: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        onConnectionFailure: @escaping @MainActor @Sendable (any Error) -> Void = { _ in },
        onAccountChange: @escaping @MainActor @Sendable (AccountChange) -> Void = { _ in },
        onBatch: @escaping @MainActor @Sendable (ActivityUpdate) -> Void
    ) {
        self.socketURL = socketURL
        backfill = AppServerActivityBackfill(socketURL: socketURL, logStorage: logStorage)
        self.logStorage = logStorage
        self.tokenUsageHistory = tokenUsageHistory
        self.activityDataRecorder = activityDataRecorder
        self.maximumPendingEvents = maximumPendingEvents
        self.maximumPendingBytes = maximumPendingBytes
        self.maximumLoadedPages = maximumLoadedPages
        self.reconciliationTimeout = reconciliationTimeout
        self.discoveryInterval = discoveryInterval
        self.reconciliationClock = reconciliationClock
        self.waitBeforeReconnect = waitBeforeReconnect
        self.onConnectionFailure = onConnectionFailure
        self.onAccountChange = onAccountChange
        self.onBatch = onBatch
    }

    // MARK: - 采集启停与恢复

    func start() {
        guard !isRunning, !isStopping else { return }
        isRunning = true
        generation += 1
        let current = generation
        startStorageWorker()
        loop = Task { [weak self] in await self?.run(generation: current) }
    }

    @discardableResult
    func stop() async -> Bool {
        if isStopping {
            return await withCheckedContinuation { stopWaiters.append($0) }
        }
        isStopping = true
        var saved = false
        defer {
            isStopping = false
            let waiters = stopWaiters
            stopWaiters.removeAll()
            for waiter in waiters {
                waiter.resume(returning: saved)
            }
        }
        isRunning = false
        generation += 1
        tokenUsageRefreshTask?.cancel()
        let previous = loop
        previous?.cancel()
        loop = nil
        session?.closeImmediately()
        session = nil
        subscribed.removeAll()
        await previous?.value
        pendingPublication.removeAll()
        clearConnectionTracking()
        if storageTask == nil, !pendingEvents.isEmpty || !pendingSamples.isEmpty {
            startStorageWorker()
        }
        // App 退出时给已收到的记录留出写盘时间, 超时就结束等待
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while storageTask != nil, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(10))
        }
        saved = storageTask == nil && pendingEvents.isEmpty && pendingSamples.isEmpty
        storageTask?.cancel()
        completeDrains(.cancelled)
        return saved
    }

    /// 每个调用方都要等到请求发出后开始的一轮读取结束
    /// 同一次恢复只补查尚未成功的线程, 下一次恢复再全部核对
    func drainForRecovery(generation: UUID) async -> ActivityEventDrainResult {
        guard isRunning, !Task.isCancelled else { return .cancelled }
        guard session != nil else { return .sourceUnavailable }
        let result = await withCheckedContinuation {
            drainWaiters.append(DrainWaiter(recoveryID: generation, continuation: $0))
        }
        return Task.isCancelled ? .cancelled : result
    }

    private func run(generation current: Int) async {
        var consecutiveFailures = 0
        var lastFailure: String?
        while isRunning, generation == current, !Task.isCancelled {
            do {
                if session == nil {
                    try await connect(generation: current)
                }
                try await consumeAvailable(generation: current)
                if !drainWaiters.isEmpty || Date().timeIntervalSince(reconciledAt) >= discoveryInterval {
                    // 先取走本轮的等待者, 读取期间新来的请求留给下一轮
                    let waiters = drainWaiters
                    drainWaiters.removeAll()
                    let requestedRecovery = waiters.last?.recoveryID
                    let forced = requestedRecovery != nil && requestedRecovery != recoveryID
                    if forced, let requestedRecovery {
                        recoveryID = requestedRecovery
                    }
                    do {
                        try await reconcile(bootstrap: false, forced: forced, recovering: requestedRecovery != nil, generation: current)
                        try await consumeAvailable(generation: current)
                        let result: ActivityEventDrainResult = if !isRunning || generation != current || Task.isCancelled {
                            .cancelled
                        } else if let latestUpdate {
                            .update(latestUpdate)
                        } else {
                            .sourceUnavailable
                        }
                        for waiter in waiters {
                            waiter.continuation.resume(returning: result)
                        }
                    } catch {
                        for waiter in waiters {
                            waiter.continuation.resume(returning: .sourceUnavailable)
                        }
                        throw error
                    }
                }
                scheduleBackfill(generation: current)
                consecutiveFailures = 0
                lastFailure = nil
                try await Task.sleep(for: .milliseconds(100))
            } catch is CancellationError {
                completeDrains(.cancelled)
                return
            } catch {
                let failure = "\(String(reflecting: type(of: error))):\(error.localizedDescription)"
                await recover(from: error, generation: current, recordsFailure: failure != lastFailure)
                lastFailure = failure
                let delays: [Duration] = [.seconds(3), .seconds(6), .seconds(12), .seconds(24), .seconds(60)]
                consecutiveFailures = min(consecutiveFailures + 1, delays.count)
                do {
                    try await waitBeforeReconnect(delays[consecutiveFailures - 1])
                } catch {
                    return
                }
            }
        }
    }

    private func connect(generation current: Int) async throws {
        // 在首批用量通知到达前先申请写入租约, 避免多个进程重复记账
        try acquireTokenUsageWriter(generation: current)
        isReconciliationComplete = false
        recoveryID = UUID()
        reducer.reconnect()
        reducer.setTokenUsageRecordingEnabled(isTokenUsageWriter && historyRecordingPause == nil)
        try checkGeneration(current)
        let connection = try AppServerSession(socketURL: socketURL, logStorage: logStorage, recordsConnectionAttempts: false)
        try connection.initialize(clientName: "codex_bar_activity", minimumVersion: CodexVersionReader.minimumAppServerVersion)
        session = connection
        // 连接探测失败时保留不可用状态, 只有握手和版本校验成功后才进入恢复展示
        await publish(.bootstrapStart)
        try checkGeneration(current)
        connectedAt = Date()
        try await reconcile(bootstrap: true, forced: true, generation: current)
        try checkGeneration(current)
        await publish(.bootstrapEnd)
    }

    private func acquireTokenUsageWriter(generation current: Int) throws {
        guard !isTokenUsageWriter, Date() >= writerRetryAfter else { return }
        do {
            if try tokenUsageHistory.acquireRecordingLease() {
                try checkGeneration(current)
                isTokenUsageWriter = true
                writerRetryAfter = .distantPast
                reducer.setTokenUsageRecordingEnabled(historyRecordingPause == nil)
            } else {
                writerRetryAfter = Date().addingTimeInterval(1)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if writerRetryAfter == .distantPast {
                logStorage?.recordFailure(method: "activity/storage", message: error.localizedDescription, connection: .init("activity"))
            }
            writerRetryAfter = Date().addingTimeInterval(1)
        }
    }

    private func recover(from error: Error, generation current: Int, recordsFailure: Bool) async {
        guard generation == current, isRunning else { return }
        if recordsFailure {
            logStorage?.recordFailure(method: "activity/connection", message: error.localizedDescription, connection: .init("activity"))
        }
        // 后续协议错误不能丢掉前面已取得的有效结果, 存储失败时保留队列供下一轮重试
        try? await publishPendingUpdates(generation: current)
        guard generation == current, isRunning else { return }
        completeDrains(.sourceUnavailable)
        session?.closeImmediately()
        session = nil
        subscribed.removeAll()
        clearConnectionTracking()
        if latestUpdate?.phase != .sourceUnavailable {
            await publish(.sourceUnavailable)
        }
        // 连续重试失败只发布一次不可用快照, 日志仍需区分断开和后续重连失败
        guard generation == current, isRunning else { return }
        await onConnectionFailure(error)
    }

    private func completeDrains(_ result: ActivityEventDrainResult) {
        let pending = drainWaiters
        drainWaiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(returning: result)
        }
    }

    private func clearConnectionTracking() {
        ignoredThreads.removeAll()
        deferredNotifications.removeAll()
        pendingAccountChange = nil
        verifiedTurns.removeAll()
        turnScans.removeAll()
        turnRevisions.removeAll()
        cancelBackfill()
        invalidThreads.removeAll()
        threadChecks.removeAll()
    }

    // MARK: - 已加载线程与轮次核对

    private func readBudget() -> AppServerRequestBudget {
        AppServerRequestBudget(deadline: Date().addingTimeInterval(reconciliationTimeout))
    }

    private func loadThreads(generation current: Int) async throws -> Set<String> {
        var loaded = Set<String>()
        var cursor: String?
        var cursors = Set<String>()
        for _ in 0 ..< maximumLoadedPages {
            let page = try await request(ActivityRequests.loadedThreads(cursor: cursor), generation: current)
            loaded.formUnion(page.data)
            guard loaded.count <= 10000 else { throw AppServerError.invalidServerResponse }
            guard let next = page.nextCursor else { return loaded }
            guard cursors.insert(next).inserted else { throw AppServerError.invalidServerResponse }
            cursor = next
        }
        // 不发布截断列表, 否则未读取的会话会被错误地当作已经卸载
        throw AppServerError.invalidServerResponse
    }

    private func loadCurrentThreads(generation current: Int) async throws -> Set<String>? {
        let discovery = discoveryRevision
        let discovered = try await loadThreads(generation: current)
        guard discovery == discoveryRevision else {
            isReconciliationComplete = false
            reconciledAt = Date()
            return nil
        }
        let loaded = discovered.filter { lifecycleChanges[$0]?.kind != .threadDeleted }
        for (id, change) in lifecycleChanges where !loaded.contains(id) && [.threadClosed, .threadArchived].contains(change.kind) {
            lifecycleChanges[id]?.kind = nil
        }
        return loaded
    }

    private func reconcile(bootstrap: Bool, forced: Bool, recovering: Bool = false, generation current: Int) async throws {
        let roundDeadline = ContinuousClock.now.advanced(by: .seconds(reconciliationTimeout))
        let discovery = discoveryRevision
        let discovered = try await AppServerRequestBudget.$current.withValue(readBudget()) {
            try await loadCurrentThreads(generation: current)
        }
        guard let loaded = discovered else {
            if !bootstrap {
                await publish(.lifecycleChanged)
            }
            return
        }
        let pending = Set(lifecycleChanges.filter { $0.value.kind != nil && $0.value.kind != .threadDeleted }.keys)
        pruneBackfill(now: Date())
        ignoredThreads.formIntersection(loaded)
        let knownActive = Set(reducer.states.keys.filter {
            reducer.states[$0]?.tracking == .live && reducer.states[$0]?.terminal == nil
                && reducer.threads[$0.threadID]?.status?.type != .notLoaded
        }.map(\.threadID))
        let now = reconciliationClock()
        // 历史关联保留补读资格, 只有实时依赖需要快速核对
        let liveDependencies = missingParentThreads(liveOnly: true)
        let parents = forced || recovering ? liveDependencies : missingParentThreads(liveOnly: false)
        let loadedOrActive = loaded.union(knownActive)
        let required = loadedOrActive.union(liveDependencies)
        let tracked = loadedOrActive.union(parents).union(backfillThreads.keys).union(pending)
        let candidates = tracked.subtracting(ignoredThreads).filter { id in
            guard lifecycleChanges[id]?.kind != .threadDeleted else { return false }
            let interval: TimeInterval = invalidThreads.contains(id) || knownActive.contains(id)
                || liveDependencies.contains(id) || reducer.threads[id]?.status?.type == .active ? 5 : 60
            guard !forced, let check = threadChecks[id] else { return true }
            if let retryAfter = check.retryAfter {
                return now >= retryAfter
            }
            if pending.contains(id) {
                return true
            }
            if recovering, !isThreadVerified(id) {
                return true
            }
            return now - check.checkedAt >= .seconds(interval)
        }.sorted {
            if pending.contains($0) != pending.contains($1) {
                return pending.contains($0)
            }
            if required.contains($0) != required.contains($1) {
                return required.contains($0)
            }
            if (threadChecks[$0] == nil) != (threadChecks[$1] == nil) {
                return threadChecks[$0] == nil
            }
            return (threadChecks[$0]?.checkedAt ?? now, $0) < (threadChecks[$1]?.checkedAt ?? now, $1)
        }
        // 分页发现和单个线程的请求各自限时, 避免正常响应的累计耗时被当作连接故障
        let slice = Duration.seconds(min(1, reconciliationTimeout))
        var deadline = ContinuousClock.now.advanced(by: slice)
        for id in candidates {
            try checkGeneration(current)
            if lifecycleChanges[id]?.kind != .threadDeleted {
                try await AppServerRequestBudget.$current.withValue(readBudget()) {
                    try await reconcileThread(id, loaded: loaded, bootstrap: bootstrap, forced: forced || (recovering && !isThreadVerified(id)), generation: current)
                }
            }
            if ContinuousClock.now >= deadline {
                // 恢复时如果本轮到期还没查完, 就先返回当前进度, 下轮继续核对剩余线程
                guard forced, bootstrap || ContinuousClock.now < roundDeadline else { break }
                try await consumeAvailable(generation: current)
                deadline = ContinuousClock.now.advanced(by: slice)
            }
        }
        reducer.maintain(loadedThreads: loaded.subtracting(ignoredThreads), now: Date())
        pruneBackfill(now: Date())
        subscribed.formIntersection(loaded)
        pruneReconciliationState(retaining: tracked.subtracting(ignoredThreads))
        reconciledAt = Date()
        try checkGeneration(current)
        isReconciliationComplete = discovery == discoveryRevision && loadedOrActive.subtracting(ignoredThreads).allSatisfy(isThreadVerified)
            && !lifecycleChanges.values.contains { $0.kind != nil && $0.kind != .threadDeleted }
            && !reducer.states.values.contains {
                $0.tracking == .live && $0.terminal == nil && ($0.rootThreadID == nil || $0.rootTurnID == nil)
            }
        if !bootstrap {
            await publish(.lifecycleChanged)
        }
    }

    private func missingParentThreads(liveOnly: Bool) -> Set<String> {
        Set(reducer.missingRootTurns(liveOnly: liveOnly).keys).union(reducer.missingSubagentParents(liveOnly: liveOnly))
    }

    private func pruneReconciliationState(retaining retained: Set<String>) {
        threadChecks = threadChecks.filter { retained.contains($0.key) }
        revisions = revisions.filter { retained.contains($0.key) }
        verifiedTurns = verifiedTurns.filter { reducer.states[$0.key] != nil && retained.contains($0.key.threadID) }
        turnScans = turnScans.filter { retained.contains($0.key) }
        turnRevisions = turnRevisions.filter { reducer.states[$0.key] != nil && retained.contains($0.key.threadID) }
        liveStartedTurns = liveStartedTurns.filter { reducer.states[$0] != nil }
        invalidThreads.formIntersection(retained)
        lifecycleChanges = lifecycleChanges.filter { reducer.threads[$0.key] != nil || retained.contains($0.key) }
    }

    private func isThreadVerified(_ id: String) -> Bool {
        guard let check = threadChecks[id] else { return false }
        return check.verifiedRevision == revisions[id, default: 0] && check.recoveryID == recoveryID
    }

    private func reconcileThread(_ id: String, loaded: Set<String>, bootstrap: Bool, forced: Bool, generation current: Int) async throws {
        guard !ignoredThreads.contains(id) else { return }
        let checkpoint = ReadCheckpoint(threadRevision: revisions[id, default: 0], turns: turnRevisions, lifecycleID: lifecycleChanges[id]?.id)
        let reverting = lifecycleChanges[id]?.kind == .threadReverted
        let active = Set(reducer.states.keys.filter {
            $0.threadID == id && reducer.states[$0]?.tracking == .live && reducer.states[$0]?.terminal == nil
        }.map(\.turnID))
        var remaining = reconciliationTargets(id, active: active, liveOnly: forced)
        let newSubscription = !subscribed.contains(id)
        preparingThread = newSubscription ? id : nil
        defer { preparingThread = nil }
        var covered = false
        var failed = true
        do {
            let thread = try await readThread(id, loaded: loaded, checkpoint: checkpoint, generation: current)
            if ignoreIfNeeded(thread) {
                return
            }
            let first = try await request(ActivityRequests.turns(id, limit: 10), generation: current)
            try await applySnapshot(thread: thread, turns: first.data, checkpoint: checkpoint, bootstrap: bootstrap || newSubscription)
            remaining.subtract(first.data.map(\.id))
            if [.threadClosed, .threadArchived].contains(lifecycleChanges[id]?.kind) {
                lifecycleChanges[id]?.kind = nil
            }
            // 首个小页建立轮次身份后立即处理通知, 避免后续分页查询延迟实时事件
            preparingThread = nil
            consumeDeferred(for: id)
            try checkLifecycle(id, checkpoint: checkpoint)
            if newSubscription {
                restoreTokenUsage(threadID: id, generation: current)
            }
            scheduleHistoryTargets(threadID: id, turns: first.data, joined: newSubscription)
            try await publishPendingUpdates(generation: current)
            let result = try await readRemainingTurns(
                thread: thread, remaining: remaining, firstCursor: first.nextCursor, checkpoint: checkpoint,
                bootstrap: bootstrap || newSubscription, forced: forced, generation: current
            )
            remaining = result.remaining
            try checkLifecycle(id, checkpoint: checkpoint)
            if reverting, result.exhausted {
                reducer.retireTurns(threadID: id, turnIDs: remaining, removed: true)
                backfillScans = backfillScans.filter { $0.key.threadID != id || !remaining.contains($0.key.turnID) }
                remaining.removeAll()
            }
            markMissingTurns(id, remaining: remaining.intersection(active), exhausted: result.exhausted, checkpoint: checkpoint)
            let unchanged = checkpoint.threadRevision == revisions[id, default: 0]
            if unchanged {
                invalidThreads.remove(id)
                finishBackfillDiscovery(threadID: id, turns: first.data, remaining: remaining)
                if remaining.isEmpty {
                    lifecycleChanges[id]?.kind = nil
                }
            }
            if invalidThreads.contains(id) {
                reducer.invalidateThread(id)
            }
            let historyOnly = !loaded.contains(id) && reducer.states.filter { $0.key.threadID == id }.values.allSatisfy { $0.tracking != .live }
            covered = unchanged && remaining.isDisjoint(with: active) && (thread.status?.type != .notLoaded || historyOnly)
            failed = (thread.status?.type == .notLoaded && !historyOnly) || (result.exhausted && !remaining.isDisjoint(with: active))
            try await publishPendingUpdates(generation: current)
        } catch where error is ReadInvalidated || (checkpoint.lifecycleID != lifecycleChanges[id]?.id
            && (error as? AppServerError)?.isTransportFailure != true) {
            consumeDeferred(for: id)
            applyLifecycleChange(id)
            return
        } catch AppServerError.invalidResponsePayload {
            consumeDeferred(for: id)
            invalidateThread(id, method: "activity/thread")
        } catch let error as AppServerError where error.isThreadUnavailable(for: id)
            || (!error.isTransportFailure && !error.isProtocolOrParameterFailure) {
            handleUnavailableThread(id)
        } catch {
            consumeDeferred(for: id)
            throw error
        }
        try checkGeneration(current)
        guard checkpoint.lifecycleID == lifecycleChanges[id]?.id else { return }
        let now = reconciliationClock()
        var check = threadChecks[id] ?? ThreadCheck(checkedAt: now)
        check.record(verifiedRevision: covered ? checkpoint.threadRevision : nil, failed: failed, recoveryID: recoveryID, now: now)
        threadChecks[id] = check
    }

    private func handleUnavailableThread(_ id: String) {
        reducer.invalidateThread(id)
        verifiedTurns = verifiedTurns.filter { $0.key.threadID != id }
        turnScans[id] = nil
        subscribed.remove(id)
        consumeDeferred(for: id)
    }

    private func reconciliationTargets(_ id: String, active: Set<String>, liveOnly: Bool) -> Set<String> {
        var targets = active.union(reducer.missingRootTurns(liveOnly: liveOnly)[id] ?? [])
        if lifecycleChanges[id]?.kind == .threadReverted {
            targets.formUnion(reducer.states.filter {
                $0.key.threadID == id && $0.value.tracking != .removed && $0.value.terminal == nil
            }.keys.map(\.turnID))
            targets.formUnion(backfillScans.filter { $0.key.threadID == id && !$0.value.completed }.keys.map(\.turnID))
        }
        return targets
    }

    private func markMissingTurns(_ id: String, remaining: Set<String>, exhausted: Bool, checkpoint: ReadCheckpoint) {
        for turnID in remaining {
            let key = ActivityTurnReference(threadID: id, turnID: turnID)
            guard checkpoint.turns[key, default: 0] == turnRevisions[key, default: 0], reducer.states[key]?.terminal == nil else { continue }
            verifiedTurns[key] = nil
            reducer.states[key]?.readStatus = exhausted ? .notFound : .unavailable
        }
    }

    private func readThread(_ id: String, loaded: Set<String>, checkpoint: ReadCheckpoint, generation current: Int) async throws -> ActivityThread {
        let newSubscription = !subscribed.contains(id)
        let read: ActivityThreadRead = try await request(ActivityRequests.thread(id), generation: current)
        if checkpoint.lifecycleID != lifecycleChanges[id]?.id, reducer.threads[id] == nil {
            // 用旧响应补齐暂存事件的线程身份, 随后重新应用关闭或回退状态
            reducer.threads[id] = read.thread
            consumeDeferred(for: id)
            applyLifecycleChange(id)
        }
        try checkLifecycle(id, checkpoint: checkpoint)
        var thread = read.thread
        if ignoreIfNeeded(thread) {
            return thread
        }
        if loaded.contains(id), newSubscription, thread.status?.type != .notLoaded {
            let joined: ActivityThreadResume = try await request(ActivityRequests.subscribe(id), generation: current)
            try checkLifecycle(id, checkpoint: checkpoint)
            thread = joined.thread
            if ignoreIfNeeded(thread) {
                return thread
            }
            subscribed.insert(id)
        }
        if newSubscription {
            reducer.threads[id] = thread
        }
        return thread
    }

    private func readRemainingTurns(
        thread: ActivityThread, remaining initial: Set<String>, firstCursor: String?, checkpoint: ReadCheckpoint,
        bootstrap: Bool, forced: Bool, generation current: Int
    ) async throws -> (remaining: Set<String>, exhausted: Bool) {
        let id = thread.id
        var remaining = initial
        var scan = turnScans[id] ?? TurnScan(targets: remaining, cursor: firstCursor)
        if !remaining.isSubset(of: scan.targets), scan.exhausted {
            scan = TurnScan(targets: remaining, cursor: firstCursor)
        }
        // 扫描期间新增的目标留给后续一轮, 不将正在推进的游标退回首页
        let pendingTargets = remaining.subtracting(scan.targets)
        turnScans[id] = scan
        for _ in 0 ..< (forced ? 8 : 1) {
            guard !remaining.isEmpty, !scan.exhausted, let cursor = scan.cursor else { break }
            let pageCheckpoint = ReadCheckpoint(threadRevision: checkpoint.threadRevision, turns: turnRevisions, lifecycleID: checkpoint.lifecycleID)
            let page = try await request(ActivityRequests.turns(id, limit: 100, cursor: cursor), generation: current)
            try checkLifecycle(id, checkpoint: checkpoint)
            guard page.nextCursor != cursor, page.nextCursor.map({ !scan.visitedCursors.contains($0) }) ?? true else {
                throw AppServerError.invalidServerResponse
            }
            scan.visitedCursors.insert(cursor)
            try await applySnapshot(thread: thread, turns: page.data, checkpoint: pageCheckpoint, bootstrap: bootstrap)
            scheduleHistoryTargets(threadID: id, turns: page.data, joined: false)
            remaining.subtract(page.data.map(\.id))
            scan.cursor = page.nextCursor
            scan.exhausted = page.nextCursor == nil
            turnScans[id] = scan
            try await publishPendingUpdates(generation: current)
            try checkLifecycle(id, checkpoint: checkpoint)
        }
        if scan.cursor == nil {
            scan.exhausted = true
        }
        if scan.exhausted, !pendingTargets.isDisjoint(with: remaining) {
            scan = TurnScan(targets: remaining, cursor: firstCursor)
        }
        turnScans[id] = remaining.isEmpty ? nil : scan
        return (remaining, scan.exhausted)
    }

    private func checkLifecycle(_ id: String, checkpoint: ReadCheckpoint) throws {
        guard checkpoint.lifecycleID == lifecycleChanges[id]?.id else { throw ReadInvalidated.lifecycle }
    }

    private func applySnapshot(thread: ActivityThread, turns: [ActivityTurn], checkpoint: ReadCheckpoint, bootstrap: Bool) async throws {
        try checkLifecycle(thread.id, checkpoint: checkpoint)
        let threadChanged = checkpoint.threadRevision != revisions[thread.id, default: 0]
        let changedTurns = Set(turns.filter { turn in
            let key = ActivityTurnReference(threadID: thread.id, turnID: turn.id)
            return checkpoint.turns[key, default: 0] != turnRevisions[key, default: 0]
        }.map(\.id))
        let events = reducer.reconcile(
            thread: thread, turns: turns, now: Date(), bootstrap: bootstrap,
            preservingThreadState: threadChanged, preservingTurns: changedTurns
        )
        if !threadChanged {
            for turn in turns where !changedTurns.contains(turn.id) {
                verifiedTurns[ActivityTurnReference(threadID: thread.id, turnID: turn.id)] = checkpoint.started
            }
        }
        if !events.isEmpty {
            await publish(.snapshotEvents, events: events)
            try checkLifecycle(thread.id, checkpoint: checkpoint)
        }
    }

    // MARK: - 历史回填与用量恢复

    private func finishBackfillDiscovery(threadID: String, turns: [ActivityTurn], remaining: Set<String>) {
        guard !turns.isEmpty, remaining.isEmpty, turns.allSatisfy({
            let state = reducer.states[ActivityTurnReference(threadID: threadID, turnID: $0.id)]
            return state?.readStatus == .complete || state?.tracking == .historyOnly
        }) else { return }
        // 轮次身份已交给 reducer 和补查队列, 不再为历史发现单独轮询会话
        backfillThreads[threadID] = nil
    }

    private func pruneBackfill(now: Date) {
        let cutoff = now.addingTimeInterval(-ActivityRetention.window)
        backfillScans = backfillScans.filter {
            reducer.states[$0.key] != nil || (!$0.value.completed && $0.value.createdAt > cutoff)
        }
        backfillRoots = backfillRoots.filter { reducer.states[$0] != nil || backfillScans[$0] != nil }
        backfillThreads = backfillThreads.filter { $0.value > cutoff }
    }

    private func cancelBackfill() {
        backfillEpoch = UUID()
        backfillTask?.cancel()
        backfillTask = nil
        backfillScans.removeAll()
        backfillRoots.removeAll()
        backfillThreads.removeAll()
        liveStartedTurns.removeAll()
        for task in tokenUsageRestorations.values {
            task.cancel()
        }
        tokenUsageRestorations.removeAll()
    }

    private func restoreTokenUsage(threadID: String, generation current: Int) {
        guard tokenUsageRestorations[threadID] == nil else { return }
        let epoch = backfillEpoch
        tokenUsageRestorations[threadID] = Task { [weak self, tokenUsageHistory] in
            let result = try? await tokenUsageHistory.snapshot(threadID: threadID)
            guard let self else { return }
            await finishTokenUsageRestoration(result, threadID: threadID, epoch: epoch, generation: current)
        }
    }

    private func finishTokenUsageRestoration(_ snapshot: TokenUsageThreadSnapshot?, threadID: String, epoch: UUID, generation current: Int) {
        guard generation == current, backfillEpoch == epoch, isRunning else { return }
        tokenUsageRestorations[threadID] = nil
        if let snapshot {
            reducer.applyTokenUsage(snapshot)
            stateChanged = true
        }
    }

    private func scheduleHistoryTargets(threadID: String, turns: [ActivityTurn], joined: Bool) {
        guard lifecycleChanges[threadID]?.kind != .threadDeleted else { return }
        for turn in turns {
            let reference = ActivityTurnReference(threadID: threadID, turnID: turn.id)
            let state = reducer.states[reference]
            guard state?.tracking != .removed else { continue }
            let root = state.flatMap { state -> ActivityTurnReference? in
                guard let thread = state.rootThreadID, let turn = state.rootTurnID else { return nil }
                return ActivityTurnReference(threadID: thread, turnID: turn)
            }
            // 连接后已收到开始事件的轮次无需补读, 即使服务端没有提供开始时间
            let existedBeforeConnection = !liveStartedTurns.contains(reference) && (turn.startedAt.map { $0 < connectedAt } ?? true)
            let midTurn = joined && turn.status == .running && existedBeforeConnection
            guard existedBeforeConnection, midTurn || root.map({ backfillRoots.contains($0) }) == true else { continue }
            if midTurn, let root {
                backfillRoots.insert(root)
            }
            guard backfillScans[reference] == nil, backfillScans.count < 10000 else { continue }
            backfillScans[reference] = BackfillScan()
        }
    }

    private func scheduleBackfill(generation current: Int) {
        guard backfillTask == nil, session != nil else { return }
        for reference in backfillScans.keys {
            if let state = reducer.states[reference], let thread = state.rootThreadID, let turn = state.rootTurnID {
                backfillRoots.insert(ActivityTurnReference(threadID: thread, turnID: turn))
            }
        }
        for (reference, state) in reducer.states where backfillScans[reference] == nil && backfillScans.count < 10000 {
            guard state.tracking != .removed, lifecycleChanges[reference.threadID]?.kind != .threadDeleted,
                  !liveStartedTurns.contains(reference), state.startedAt.map({ $0 < connectedAt }) ?? true,
                  let thread = state.rootThreadID, let turn = state.rootTurnID,
                  backfillRoots.contains(ActivityTurnReference(threadID: thread, turnID: turn)) else { continue }
            backfillScans[reference] = BackfillScan()
        }
        guard let reference = backfillScans.keys.filter({
            guard let scan = backfillScans[$0] else { return false }
            return !scan.completed && scan.retryAfter <= Date() && lifecycleChanges[$0.threadID]?.kind != .threadReverted
        }).min(by: {
            (backfillScans[$0]!.checkedAt, backfillRoots.contains($0) ? 0 : 1, $0.threadID, $0.turnID)
                < (backfillScans[$1]!.checkedAt, backfillRoots.contains($1) ? 0 : 1, $1.threadID, $1.turnID)
        }), let scan = backfillScans[reference] else { return }
        backfillScans[reference]?.checkedAt = Date()
        let epoch = backfillEpoch
        backfillTask = Task { [weak self, backfill, reconciliationTimeout] in
            let result: Result<AppServerActivityBackfill.Page, Error>
            do {
                result = try await .success(backfill.readPage(
                    reference: reference, cursor: scan.cursor, limit: scan.limit, timeout: reconciliationTimeout
                ))
            } catch {
                result = .failure(error)
            }
            await self?.finishBackfill(result, reference: reference, scanID: scan.id, epoch: epoch, generation: current)
        }
    }

    private func finishBackfill(_ result: Result<AppServerActivityBackfill.Page, Error>, reference: ActivityTurnReference, scanID: UUID, epoch: UUID, generation current: Int) async {
        guard isRunning, generation == current, backfillEpoch == epoch else { return }
        defer {
            if backfillEpoch == epoch {
                backfillTask = nil
            }
        }
        guard !Task.isCancelled, var scan = backfillScans[reference], scan.id == scanID else { return }
        do {
            let page = try result.get()
            guard page.nextCursor.map({ !scan.visitedCursors.contains($0) }) ?? true else { throw AppServerError.invalidServerResponse }
            let events = reducer.historicalEvents(page.items, reference: reference, now: Date())
                + reducer.historicalTurnEvents(reference)
            try await activityDataRecorder.record(events: events)
            // 写盘时 actor 可以处理重连或取消, 返回后先确认仍是原来的扫描, 再推进游标
            guard isRunning, generation == current, backfillEpoch == epoch, !Task.isCancelled, backfillScans[reference]?.id == scanID else { return }
            for entry in page.items where entry.item.type == .subAgentActivity && entry.item.kind == "started" {
                if let child = entry.item.agentThreadID, lifecycleChanges[child]?.kind != .threadDeleted, backfillThreads.count < 10000 {
                    backfillThreads[child] = backfillThreads[child] ?? Date()
                }
            }
            scan.limit = page.limit
            if let cursor = scan.cursor {
                scan.visitedCursors.insert(cursor)
            }
            scan.cursor = page.nextCursor
            scan.failures = 0
            scan.completed = page.nextCursor == nil
            backfillScans[reference] = scan.completed ? BackfillScan(completed: true) : scan
            await publish(.lifecycleChanged)
        } catch {
            guard isRunning, generation == current, backfillEpoch == epoch, !Task.isCancelled, backfillScans[reference]?.id == scanID else { return }
            scan.failures += 1
            scan.retryAfter = Date().addingTimeInterval(scan.failures == 1 ? 5 : 15)
            let status = error as? AppServerError
            let oversized = if case .messageTooLarge = status {
                true
            } else {
                false
            }
            scan.completed = scan.failures >= 3 || status?.isProtocolOrParameterFailure == true || oversized
            backfillScans[reference] = scan.completed ? BackfillScan(completed: true) : scan
            if let logStorage {
                let message: String = if logStorage.privacy.trackThreadsAndCheckRedaction(nil, threadID: reference.threadID) {
                    if case let .serverError(rpc) = status {
                        rpc.code.map { "JSON-RPC error \($0)" } ?? "JSON-RPC error"
                    } else {
                        "\(type(of: error)) (\((error as NSError).code))"
                    }
                } else {
                    error.localizedDescription
                }
                logStorage.recordFailure(method: "activity/backfill", message: message, connection: .init("activity/backfill"))
            }
        }
    }

    // MARK: - 实时请求与推送

    private func consumeDeferred(for id: String) {
        guard reducer.threads[id] != nil else { return }
        let pending = deferredNotifications.filter { ($0.params.threadID ?? $0.params.thread?.id) == id }
        deferredNotifications.removeAll { ($0.params.threadID ?? $0.params.thread?.id) == id }
        for notification in pending {
            consume(notification)
        }
    }

    /// RPC 响应与推送共用连接, 等待期间也要处理推送
    /// 每次让出 actor 后都要核对连接是否已更换
    private func request<Response>(_ request: AppServerRequest<Response>, generation current: Int) async throws -> Response {
        try checkGeneration(current)
        guard let connection = session else { throw AppServerError.serverConnectionClosed }
        let pending = try connection.beginRequest(request.method, params: request.params ?? [:])
        var received = false
        do {
            while true {
                try checkGeneration(current)
                switch try connection.poll(pending) {
                case .waiting:
                    try await Task.sleep(for: .milliseconds(10))
                case let .event(data):
                    try consume(data)
                    try await publishPendingUpdates(generation: current, force: false)
                    await Task.yield()
                case let .response(object):
                    received = true
                    return try AppServerRPC.decode(object, as: Response.self)
                }
            }
        } catch {
            if !received {
                connection.fail(pending, error: error)
            }
            throw error
        }
    }

    private func checkGeneration(_ current: Int) throws {
        try AppServerRequestBudget.checkCurrent()
        guard generation == current, isRunning else { throw CancellationError() }
    }

    private func consume(_ data: Data) throws {
        let method = try JSONDecoder().decode(MethodEnvelope.self, from: data).method
        if let change = AccountChange(method: method) {
            pendingAccountChange = change.merging(pendingAccountChange)
            return
        }
        guard AppServerActivityProtocol.kind(for: method).category != .ignored else { return }
        let notification: ActivityInput
        do {
            notification = try JSONDecoder().decode(ActivityInput.self, from: data)
        } catch is DecodingError {
            guard let threadID = AppServerActivityProtocol.recoveryThreadID(from: data) else { throw AppServerError.invalidServerResponse }
            guard !ignoredThreads.contains(threadID) else { return }
            invalidateThread(threadID, method: method)
            return
        }
        let id = notification.params.threadID ?? notification.params.thread?.id
        if let thread = notification.params.thread, ignoreIfNeeded(thread) {
            return
        }
        if let id, ignoredThreads.contains(id) {
            return
        }
        if notification.kind.isThreadLifecycleChange, let id {
            consumeLifecycleChange(notification.kind, threadID: id)
            return
        }
        if let id, preparingThread != id {
            expediteRetry(for: notification, threadID: id)
        }
        if let id, preparingThread == id || (reducer.threads[id] == nil && notification.params.thread == nil) {
            guard deferredNotifications.count < 4096 else { throw AppServerError.invalidServerResponse }
            deferredNotifications.append(notification)
            return
        }
        consume(notification)
    }

    private func consumeLifecycleChange(_ kind: ActivityInput.Kind, threadID id: String) {
        discoveryRevision &+= 1
        guard reducer.threads[id] != nil || preparingThread == id || backfillThreads[id] != nil
            || backfillScans.keys.contains(where: { $0.threadID == id }) else { return }
        consumeDeferred(for: id)
        let previousKind = lifecycleChanges[id]?.kind
        let effectiveKind: ActivityInput.Kind = if kind == .threadDeleted || previousKind == .threadDeleted {
            .threadDeleted
        } else if kind == .threadReverted || previousKind == .threadReverted {
            .threadReverted
        } else {
            kind
        }
        lifecycleChanges[id] = ThreadLifecycleChange(kind: effectiveKind)
        revisions[id, default: 0] += 1
        verifiedTurns = verifiedTurns.filter { $0.key.threadID != id }
        turnScans[id] = nil
        if kind != .threadReverted {
            subscribed.remove(id)
        }
        if effectiveKind == .threadDeleted {
            backfillScans = backfillScans.filter { $0.key.threadID != id }
            backfillRoots = backfillRoots.filter { $0.threadID != id }
            backfillThreads[id] = nil
        } else if effectiveKind == .threadReverted {
            for reference in backfillScans.keys where reference.threadID == id && backfillScans[reference]?.completed == false {
                backfillScans[reference] = BackfillScan()
            }
        }
        applyLifecycleChange(id)
        // 线程回退后仍需核对, 期间收到关闭或归档通知时先停止实时跟踪
        if effectiveKind == .threadReverted, kind == .threadClosed || kind == .threadArchived {
            reducer.threads[id]?.status = ActivityThreadStatus(type: .notLoaded)
            reducer.retireTurns(threadID: id, removed: false)
        }
        isReconciliationComplete = false
        stateChanged = true
        reconciledAt = .distantPast
        threadChecks[id]?.expedite(at: reconciliationClock())
    }

    private func applyLifecycleChange(_ id: String) {
        guard let kind = lifecycleChanges[id]?.kind else { return }
        if kind == .threadReverted {
            reducer.suspendThread(id)
        } else {
            reducer.threads[id]?.status = ActivityThreadStatus(type: .notLoaded)
            reducer.retireTurns(threadID: id, removed: kind == .threadDeleted)
        }
    }

    private func expediteRetry(for notification: ActivityInput, threadID: String) {
        guard threadChecks[threadID]?.retryAfter != nil else { return }
        let hasActivity: Bool = switch notification.kind {
        case .threadDiscovered: notification.params.thread?.status?.type == .active
        case .threadStatusChanged: notification.params.status?.type == .active
        case .turnStarted, .turnFinished: notification.params.turn?.id.isEmpty == false
        case .itemStarted, .itemFinished, .usageUpdated, .replyProgress, .reasoningProgress, .reasoningSummaryProgress, .commandProgress:
            notification.params.turnID?.isEmpty == false
        default: false
        }
        guard hasActivity else { return }
        let now = reconciliationClock()
        // 有效活动可提前触发单线程探测, 重复通知不重置失败预算, 且仍遵守最小重试间隔
        threadChecks[threadID]?.expedite(at: now)
        if let retryAfter = threadChecks[threadID]?.retryAfter, retryAfter <= now {
            reconciledAt = .distantPast
        }
    }

    private func ignoreIfNeeded(_ thread: ActivityThread) -> Bool {
        guard let source = thread.threadSource, Self.ignoredThreadSources.contains(source) else { return ignoredThreads.contains(thread.id) }
        ignoredThreads.insert(thread.id)
        invalidThreads.remove(thread.id)
        deferredNotifications.removeAll { ($0.params.threadID ?? $0.params.thread?.id) == thread.id }
        return true
    }

    private func consume(_ notification: ActivityInput) {
        stateChanged = true
        recordStateChange(notification)
        let events = reducer.consume(notification, now: Date())
        if let id = notification.params.threadID ?? notification.params.thread?.id, lifecycleChanges[id]?.kind == .threadDeleted {
            applyLifecycleChange(id)
        }
        pendingPublication += events
        if let id = notification.params.threadID ?? notification.params.thread?.id, invalidThreads.contains(id) {
            reducer.invalidateThread(id)
        }
        let samples = reducer.takeTokenUsageSamples()
        enqueueHistory(events: events, samples: samples)
    }

    private func recordStateChange(_ notification: ActivityInput) {
        guard let id = notification.params.threadID ?? notification.params.thread?.id else { return }
        let previousRevision = revisions[id, default: 0]
        switch notification.kind {
        case .threadDiscovered, .threadStatusChanged, .turnStarted, .turnFinished,
             .commandApprovalRequested, .fileApprovalRequested, .permissionsRequested, .inputRequested, .userInputRequested, .requestResolved:
            revisions[id, default: 0] += 1
        case .itemStarted, .itemFinished:
            if notification.params.item?.affectsInputWait == true {
                revisions[id, default: 0] += 1
            }
        default: break
        }
        if previousRevision != revisions[id, default: 0] {
            isReconciliationComplete = false
        }
        if notification.kind == .turnStarted, let turn = notification.params.turn, turn.startedAt.map({ $0 >= connectedAt }) ?? true {
            liveStartedTurns.insert(ActivityTurnReference(threadID: id, turnID: turn.id))
        }
        if notification.kind == .turnStarted || notification.kind == .turnFinished, let turn = notification.params.turn {
            turnRevisions[ActivityTurnReference(threadID: id, turnID: turn.id), default: 0] += 1
        }
    }

    private func consumeAvailable(generation current: Int) async throws {
        try await publishPendingUpdates(generation: current)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(50))
        for _ in 0 ..< 256 {
            try checkGeneration(current)
            guard let data = try session?.nextEvent() else { break }
            try consume(data)
            try await publishPendingUpdates(generation: current, force: false)
            if ContinuousClock.now >= deadline {
                break
            }
        }
        try await publishPendingUpdates(generation: current)
    }

    // MARK: - 写入队列与快照发布

    private func startStorageWorker() {
        guard storageTask == nil else { return }
        let current = generation
        storageTask = Task { [weak self] in await self?.runStorage(generation: current) }
    }

    private func runStorage(generation current: Int) async {
        while isRunning, generation == current, !Task.isCancelled {
            do {
                try acquireTokenUsageWriter(generation: current)
                await retryStorage()
                try checkGeneration(current)
                await refreshTokenUsageHistory(generation: current)
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                break
            }
        }
        var failures = 0
        while !Task.isCancelled, failures < 3, !pendingEvents.isEmpty || !pendingSamples.isEmpty {
            do {
                try await persistPending()
            } catch {
                failures += 1
                recordStorageFailure(error)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        tokenUsageHistory.releaseRecordingLease()
        isTokenUsageWriter = false
        reducer.setTokenUsageRecordingEnabled(false)
        storageTask = nil
        // 上一次排空尚未结束时重新启用, 必须等旧写入确认后再启动下一轮
        if isRunning {
            startStorageWorker()
        }
    }

    /// 活动和用量分别写入, 只移除已经写成功的队首记录, 一个队列失败时另一个仍可前进
    private func persistPending() async throws {
        var failure: Error?
        do {
            for pending in pendingEvents.prefix(64) {
                try Task.checkCancellation()
                try await activityDataRecorder.record(event: pending.event)
                pendingEvents.removeFirst()
                pendingStorageBytes -= pending.bytes
            }
        } catch {
            failure = error
        }
        do {
            for pending in pendingSamples.prefix(64) {
                try Task.checkCancellation()
                let snapshot = try await tokenUsageHistory.record(pending.sample)
                reducer.applyTokenUsage(snapshot)
                stateChanged = true
                pendingSamples.removeFirst()
                pendingStorageBytes -= pending.bytes
            }
        } catch {
            failure = failure ?? error
        }
        if let failure {
            throw failure
        }
    }

    private func refreshTokenUsageHistory(generation current: Int) async {
        guard isTokenUsageWriter, pendingSamples.isEmpty, Date() >= tokenUsageRetryAfter,
              Date().timeIntervalSince(lastTokenUsageRefresh) >= 1 else { return }
        let refresh = Task { try await tokenUsageHistory.refreshPendingDates() }
        tokenUsageRefreshTask = refresh
        defer { tokenUsageRefreshTask = nil }
        do {
            try await refresh.value
            guard generation == current, isRunning, !Task.isCancelled else { return }
            tokenUsageRetryAfter = .distantPast
            lastTokenUsageRefresh = Date()
        } catch is CancellationError {
            return
        } catch {
            guard generation == current, isRunning else { return }
            if tokenUsageRetryAfter == .distantPast {
                logStorage?.recordFailure(method: "activity/storage", message: error.localizedDescription, connection: .init("activity"))
            }
            tokenUsageRetryAfter = Date().addingTimeInterval(1)
        }
    }

    private func publishPendingUpdates(generation current: Int, force: Bool = true) async throws {
        try checkGeneration(current)
        if let change = pendingAccountChange {
            pendingAccountChange = nil
            await onAccountChange(change)
            try checkGeneration(current)
        }
        guard stateChanged || !pendingPublication.isEmpty else { return }
        if !force, pendingPublication.isEmpty, Date().timeIntervalSince(lastPublished) < 0.1 {
            return
        }
        try checkGeneration(current)
        stateChanged = false
        lastPublished = Date()
        let events = pendingPublication
        pendingPublication.removeAll()
        if !events.isEmpty {
            await publish(.live, events: events)
        }
        await publish(.lifecycleChanged)
    }

    var lifecycleSnapshot: TurnLifecycleSnapshot {
        TurnLifecycleSnapshot(states: reducer.states, verifiedTurns: verifiedTurns)
    }

    private func publish(_ phase: ActivityUpdate.Phase, events: [ActivityDataRecord] = []) async {
        if case .bootstrapStart = phase {
            taskGraph = ActivityTaskGraph()
        }
        let source: ActivityEventSource = if case .live = phase {
            .live
        } else {
            .bootstrap
        }
        let transitions = taskGraph.update(events: events, source: source, lifecycle: lifecycleSnapshot)
        let terminalEvents = taskGraph.terminalEvents
        let backfilledTasks = taskGraph.backfilledTasks
        taskGraph.terminalEvents.removeAll(keepingCapacity: true)
        taskGraph.backfilledTasks.removeAll(keepingCapacity: true)
        revision &+= 1
        let update = ActivityUpdate(
            revision: revision,
            phase: phase,
            graph: taskGraph,
            transitions: transitions,
            terminalEvents: terminalEvents,
            backfilledTasks: backfilledTasks,
            isComplete: isReconciliationComplete,
            recoveryID: recoveryID
        )
        latestUpdate = update
        await onBatch(update)
    }

    private func enqueueHistory(events: [ActivityDataRecord], samples: [TokenUsageSample]) {
        do {
            for event in events {
                guard historyRecordingPause == nil else { return }
                let bytes = try HistoryEventRecord(activityData: event).jsonLineData().count
                pendingEvents.append((event, bytes))
                pendingStorageBytes += bytes
                enforceStorageLimit()
            }
            for sample in samples where isTokenUsageWriter {
                guard historyRecordingPause == nil else { return }
                let bytes = try StorageJSON.stableEncoder.encode(sample).count
                pendingSamples.append((sample, bytes))
                pendingStorageBytes += bytes
                enforceStorageLimit()
            }
        } catch {
            recordStorageFailure(error)
            pauseHistoryRecording(reason: "encoding")
        }
    }

    private func enforceStorageLimit() {
        if pendingEvents.count + pendingSamples.count >= maximumPendingEvents {
            pauseHistoryRecording(reason: "countLimit")
        } else if pendingStorageBytes >= maximumPendingBytes {
            pauseHistoryRecording(reason: "byteLimit")
        }
    }

    /// 达到容量上限后暂停接收新的历史记录, 已排队的记录继续写盘, 实时任务仍可更新
    private func pauseHistoryRecording(reason: String) {
        guard historyRecordingPause == nil else { return }
        historyRecordingPause = LogDuration()
        reducer.setTokenUsageRecordingEnabled(false)
        let pending = pendingEvents.count + pendingSamples.count
        let bytes = pendingStorageBytes
        AppLog.history.error("历史记录已暂停: reason=\(reason, privacy: .public); pending=\(pending); bytes=\(bytes)")
    }

    private func invalidateThread(_ id: String, method: String) {
        isReconciliationComplete = false
        let firstFailure = invalidThreads.insert(id).inserted
        verifiedTurns = verifiedTurns.filter { $0.key.threadID != id }
        turnScans[id] = nil
        revisions[id, default: 0] += 1
        stateChanged = true
        reducer.invalidateThread(id)
        if firstFailure {
            logStorage?.recordFailure(method: method, message: "Invalid payload for thread \(id)", connection: .init("activity"))
        }
    }

    private func retryStorage() async {
        guard Date() >= storageRetryAfter else { return }
        do {
            try await persistPending()
            storageRetryAfter = .distantPast
            if let pause = historyRecordingPause, pendingEvents.isEmpty, pendingSamples.isEmpty, isRunning, !Task.isCancelled {
                historyRecordingPause = nil
                reducer.setTokenUsageRecordingEnabled(isTokenUsageWriter)
                AppLog.history.notice("历史记录已恢复: elapsed=\(pause.elapsed, privacy: .public)")
            }
        } catch {
            recordStorageFailure(error)
        }
    }

    private func recordStorageFailure(_ error: Error) {
        if storageRetryAfter == .distantPast {
            logStorage?.recordFailure(method: "activity/storage", message: error.localizedDescription, connection: .init("activity"))
        }
        storageRetryAfter = Date().addingTimeInterval(1)
    }

    private struct MethodEnvelope: Decodable { let method: String }
}

private extension AppServerActivityReader {
    struct ThreadCheck {
        var checkedAt: ContinuousClock.Instant
        var verifiedRevision: Int?
        var recoveryID: UUID?
        var failures = 0
        var failureStartedAt: ContinuousClock.Instant?
        var retryAfter: ContinuousClock.Instant?

        mutating func record(verifiedRevision: Int?, failed: Bool, recoveryID: UUID, now: ContinuousClock.Instant) {
            checkedAt = now
            self.verifiedRevision = verifiedRevision
            if self.recoveryID != recoveryID {
                failures = 0
                failureStartedAt = nil
            }
            self.recoveryID = recoveryID
            guard failed else {
                failures = 0
                failureStartedAt = nil
                retryAfter = verifiedRevision == nil ? now.advanced(by: .seconds(5)) : nil
                return
            }
            failures = min(failures + 1, 4)
            let started = failureStartedAt ?? now
            failureStartedAt = started
            // 快速重试同时受次数和时间限制, 随后保留低频探测以发现延迟落盘的线程
            let delays: [Duration] = [.seconds(5), .seconds(15), .seconds(30), .seconds(60)]
            let delay = now - started < .seconds(60) ? delays[failures - 1] : .seconds(60)
            retryAfter = now.advanced(by: delay)
        }

        mutating func expedite(at now: ContinuousClock.Instant) {
            guard let retryAfter else { return }
            self.retryAfter = min(retryAfter, max(now, checkedAt.advanced(by: .seconds(5))))
        }
    }
}
