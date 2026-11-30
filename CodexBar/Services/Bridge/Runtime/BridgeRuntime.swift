import Foundation
import os

actor BridgeRuntime {
    typealias Connector = @Sendable (BridgeConnectionPurpose) throws -> any BridgeUpstream
    let directory: URL
    let connect: Connector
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
    var connection: (any BridgeUpstream)?
    var pump: Task<Void, Never>?
    private var deferredEvent: BridgeJSON?
    private struct DeferredTurnEvents {
        var events: [Data] = []
        var needsSnapshot = false
        var retryAt = ContinuousClock.now + .seconds(1)
    }

    private var deferredTurns: [String: DeferredTurnEvents] = [:]
    private var deferredTurnBytes = 0
    enum ThreadSubscription: Equatable {
        case verified(BridgePermissions), unverified, retiring(turn: String)

        var isTrackingTask: Bool {
            switch self {
            case .verified, .unverified: true
            case .retiring: false
            }
        }

        func hasVerifiedPolicy(_ permissions: BridgePermissions) -> Bool {
            guard case let .verified(applied) = self else { return false }
            return applied.hasSamePolicy(as: permissions)
        }

        func permits(_ request: BridgeRPCRequest) -> Bool {
            guard isTrackingTask else { return false }
            guard request.method.isApproval else { return true }
            return hasVerifiedPolicy(request.permissions)
        }
    }

    var subscriptions: [String: ThreadSubscription] = [:]
    var buffers: [String: BridgeTurnEvents] = [:]
    var requests = BridgePendingRequests()
    var lastConnectionAttempt = Date.distantPast
    var retrySeconds: Double = 1
    struct Waiter {
        let task: String
        let turn: String
        let continuation: CheckedContinuation<Void, Never>
    }

    var waiters: [UUID: Waiter] = [:]
    private static let pruneInterval: TimeInterval = 86400
    private var nextPruneAt = Date.distantPast
    var recoveryAfter: [String: Date] = [:]

    init(directory: URL = BridgeStore.directory, defaults: UserDefaults = .standard, connect: @escaping Connector = { try BridgeControlConnection(socket: CodexPaths.appServerSocket(), purpose: $0) }) {
        self.directory = directory
        self.defaults = defaults
        enabled = OSAllocatedUnfairLock(initialState: defaults.bool(forKey: Self.enabledKey))
        self.connect = connect
    }

    func load() throws {
        // 即使 Bridge 已关闭, 其他连接记录日志前仍要识别已有的 Bridge 线程
        if isEnabled || FileManager.default.fileExists(atPath: BridgeStore.databaseURL(in: directory).path) {
            try openStore()
        } else {
            BridgeLogPrivacy.shared.finishRestoration()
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
        try db.forEachTaskID(BridgeLogPrivacy.shared.register)
        let restored = try db.activeTasks()
        configurations = try db.configurations()
        activeTasks = Dictionary(uniqueKeysWithValues: restored.map { ($0.id, $0) })
        nextPruneAt = Date().addingTimeInterval(Self.pruneInterval)
        database = db
        BridgeLogPrivacy.shared.finishRestoration()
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
        flushPendingToolUses()
        pump?.cancel()
        pump = nil
        buffers.removeAll()
        disconnect()
    }

    func disconnect() {
        connection?.close()
        connection = nil
        deferredEvent = nil
        deferredTurns.removeAll()
        deferredTurnBytes = 0
        subscriptions.removeAll()
        requests.disconnect()
        for turn in buffers.keys {
            buffers[turn]?.needsHistory = true
            buffers[turn]?.historyScan = nil
            buffers[turn]?.historyUnavailable = false
            buffers[turn]?.terminalHistoryRead = false
        }
        for id in Array(waiters.keys) {
            wake(id)
        }
        recoveryAfter.removeAll()
    }

    // MARK: - 客户端配置与任务归属

    private func makeConfiguration(id configurationID: UUID, name: String, permissions: BridgePermissions) throws -> BridgeConfiguration {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= BridgeConfiguration.maximumNameLength, permissions.isValid else { throw BridgeFailure("invalid_configuration") }
        var normalized = permissions
        normalized.writableRoots = permissions.writableRoots.map(CodexPaths.canonicalPath)
        guard normalized.isValid else { throw BridgeFailure("invalid_configuration") }
        if normalized.hasProtectedWritableRoot(under: CodexPaths.canonicalPath(directory.path)) {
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
        guard !previous.permissions.hasSamePolicy(as: updated.permissions) else { return }
        let tasks = Set(activeTasks.values.filter { $0.configurationID == configurationID }.map(\.id))
        for request in requests.disallowedApprovals(in: tasks, permissions: updated.permissions) {
            try? resolve(request, response: ["action": "decline"])
        }
    }

    func exportMCPConfiguration(for configurationID: UUID, format: BridgeMCPExportFormat, executable: URL? = Bundle.main.executableURL) throws -> String {
        guard let executable else { throw BridgeFailure("missing_executable") }
        let token = try store.token(for: configurationID)
        return try format.render(command: executable.path, token: token)
    }

    func deleteConfiguration(_ configurationID: UUID) throws {
        let removedTaskIDs = try store.deleteConfiguration(configurationID)
        pendingToolUses[configurationID] = nil
        configurations.removeAll { $0.id == configurationID }
        releaseTasks(removedTaskIDs)
    }

    private func releaseTasks(_ removedTaskIDs: Set<String>) {
        guard !removedTaskIDs.isEmpty else { return }
        deletedThreads.subtract(removedTaskIDs)
        var finished: [String] = []
        for task in removedTaskIDs {
            for event in removeDeferredTurn(task) {
                try? declineDeferredRequest(JSONDecoder().decode(BridgeJSON.self, from: event))
            }
            let turn = activeTasks.removeValue(forKey: task)?.latestTurnID
            recoveryAfter[task] = nil
            guard subscriptions[task]?.isTrackingTask == true else { continue }
            if let turn {
                // 最后一个订阅者退出后, 运行中的线程可能再也收不到审批答复
                subscriptions[task] = .retiring(turn: turn)
            } else {
                subscriptions[task] = nil
                finished.append(task)
            }
        }
        wakeWaiters(for: removedTaskIDs)
        for request in requests.removeRequests(for: removedTaskIDs) {
            if case let .rpc(rpc) = request.source {
                try? sendRPCResponse(rpc.method.declinedResult, to: rpc.method, id: rpc.id)
            }
        }
        for task in finished {
            guard connection != nil else { break }
            _ = try? call("thread/unsubscribe", ["threadId": .string(task)])
        }
        buffers = buffers.filter { !removedTaskIDs.contains($0.value.task) }
    }

    func recordThreadDeletion(_ taskID: String) throws {
        guard !deletedThreads.contains(taskID) else { return }
        guard var record = try taskRecord(for: taskID) else {
            subscriptions[taskID] = nil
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
                let interval = await self?.tick() ?? 1.0
                do { try await Task.sleep(for: .seconds(interval)) } catch { break }
            }
        }
    }

    func open() throws {
        guard connection == nil else { return }
        guard Date().timeIntervalSince(lastConnectionAttempt) >= retrySeconds else { throw BridgeFailure("bridge_reconnecting") }
        lastConnectionAttempt = Date()
        do {
            connection = try connect(.live)
            retrySeconds = 1
        } catch { retrySeconds = min(60, retrySeconds * 2)
            throw error
        }
    }

    private func receiveLiveEvent(_ event: BridgeJSON) throws {
        guard let task = event["params"]["threadId"].text else { return }
        if event["method"] == "thread/deleted", event["id"] == .null {
            try receive(event)
            _ = removeDeferredTurn(task)
            return
        }
        if deferredTurns[task] == nil {
            do {
                try receive(event)
                return
            } catch is TurnHistoryReadError {
                deferredTurns[task] = DeferredTurnEvents()
            }
        }
        try deferTurnEvent(event, task: task)
    }

    private func deferTurnEvent(_ event: BridgeJSON, task: String) throws {
        guard deferredTurns[task]?.needsSnapshot == false else {
            try declineDeferredRequest(event)
            return
        }
        let data = try event.data()
        if (deferredTurns[task]?.events.count ?? 0) < 64, data.count <= BridgeControlConnection.maximumMessageSize - deferredTurnBytes {
            deferredTurns[task]?.events.append(data)
            deferredTurnBytes += data.count
            return
        }
        // 超限时只让这个任务的游标过期, 拒绝未交付的请求, 待历史恢复后重建当前状态
        let events = removeDeferredTurn(task)
        deferredTurns[task] = DeferredTurnEvents(needsSnapshot: true)
        buffers = buffers.filter { $0.value.task != task }
        wakeWaiters(for: [task])
        for request in requests.removeRequests(for: [task]) {
            if case let .rpc(rpc) = request.source {
                try sendRPCResponse(rpc.method.declinedResult, to: rpc.method, id: rpc.id)
            }
        }
        for encoded in events {
            try declineDeferredRequest(JSONDecoder().decode(BridgeJSON.self, from: encoded))
        }
        try declineDeferredRequest(event)
    }

    private func declineDeferredRequest(_ event: BridgeJSON) throws {
        guard let id = event["id"].rpcID, let method = event["method"].text else { return }
        if let known = BridgeRPCRequest.Method(rawValue: method) {
            try sendRPCResponse(known.declinedResult, to: known, id: id)
        } else {
            try connection?.reject(method, id: id)
        }
    }

    private func removeDeferredTurn(_ task: String) -> [Data] {
        let events = deferredTurns.removeValue(forKey: task)?.events ?? []
        for data in events {
            deferredTurnBytes -= data.count
        }
        return events
    }

    private func retryDeferredTurn() throws {
        guard let (task, pending) = deferredTurns.min(by: { $0.value.retryAt < $1.value.retryAt }), pending.retryAt <= .now else { return }
        deferredTurns[task]?.retryAt = .now + .seconds(1)
        do {
            if let event = pending.events.first {
                try receive(JSONDecoder().decode(BridgeJSON.self, from: event))
                guard let delivered = deferredTurns[task]?.events.removeFirst() else { return }
                deferredTurnBytes -= delivered.count
                if pending.events.count > 1 {
                    deferredTurns[task]?.retryAt = .now
                    return
                }
            } else {
                try refreshLatestTurnStatus(for: task)
            }
            deferredTurns[task] = nil
        } catch is TurnHistoryReadError {
            deferredTurns[task]?.retryAt = .now + .seconds(1)
        } catch let failure as BridgeSQLite.Failure where failure.isBusy {
            return
        }
    }

    func tick() -> Double {
        guard isEnabled else { return 1 }
        do {
            try pruneIfNeeded()
            if connection == nil, activeTasks.isEmpty {
                return 1
            }
            try open()
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(15))
            for _ in 0 ..< 64 {
                guard let event = try deferredEvent ?? connection?.next() else { break }
                do {
                    try receiveLiveEvent(event)
                    deferredEvent = nil
                } catch let failure as BridgeSQLite.Failure where failure.isBusy {
                    // 按原顺序补写当前事件, 本地写锁期间保留其他客户端的审批
                    deferredEvent = event
                    return 0.25
                }
                if ContinuousClock.now >= deadline {
                    break
                }
            }
            try retryDeferredTurn()
            for (turn, buffer) in buffers where buffer.delta.map({ Date().timeIntervalSince($0.since) >= 0.2 }) == true {
                flushDelta(turn)
            }
            if let record = activeTasks.values.first(where: { candidate in
                subscriptions[candidate.id] == nil
                    && (recoveryAfter[candidate.id] ?? .distantPast) <= Date()
            }) {
                recoveryAfter[record.id] = Date().addingTimeInterval(30)
                try restoreForObservation(record)
            }
        } catch is TurnHistoryReadError {
            return min(retrySeconds, 5)
        } catch is CancellationError {
            return 1
        } catch {
            if !(error is BridgeFailure) {
                disconnect()
            }
            return min(retrySeconds, 5)
        }
        let hasActiveWork = !waiters.isEmpty || activeTasks.values.contains { $0.status == .running } || requests.needsFastPolling(activeTasks: activeTasks)
        return hasActiveWork ? 0.005 : 0.25
    }

    func call(_ method: String, _ params: BridgeJSON) throws -> BridgeJSON {
        try Task.checkCancellation()
        try open()
        return try exchange(method, params)
    }

    func exchange(_ method: String, _ params: BridgeJSON) throws -> BridgeJSON {
        do {
            return try AppServerRequestBudget.$finishesCurrentExchange.withValue(true) {
                try connection!.call(method, params)
            }
        } catch let AppServerError.serverError(error) {
            throw BridgeFailure(upstreamError: error, method: method)
        } catch {
            disconnect()
            throw error
        }
    }

    // MARK: - MCP 工具执行

    func execute(_ command: BridgeCommand, configurationID: UUID, presentForm: (@Sendable (BridgeJSON) async throws -> BridgeJSON)? = nil) async throws -> BridgeJSON {
        try Task.checkCancellation()
        let configuration = try requireConfiguration(configurationID)
        do {
            switch command {
            case let .submit(submission): return try submit(submission, configuration: configuration)
            case let .wait(task, turn, after, seconds): return try await wait(task: task, turn: turn, after: after, seconds: seconds, configurationID: configurationID, supportsForms: presentForm != nil)
            case let .list(workspace, status, cursor): return try list(workspace: workspace, status: status, cursor: cursor, configurationID: configurationID)
            case let .respond(task, id, options):
                return try await respond(task: task, id: id, configurationID: configurationID, approvalOptions: options, presentForm: presentForm)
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
