import Foundation
import os

/// 按客户端支持的表单类型复用上游连接, 任务归属仍按配置 ID 校验
actor BridgeRuntime {
    typealias Connector = @Sendable (BridgeConnectionPurpose) throws -> any BridgeUpstream
    let directory: URL
    let connect: Connector
    let privacy: BridgeLogPrivacy
    let protectedDirectories: [String]
    private var database: BridgeStore?
    var store: BridgeStore {
        get throws {
            guard let database else { throw BridgeFailure("bridge_unavailable") }
            return database
        }
    }

    static let enabledKey = "Bridge.isEnabled"
    private let defaults: UserDefaults
    private let enabled: OSAllocatedUnfairLock<Bool>
    nonisolated var isEnabled: Bool {
        enabled.withLock { $0 }
    }

    private var pendingToolUses: [UUID: (amount: Int64, waitingForLock: Bool)] = [:]
    var interactiveStarts: [BridgeOperationKey: InteractiveStart] = [:]
    private var usageRetry: Task<Void, Never>?
    private var configurationObservers: [UUID: AsyncStream<[BridgeConfiguration]>.Continuation] = [:]
    private(set) var configurations: [BridgeConfiguration] = [] {
        didSet {
            for observer in configurationObservers.values {
                observer.yield(configurations)
            }
        }
    }

    var activeTasks: [String: BridgeTaskRecord] = [:]
    private(set) var deletedThreads = Set<String>()
    var connections: [BridgeFormCapabilities: any BridgeUpstream] = [:]
    struct ThreadRoute {
        let clientModes: Set<BridgeElicitationMode>
        var capabilities: BridgeFormCapabilities
        var needsFormNegotiation = false
    }

    var routes: [String: ThreadRoute] = [:]
    var connectionRetry: [BridgeFormCapabilities: (at: Date, delay: Double)] = [:]
    var nextRoute = 0
    var pump: Task<Void, Never>?
    private var deferredEvent: (route: BridgeFormCapabilities, message: BridgeJSON)?
    struct ThreadActivity: Equatable {
        let turn: String
        let status: BridgeTurnStatus
    }

    private struct DeferredTurnEvents {
        var events: [Data] = []
        var needsSnapshot = false
        var retryAt = ContinuousClock.now + .seconds(1)
        var snapshotDelay = 1
        var startedTurn: String?
        var completedTurn: (id: String, status: BridgeTurnStatus)?
        var activity: ThreadActivity?

        func activeTurn(previous: String?) -> String? {
            let latest = startedTurn ?? previous
            return completedTurn?.id == latest ? nil : latest
        }

        mutating func observe(_ event: BridgeJSON, previous: String?) {
            guard event["id"] == .null else { return }
            let params = event["params"]
            func turnID() -> String? {
                (try? params.required("turnId")) ?? (try? params["turn"].required("id"))
            }
            switch event["method"] {
            case "turn/started":
                guard let turn = turnID() else { return }
                startedTurn = turn
                completedTurn = nil
                activity = nil
            case "turn/completed":
                guard let turn = turnID(), turn == (startedTurn ?? previous) else { return }
                completedTurn = (turn, BridgeTurnStatus(upstream: params["turn"]["status"]))
                activity = nil
            case "thread/status/changed":
                activity = nil
                if let turn = (try? params.required("turnId")) ?? activeTurn(previous: previous), let status = BridgeRuntime.activeStatus(params["status"]) {
                    activity = ThreadActivity(turn: turn, status: status)
                }
            default: break
            }
        }

        mutating func postponeSnapshot() {
            retryAt = .now + .seconds(snapshotDelay)
            snapshotDelay = min(30, snapshotDelay * 2)
        }
    }

    private var deferredTurns: [String: DeferredTurnEvents] = [:]
    private var deferredTurnBytes = 0
    enum ThreadSubscription: Equatable {
        case reconciling(verified: BridgePermissions?, userThread: Bool)
        case verified(BridgePermissions, userThread: Bool = false), unverified, retiring(turn: String)

        /// 权限尚未核实时仍能接收进度, 放行审批前还要核对当前配置
        var isTrackingTask: Bool {
            switch self {
            case .verified, .unverified: true
            case .reconciling, .retiring: false
            }
        }

        func hasVerifiedPolicy(_ permissions: BridgePermissions) -> Bool {
            guard case let .verified(applied, _) = self else { return false }
            return applied.hasSamePolicy(as: permissions)
        }

        func permits(_ request: BridgeRPCRequest) -> Bool {
            guard isTrackingTask else { return false }
            if request.needsUserThread(under: request.permissions) {
                guard case .verified(_, true) = self else { return false }
                return request.supportsInputException && request.permissions.usesInteractiveInput && hasVerifiedPolicy(request.permissions)
            }
            guard request.isApproval else { return true }
            return hasVerifiedPolicy(request.permissions)
        }
    }

    var subscriptions: [String: ThreadSubscription] = [:]
    var buffers: [String: BridgeTurnEvents] = [:]
    var requests = BridgePendingRequests()

    struct Waiter {
        let task: String
        let turn: String
        let continuation: CheckedContinuation<Void, Never>
    }

    var waiters: [UUID: Waiter] = [:]
    private static let pruneInterval: TimeInterval = 86400
    private var nextPruneAt = Date.distantPast
    var recoveryAfter: [String: Date] = [:]

    init(directory: URL = BridgeStore.directory, defaults: UserDefaults = .standard, privacy: BridgeLogPrivacy = .shared, connect: @escaping Connector = { try BridgeControlConnection(socket: CodexPaths.appServerSocket(), purpose: $0) }) {
        self.directory = directory
        self.defaults = defaults
        enabled = OSAllocatedUnfairLock(initialState: defaults.bool(forKey: Self.enabledKey))
        self.connect = connect
        self.privacy = privacy
        protectedDirectories = [directory, privacy.interactive?.directory].compactMap { $0.map { CodexPaths.canonicalPath($0.path) } }
    }

    // MARK: - 存储与服务启停

    func load() throws {
        // 即使 Bridge 已关闭, 其他连接记录日志前仍要识别已有的 Bridge 线程
        if isEnabled || FileManager.default.fileExists(atPath: BridgeStore.databaseURL(in: directory).path) {
            try openStore()
        } else {
            privacy.finishRestoration()
        }
    }

    func configurationUpdates() throws -> AsyncStream<[BridgeConfiguration]> {
        try load()
        let id = UUID()
        let (stream, continuation) = AsyncStream<[BridgeConfiguration]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        configurationObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeConfigurationObserver(id) }
        }
        continuation.yield(configurations)
        return stream
    }

    private func removeConfigurationObserver(_ id: UUID) {
        configurationObservers[id] = nil
    }

    private func openStore() throws {
        guard database == nil else { return }
        let db = try BridgeStore(directory: directory)
        try db.prune(now: Date())
        try db.forEachTaskID(privacy.register)
        let restored = try db.activeTasks()
        configurations = try db.configurations()
        activeTasks = Dictionary(uniqueKeysWithValues: restored.map { ($0.id, $0) })
        nextPruneAt = Date().addingTimeInterval(Self.pruneInterval)
        database = db
        privacy.finishRestoration()
    }

    func pruneIfNeeded(now: Date = Date()) throws {
        guard now >= nextPruneAt else { return }
        do {
            let removed = try store.prune(now: now)
            nextPruneAt = now.addingTimeInterval(Self.pruneInterval)
            releaseTasks(removed)
        } catch let failure as BridgeSQLite.Failure where failure.isBusy {
            nextPruneAt = now.addingTimeInterval(5)
        }
    }

    func taskRecord(for id: String) throws -> BridgeTaskRecord? {
        try activeTasks[id] ?? store.task(id)
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try openStore()
        }
        defaults.set(enabled, forKey: Self.enabledKey)
        self.enabled.withLock { $0 = enabled }
        if !enabled {
            stopProcessing()
        }
    }

    func shutdown() async {
        stopProcessing()
        // App 退出后定时补写无法继续, 短暂等待其他连接释放写锁
        let deadline = ContinuousClock.now + .seconds(1)
        while pendingToolUses.values.contains(where: \.waitingForLock), ContinuousClock.now < deadline {
            do {
                try await Task.sleep(until: min(ContinuousClock.now + .milliseconds(50), deadline), clock: .continuous)
            } catch { break }
            flushPendingToolUses(onlyWaitingForLock: true)
        }
        usageRetry?.cancel()
        usageRetry = nil
        if !pendingToolUses.isEmpty {
            AppLog.app.error("退出 App 前未能保存全部 Codex Bridge 工具调用计数")
        }
    }

    private func stopProcessing() {
        cancelInteractiveStarts(error: BridgeFailure("unauthorized"))
        flushPendingToolUses()
        pump?.cancel()
        pump = nil
        buffers.removeAll()
        for connection in connections.values {
            connection.close(waitForPeer: true)
        }
        connections.removeAll()
        routes.removeAll()
        connectionRetry.removeAll()
        deferredEvent = nil
        deferredTurns.removeAll()
        deferredTurnBytes = 0
        subscriptions.removeAll()
        requests.disconnect()
        for id in Array(waiters.keys) {
            wake(id)
        }
        recoveryAfter.removeAll()
    }

    // MARK: - 连接路由与线程订阅

    func route(for task: String?) -> BridgeFormCapabilities {
        task.flatMap { routes[$0]?.capabilities } ?? []
    }

    func subscribedRoute(for task: String) -> BridgeFormCapabilities? {
        guard routes[task]?.needsFormNegotiation != true else { return nil }
        return route(for: task)
    }

    func connection(for task: String) -> (any BridgeUpstream)? {
        subscribedRoute(for: task).flatMap { connections[$0] }
    }

    private func canConnect(to route: BridgeFormCapabilities, at now: Date) -> Bool {
        (connectionRetry[route]?.at ?? .distantPast) <= now
    }

    @discardableResult
    func open(_ route: BridgeFormCapabilities) throws -> any BridgeUpstream {
        if let connection = connections[route] {
            return connection
        }
        guard canConnect(to: route, at: .now) else { throw BridgeFailure("bridge_reconnecting") }
        do {
            let connection = try connect(.live(route))
            connections[route] = connection
            connectionRetry[route] = nil
            return connection
        } catch {
            let delay = min(60, (connectionRetry[route]?.delay ?? 1) * 2)
            connectionRetry[route] = (Date().addingTimeInterval(delay), delay)
            throw error
        }
    }

    /// 只清理断开连接上的订阅和请求, 保留轮次缓存, 重连后再补读历史
    func disconnect(_ route: BridgeFormCapabilities) {
        connections.removeValue(forKey: route)?.closeImmediately()
        connectionRetry[route] = (Date().addingTimeInterval(1), 1)
        if deferredEvent?.route == route {
            deferredEvent = nil
        }
        let tasks = Set(subscriptions.keys.filter { self.route(for: $0) == route })
        _ = requests.removeRequests(for: tasks)
        for task in tasks {
            _ = removeDeferredTurn(task)
            recoveryAfter[task] = nil
            if case .retiring = subscriptions.removeValue(forKey: task) {
                routes[task] = nil
            }
        }
        for (turn, buffer) in buffers where tasks.contains(buffer.task) {
            buffers[turn]?.needsHistory = true
            buffers[turn]?.historyScan = nil
            buffers[turn]?.historyUnavailable = false
            buffers[turn]?.terminalHistoryRead = false
        }
        wakeWaiters(for: tasks)
    }

    /// 各连接轮流先读, 避免持续有事件的连接独占轮询
    private func nextLiveEvent() -> (route: BridgeFormCapabilities, message: BridgeJSON)? {
        let routes = connections.keys.sorted { $0.rawValue < $1.rawValue }
        for _ in routes {
            let route = routes[nextRoute % routes.count]
            nextRoute = (nextRoute + 1) % routes.count
            do {
                if let message = try connections[route]?.pollEvent() {
                    return (route, message)
                }
            } catch {
                disconnect(route)
            }
        }
        return nil
    }

    func prepareNextTurn(_ task: BridgeTaskRecord) throws {
        let permissions = try requireConfiguration(task.configurationID).permissions
        guard var route = routes[task.id] else { throw BridgeFailure("bridge_reconnecting") }
        let target = BridgeFormCapabilities(route.clientModes, standardInput: permissions.standardFormInput)
        let changesConnection = target != route.capabilities
        guard changesConnection || subscriptions[task.id]?.hasVerifiedPolicy(permissions) != true else { return }
        guard deferredTurns[task.id] == nil else { throw BridgeFailure("bridge_reconnecting") }
        if changesConnection {
            try open(target)
        }
        if subscriptions[task.id] != nil {
            _ = try call("thread/unsubscribe", ["threadId": .string(task.id)])
            subscriptions[task.id] = nil
        }
        if changesConnection {
            route.capabilities = target
            route.needsFormNegotiation = true
            routes[task.id] = route
        }
        try restore(task)
        guard subscriptions[task.id]?.hasVerifiedPolicy(permissions) == true else {
            throw BridgeFailure("policy_mismatch", "Codex has not applied the updated permissions to this thread. Start a new task to use them.")
        }
    }

    // MARK: - 客户端配置与任务归属

    private func makeConfiguration(id configurationID: UUID, name: String, permissions: BridgePermissions) throws -> BridgeConfiguration {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= BridgeConfiguration.maximumNameLength, permissions.isValid else { throw BridgeFailure("invalid_configuration") }
        var normalized = permissions
        normalized.writableRoots = permissions.writableRoots.map(CodexPaths.canonicalPath)
        guard normalized.isValid else { throw BridgeFailure("invalid_configuration") }
        if protectedDirectories.contains(where: normalized.hasProtectedWritableRoot) {
            throw BridgeFailure("invalid_configuration", String(localized: "bridge.permissions.directories.protected"))
        }
        return BridgeConfiguration(id: configurationID, name: name, permissions: normalized)
    }

    func createConfiguration(name: String, permissions: BridgePermissions = .init()) throws -> BridgeConfiguration {
        let configuration = try makeConfiguration(id: UUID(), name: name, permissions: permissions)
        try openStore()
        guard configurations.count < BridgeConfiguration.maximumCount else { throw BridgeConfiguration.LimitReached() }
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        let secret = String((0 ..< 22).map { _ in alphabet[Int.random(in: alphabet.indices)] })
        try store.addConfiguration(configuration, token: secret)
        configurations.append(configuration)
        return configuration
    }

    func updateConfiguration(_ configurationID: UUID, name: String, permissions: BridgePermissions) throws {
        var updated = try makeConfiguration(id: configurationID, name: name, permissions: permissions)
        try openStore()
        guard let index = configurations.firstIndex(where: { $0.id == configurationID }) else { throw BridgeFailure("invalid_configuration") }
        let previous = configurations[index]
        updated.usageCount = previous.usageCount
        try store.updateConfiguration(updated)
        configurations[index] = updated
        guard previous.permissions != updated.permissions else { return }
        cancelInteractiveStarts(for: configurationID, error: BridgeFailure("policy_mismatch"))
        let tasks = Set(activeTasks.values.filter { $0.configurationID == configurationID }.map(\.id))
        for request in requests.invalidatedRequests(in: tasks, permissions: updated.permissions) {
            try? decline(request)
        }
    }

    func exportMCPConfiguration(
        for configurationID: UUID,
        format: BridgeMCPExportFormat,
        executable: URL? = Bundle.main.executableURL
    ) throws -> String {
        guard let executable else { throw BridgeFailure("missing_executable") }
        let token = try store.token(for: configurationID)
        return try format.render(command: executable.path, token: token)
    }

    func deleteConfiguration(_ configurationID: UUID) throws {
        let removedTaskIDs = try store.deleteConfiguration(configurationID)
        cancelInteractiveStarts(for: configurationID, error: BridgeFailure("unauthorized"))
        pendingToolUses[configurationID] = nil
        configurations.removeAll { $0.id == configurationID }
        releaseTasks(removedTaskIDs)
    }

    private func releaseTasks(_ removedTaskIDs: Set<String>) {
        guard !removedTaskIDs.isEmpty else { return }
        deletedThreads.subtract(removedTaskIDs)
        let rpcsByTask = requests.removeRequests(for: removedTaskIDs)
        var finished: [String] = []
        for task in removedTaskIDs {
            let previous = activeTasks.removeValue(forKey: task)?.latestTurnID
            let turn = if let pending = deferredTurns[task] {
                pending.activeTurn(previous: previous)
            } else {
                previous
            }
            let queued = removeDeferredTurn(task)
            for (id, method) in Self.unresolvedRPCs(rpcsByTask[task] ?? [], queued: queued) {
                try? declineRPC(method, id: id, task: task)
            }
            recoveryAfter[task] = nil
            guard let subscription = subscriptions[task] else {
                routes[task] = nil
                continue
            }
            if case .retiring = subscription {
                continue
            }
            if let turn {
                // 保留订阅到本轮结束, 以免最后一个订阅者退出后线程一直等不到审批答复
                subscriptions[task] = .retiring(turn: turn)
            } else {
                subscriptions[task] = nil
                finished.append(task)
            }
        }
        wakeWaiters(for: removedTaskIDs)
        for task in finished {
            unsubscribeRetiredTask(task)
        }
        buffers = buffers.filter { !removedTaskIDs.contains($0.value.task) }
    }

    func unsubscribeRetiredTask(_ task: String) {
        subscriptions[task] = nil
        // 单个线程退订被拒时要保留共享连接, 其他任务可能还要用它回答请求
        _ = try? call("thread/unsubscribe", ["threadId": .string(task)])
        routes[task] = nil
    }

    func recordThreadDeletion(_ taskID: String) throws {
        guard !deletedThreads.contains(taskID) else { return }
        guard var record = try taskRecord(for: taskID) else {
            subscriptions[taskID] = nil
            routes[taskID] = nil
            return
        }
        let store = try store
        try store.db.transaction {
            // 删除通知不包含轮次结果, 已有终态可保留
            if record.status.isActive, let turn = record.latestTurnID {
                record.updateTurn(turn, status: .unknown)
                try store.updateTask(record)
            }
            try store.finishUnconfirmedClientReplies(for: record)
        }
        deletedThreads.insert(taskID)
        routes[taskID] = nil
        activeTasks[taskID] = nil
        subscriptions[taskID] = nil
        recoveryAfter[taskID] = nil
        _ = requests.removeRequests(for: [taskID])
        for (turn, var buffer) in buffers where buffer.task == taskID {
            buffer.needsHistory = false
            buffer.historyScan = nil
            buffer.historyRetry = nil
            buffer.liveReplies.removeAll()
            buffer.hasDeferredQuestions = false
            buffers[turn] = buffer
        }
        wakeWaiters(for: [taskID])
    }

    private func wakeWaiters(for tasks: Set<String>) {
        for (key, waiter) in waiters where tasks.contains(waiter.task) {
            wake(key)
        }
    }

    nonisolated func configurationID(forToken token: String) throws -> UUID {
        guard isEnabled, let configurationID = try BridgeStore.configurationID(forToken: token, in: directory) else { throw BridgeFailure("unauthorized") }
        return configurationID
    }

    func requireConfiguration(_ configurationID: UUID) throws -> BridgeConfiguration {
        guard isEnabled, let configuration = configurations.first(where: { $0.id == configurationID }) else { throw BridgeFailure("unauthorized") }
        return configuration
    }

    // MARK: - 工具调用计数

    func recordToolUse(for configurationID: UUID, amount increment: Int64 = 1) throws {
        guard isEnabled, let index = configurations.firstIndex(where: { $0.id == configurationID }) else { throw BridgeFailure("unauthorized") }
        let amount = (pendingToolUses[configurationID]?.amount ?? 0) + increment
        if try !persistToolUses(amount, at: index) {
            configurations[index].usageCount = min(configurations[index].usageCount, .max - increment) + increment
        }
    }

    private func persistToolUses(_ amount: Int64, at index: Int) throws -> Bool {
        let configurationID = configurations[index].id
        defer {
            if pendingToolUses[configurationID]?.waitingForLock == true {
                scheduleUsageRetry()
            }
        }
        let count: Int64?
        do {
            count = try store.addToolUses(amount, for: configurationID)
        } catch {
            // 遇到写锁才定时重试, 其他错误留到下次工具调用或关闭 Bridge 时再补写已有计数
            pendingToolUses[configurationID]?.waitingForLock = (error as? BridgeSQLite.Failure)?.isBusy == true
            throw error
        }
        guard let count else {
            pendingToolUses[configurationID] = (amount, true)
            return false
        }
        pendingToolUses[configurationID] = nil
        if count != configurations[index].usageCount {
            configurations[index].usageCount = count
        }
        return true
    }

    private func scheduleUsageRetry() {
        guard usageRetry == nil else { return }
        usageRetry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            await self?.retryPendingToolUses()
        }
    }

    private func retryPendingToolUses() {
        guard !Task.isCancelled else { return }
        usageRetry = nil
        flushPendingToolUses(onlyWaitingForLock: true)
    }

    private func flushPendingToolUses(onlyWaitingForLock: Bool = false) {
        for (configurationID, pending) in pendingToolUses where !onlyWaitingForLock || pending.waitingForLock {
            guard let index = configurations.firstIndex(where: { $0.id == configurationID }) else { continue }
            do {
                _ = try persistToolUses(pending.amount, at: index)
            } catch let failure as BridgeFailure where failure.code == "unauthorized" {
                pendingToolUses[configurationID] = nil
            } catch { continue }
        }
    }

    func requireTask(_ id: String, configurationID: UUID) throws -> BridgeTaskRecord {
        _ = try requireConfiguration(configurationID)
        guard let record = try taskRecord(for: id), record.configurationID == configurationID else { throw BridgeFailure("task_not_found") }
        return record
    }

    // MARK: - 上游连接与事件读取

    func activate() {
        guard isEnabled, pump == nil else { return }
        pump = Task { [weak self] in
            while !Task.isCancelled {
                let nextPollDelaySeconds = await self?.pollAndReconcile() ?? 1.0
                do { try await Task.sleep(for: .seconds(nextPollDelaySeconds)) } catch { break }
            }
        }
    }

    /// 历史暂时读不到时按线程暂存后续事件, 删除通知直接清除积压的事件
    func receive(_ event: BridgeJSON) throws {
        guard let method = event["method"].text, let task = event["params"]["threadId"].text else { return }
        if method == "thread/deleted", event["id"] == .null {
            try recordThreadDeletion(task)
            _ = removeDeferredTurn(task)
            return
        }
        if deferredTurns[task] == nil {
            do {
                try applyLiveEvent(event, method: method, taskID: task)
                return
            } catch is TurnHistoryReadError {
                deferredTurns[task] = DeferredTurnEvents()
            }
        }
        try deferTurnEvent(event, task: task)
    }

    func deferredTurnRetry(for task: String) -> ContinuousClock.Instant? {
        deferredTurns[task]?.retryAt
    }

    func reconcileResumedThread(_ task: String, resumeActivity: ThreadActivity? = nil) throws {
        guard case let .reconciling(permissions, userThread) = subscriptions[task] else { return }
        if let retry = deferredTurns[task]?.retryAt, retry > .now {
            throw BridgeFailure("bridge_reconnecting")
        }
        do {
            try refreshDeferredSnapshot(for: task, resumeActivity: resumeActivity)
        } catch {
            // 订阅已经恢复, 只需重查轮次历史, 等待期间收到的实时事件先留在这个线程的队列里
            deferredTurns[task, default: DeferredTurnEvents(activity: resumeActivity)].postponeSnapshot()
            throw error
        }
        subscriptions[task] = permissions.map { .verified($0, userThread: userThread) } ?? .unverified
        if deferredTurns[task]?.events.isEmpty == true {
            _ = removeDeferredTurn(task)
        } else {
            deferredTurns[task]?.retryAt = .now
        }
        wakeWaiters(for: [task])
    }

    private func refreshDeferredSnapshot(for task: String, resumeActivity: ThreadActivity? = nil) throws {
        try refreshLatestTurnStatus(for: task)
        guard let turn = activeTasks[task]?.latestTurnID else { return }
        let queued = deferredTurns[task]
        if queued?.needsSnapshot == true, let completed = queued?.completedTurn, completed.id == turn, completed.status.isTerminal {
            try setStatus(completed.status, taskID: task, turnID: turn)
        } else {
            // 实时事件可能已清空 activity, 只在队列不存在时才采用 thread/resume 返回的状态
            let latest = if let queued {
                queued.activity
            } else {
                resumeActivity
            }
            if let latest, latest.turn == turn {
                try setStatus(latest.status, taskID: task, turnID: turn)
            }
        }
    }

    private func deferTurnEvent(_ event: BridgeJSON, task: String) throws {
        deferredTurns[task]?.observe(event, previous: activeTasks[task]?.latestTurnID)
        guard deferredTurns[task]?.needsSnapshot == false else {
            if let id = event["id"].rpcID, let method = event["method"].text {
                try declineRPC(method, id: id, task: task)
            }
            return
        }
        let data = try event.data()
        if (deferredTurns[task]?.events.count ?? 0) < 64, data.count <= BridgeControlConnection.maximumMessageSize - deferredTurnBytes {
            deferredTurns[task]?.events.append(data)
            deferredTurnBytes += data.count
            return
        }
        // 丢弃暂存事件后旧游标失效, 等历史恢复后再重建任务状态
        // 暂存队列里可能已有关闭通知, 只拒绝仍在等待答复的 RPC
        var snapshot = deferredTurns[task] ?? DeferredTurnEvents()
        let events = removeDeferredTurn(task)
        snapshot.events.removeAll()
        snapshot.needsSnapshot = true
        deferredTurns[task] = snapshot
        buffers = buffers.filter { $0.value.task != task }
        wakeWaiters(for: [task])
        let rpcs = requests.removeRequests(for: [task])[task] ?? []
        for (id, method) in Self.unresolvedRPCs(rpcs, queued: events, including: event) {
            try declineRPC(method, id: id, task: task)
        }
    }

    private static func unresolvedRPCs(
        _ pending: [BridgeRPCRequest],
        queued: [Data],
        including last: BridgeJSON? = nil
    ) -> [(BridgeJSON, String)] {
        var waiting: [BridgeJSON: (order: Int, method: String)] = [:]
        for rpc in pending {
            waiting[rpc.id] = (waiting.count, rpc.method.rawValue)
        }
        var order = waiting.count
        func observe(_ event: BridgeJSON) {
            if let id = event["id"].rpcID, let method = event["method"].text {
                waiting[id] = (order, method)
                order += 1
            } else if event["method"] == "serverRequest/resolved", let id = event["params"]["requestId"].rpcID {
                waiting[id] = nil
            }
        }
        for bytes in queued {
            if let event = try? JSONDecoder().decode(BridgeJSON.self, from: bytes) {
                observe(event)
            }
        }
        if let last {
            observe(last)
        }
        return waiting.sorted { $0.value.order < $1.value.order }.map { ($0.key, $0.value.method) }
    }

    private func declineRPC(_ method: String, id: BridgeJSON, task: String) throws {
        if let known = BridgeRPCRequest.Method(rawValue: method) {
            try sendRPCResponse(known.declinedResult, to: known, id: id, task: task)
        } else {
            try connection(for: task)?.reject(method, id: id)
        }
    }

    private func removeDeferredTurn(_ task: String) -> [Data] {
        let events = deferredTurns.removeValue(forKey: task)?.events ?? []
        for data in events {
            deferredTurnBytes -= data.count
        }
        return events
    }

    // MARK: - 延迟事件回放与订阅恢复

    private func retryDeferredTurn(until deadline: ContinuousClock.Instant) throws {
        guard let (task, pending) = deferredTurns.min(by: { $0.value.retryAt < $1.value.retryAt }), pending.retryAt <= .now else { return }
        if case .reconciling = subscriptions[task] {
            do { try reconcileResumedThread(task) } catch { return }
            guard !pending.events.isEmpty else { return }
        }
        deferredTurns[task]?.retryAt = .now + .seconds(1)
        do {
            if pending.events.isEmpty {
                do { try refreshDeferredSnapshot(for: task) } catch {
                    deferredTurns[task]?.postponeSnapshot()
                    return
                }
            }
            for event in pending.events {
                let message = try JSONDecoder().decode(BridgeJSON.self, from: event)
                if let method = message["method"].text {
                    try applyLiveEvent(message, method: method, taskID: task)
                }
                guard let delivered = deferredTurns[task]?.events.removeFirst() else { return }
                deferredTurnBytes -= delivered.count
                if ContinuousClock.now >= deadline, deferredTurns[task]?.events.isEmpty == false {
                    deferredTurns[task]?.retryAt = .now
                    return
                }
            }
            deferredTurns[task] = nil
            wakeWaiters(for: [task])
        } catch is TurnHistoryReadError {
            deferredTurns[task]?.retryAt = .now + .seconds(1)
        } catch let failure as BridgeSQLite.Failure where failure.isBusy {
            return
        }
    }

    private func recoverNextTask() throws {
        let now = Date()
        guard let task = activeTasks.values.first(where: { task in
            subscriptions[task.id] == nil && (recoveryAfter[task.id] ?? .distantPast) <= now
                && canConnect(to: route(for: task.id), at: now)
        }) else { return }
        let route = route(for: task.id)
        defer {
            // 路由正在等待重连时沿用它的重试时间, 以免线程再多等一轮
            let pending = activeTasks[task.id] != nil && subscriptions[task.id] == nil
            recoveryAfter[task.id] = pending && canConnect(to: route, at: now) ? now.addingTimeInterval(30) : nil
        }
        try restoreForObservation(task)
    }

    func pollAndReconcile() -> Double {
        guard isEnabled else { return 1 }
        var readEvent = false
        do {
            try pruneIfNeeded()
            if connections.isEmpty, activeTasks.isEmpty {
                return 1
            }
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(15))
            for _ in 0 ..< 64 {
                guard let event = deferredEvent ?? nextLiveEvent() else { break }
                readEvent = true
                do {
                    let deletion = event.message["method"] == "thread/deleted" && event.message["id"] == .null
                    if let task = event.message["params"]["threadId"].text, deletion || subscribedRoute(for: task) == event.route {
                        try receive(event.message)
                    }
                    deferredEvent = nil
                } catch let failure as BridgeSQLite.Failure where failure.isBusy {
                    // 按原顺序补写当前事件, 本地写锁期间保留其他客户端的审批
                    deferredEvent = event
                    return 0.25
                } catch {
                    disconnect(event.route)
                    throw error
                }
                if ContinuousClock.now >= deadline {
                    break
                }
            }
            try retryDeferredTurn(until: deadline)
            for (turn, buffer) in buffers where buffer.delta.map({ Date().timeIntervalSince($0.since) >= 0.2 }) == true {
                flushDelta(turn)
            }
            try recoverNextTask()
        } catch {
            return 1
        }
        let hasActiveWork = !waiters.isEmpty || activeTasks.values.contains { $0.status == .running } || requests.needsFastPolling(activeTasks: activeTasks)
        guard hasActiveWork else { return 0.25 }
        return readEvent ? 0.005 : 0.05
    }

    func call(_ method: String, _ params: [String: BridgeJSON]) throws -> BridgeJSON {
        try Task.checkCancellation()
        return try exchange(method, params, route: route(for: params["threadId"]?.text))
    }

    func exchange(_ method: String, _ params: [String: BridgeJSON], route: BridgeFormCapabilities) throws -> BridgeJSON {
        let connection = try open(route)
        do {
            return try AppServerRequestBudget.$finishesCurrentExchange.withValue(true) {
                try connection.call(method, params)
            }
        } catch let AppServerError.serverError(error) {
            throw BridgeFailure(upstreamError: error, method: method)
        } catch {
            disconnect(route)
            throw error
        }
    }

    // MARK: - MCP 工具执行

    func execute(
        _ command: BridgeCommand,
        configurationID: UUID,
        modes: Set<BridgeElicitationMode>,
        presentForm: @escaping @Sendable (BridgeJSON) async throws -> BridgeJSON
    ) async throws -> BridgeJSON {
        try Task.checkCancellation()
        let configuration = try requireConfiguration(configurationID)
        do {
            switch command {
            case let .submit(submission):
                return try await submit(submission, configuration: configuration, modes: modes, presentForm: presentForm)
            case let .wait(task, turn, after, seconds): return try await wait(task: task, turn: turn, after: after, seconds: seconds, configurationID: configurationID, modes: modes)
            case let .list(workspace, status, cursor): return try list(workspace: workspace, status: status, cursor: cursor, configurationID: configurationID)
            case let .respond(task, id, options):
                return try await respond(task: task, id: id, configurationID: configurationID, approvalOptions: options, modes: modes, presentForm: presentForm)
            case let .interrupt(taskID, turn):
                let record = try requireTask(taskID, configurationID: configurationID)
                let status = try turnDetails(for: turn, in: record).status
                if status.isTerminal {
                    return ["status": .string(status.rawValue)]
                }
                guard !deletedThreads.contains(taskID) else { throw BridgeFailure("task_not_found") }
                do {
                    _ = try call("turn/interrupt", ["threadId": .string(record.id), "turnId": .string(turn)])
                } catch {
                    try refreshLatestTurnStatus(for: record.id)
                    let terminal = try turnDetails(for: turn, in: requireTask(record.id, configurationID: configurationID)).status
                    if terminal.isTerminal {
                        return ["status": .string(terminal.rawValue)]
                    }
                    throw error
                }
                return ["status": "interrupt_requested", "turnId": .string(turn)]
            }
        } catch let failure as TurnHistoryReadError {
            throw failure.underlying
        }
    }

    private func list(workspace path: String?, status: String?, cursor encoded: String?, configurationID: UUID) throws -> BridgeJSON {
        let workspace = try path.map(resolveWorkspace)
        let cursor = try encoded.map(BridgeListCursor.decode)
        if let cursor, cursor.configurationID != configurationID || cursor.workspace != workspace || cursor.status != status {
            throw BridgeFailure("invalid_cursor")
        }
        let matching = try store.list(configurationID: configurationID, workspace: workspace, status: status, after: cursor, blocking: requests.blockingTurns)
        let page = matching.prefix(40)
        let items: [BridgeJSON] = page.map { record in
            [
                "taskId": .string(record.id),
                "workspace": .string(record.workspace),
                "title": .string(record.title),
                "turnId": record.latestTurnID.map(BridgeJSON.string) ?? .null,
                "status": .string(record.status.rawValue),
                "updatedAt": .number(record.updated.timeIntervalSince1970)
            ]
        }
        let next = try page.last.flatMap { last in
            try page.count < matching.count ? BridgeListCursor(configurationID: configurationID, workspace: workspace, status: status, updated: last.updated, id: last.id).encoded() : nil
        }
        return ["tasks": .array(items), "nextCursor": next ?? .null]
    }
}
