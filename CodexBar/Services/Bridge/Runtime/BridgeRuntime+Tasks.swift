import Foundation
import os

extension BridgeRuntime {
    func resolveWorkspace(_ input: String) throws -> String {
        guard input.hasPrefix("/"), !input.utf8.contains(0) else { throw BridgeFailure("workspace_required", "Pass the absolute path to the workspace directory.") }
        let path = CodexPaths.canonicalPath(input)
        guard (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw BridgeFailure("workspace_required", "Pass an existing workspace directory.")
        }
        return path
    }

    func attach(_ record: BridgeTaskRecord, clientModes: Set<BridgeElicitationMode>? = nil) throws {
        guard !deletedThreads.contains(record.id) else { throw BridgeFailure("task_not_found") }
        // App 重启后要等客户端重新接管任务才能获知它支持的表单类型, 此前沿用已有订阅
        if routes[record.id] == nil, let clientModes {
            let permissions = try requireConfiguration(record.configurationID).permissions
            let capabilities: BridgeFormCapabilities = subscriptions[record.id] == nil ? BridgeFormCapabilities(clientModes, standardInput: permissions.standardFormInput) : []
            routes[record.id] = ThreadRoute(clientModes: clientModes, capabilities: capabilities)
        }
        if case .reconciling = subscriptions[record.id] {
            try reconcileResumedThread(record.id)
        } else if connection(for: record.id) == nil || subscriptions[record.id]?.isTrackingTask != true {
            try restore(record)
        }
        guard deferredTurnRetry(for: record.id) == nil else { throw BridgeFailure("bridge_reconnecting") }
    }

    func restoreForObservation(_ record: BridgeTaskRecord, clientModes: Set<BridgeElicitationMode>? = nil) throws {
        guard !deletedThreads.contains(record.id) else { return }
        var current = record
        if record.status == .unknown, deferredTurnRetry(for: record.id) == nil {
            try refreshLatestTurnStatus(for: record.id)
            guard let active = activeTasks[record.id] else { return }
            current = active
        }
        do {
            try attach(current, clientModes: clientModes)
        } catch let failure as BridgeFailure where ["workspace_changed", "workspace_required"].contains(failure.code) {
            try refreshLatestTurnStatus(for: record.id)
        }
    }

    func restore(_ record: BridgeTaskRecord) throws {
        let configuration = try requireConfiguration(record.configurationID)
        guard try resolveWorkspace(record.workspace) == record.workspace else { throw BridgeFailure("workspace_changed") }
        var params = try configuration.permissions.threadOptions(workspace: record.workspace, protectedDirectories: protectedDirectories)
        // 空闲线程没有其他订阅者时, 显式传入空的 config 也能让 Codex 重建 MCP 连接
        if routes[record.id]?.needsFormNegotiation == true, params["config"] == nil {
            params["config"] = [:]
        }
        params["threadId"] = .string(record.id)
        params["excludeTurns"] = .bool(true)
        let result = try call("thread/resume", params)
        guard result["thread"]["id"].text == record.id else { throw BridgeFailure("invalid_thread") }
        // 已加载的线程可能沿用旧权限, 下一轮开始前需要核对实际生效的权限
        let policyMatches = (try? configuration.permissions.validate(result, workspace: record.workspace)) != nil
        let activity: ThreadActivity? = if let turn = record.latestTurnID, let status = Self.activeStatus(result["thread"]["status"]) {
            ThreadActivity(turn: turn, status: status)
        } else {
            nil
        }
        subscriptions[record.id] = .reconciling(
            verified: policyMatches ? configuration.permissions : nil,
            userThread: result["thread"]["threadSource"] == "user"
        )
        routes[record.id]?.needsFormNegotiation = false
        try reconcileResumedThread(record.id, resumeActivity: activity)
    }

    // MARK: - 轮次核对

    func refreshLatestTurnStatus(for taskID: String, startedTurn: String? = nil) throws {
        guard let turn = try readTurn(in: taskID), let latest = turn["id"].text, startedTurn == nil || startedTurn == latest else { return }
        if let previous = try taskRecord(for: taskID), let old = previous.latestTurnID, old != latest,
           previous.status == .completed, try store.hasUnconfirmedQuestionReply(for: previous) {
            try ensureQuestionsRecovered(previous, turn: old)
            let reconciled = try taskRecord(for: taskID)?.latestTurnID
            guard reconciled != old else {
                if startedTurn != nil {
                    return
                }
                throw BridgeFailure("outcome_unknown", taskID)
            }
            if startedTurn == reconciled {
                return
            }
        }
        try setStatus(startedTurn == nil ? BridgeTurnStatus(upstream: turn["status"]) : .running, taskID: taskID, turnID: latest)
    }

    func turnDetails(for turn: String, in record: BridgeTaskRecord) throws -> (status: BridgeTurnStatus, entry: BridgeJSON?) {
        if record.latestTurnID == turn {
            return (record.status, nil)
        }
        guard let entry = try readTurn(in: record.id, .matching(turn)) else { throw BridgeFailure("turn_not_found") }
        return (BridgeTurnStatus(upstream: entry["status"]), entry)
    }

    enum TurnLookup {
        case latest, matching(String), following(String)
    }

    struct TurnHistoryReadError: LocalizedError {
        let underlying: any Error
        var errorDescription: String? {
            underlying.localizedDescription
        }
    }

    static var historyReadBudget: AppServerRequestBudget {
        let deadline = Date().addingTimeInterval(5)
        return AppServerRequestBudget.current?.constrained(to: deadline) ?? AppServerRequestBudget(deadline: deadline)
    }

    func readTurn(in thread: String, _ lookup: TurnLookup = .latest) throws -> BridgeJSON? {
        let budget = Self.historyReadBudget
        do {
            return try AppServerRequestBudget.$current.withValue(budget) {
                try budget.check()
                let reader = try connect(.history)
                defer { reader.closeImmediately() }
                let found = try findTurn(in: thread, lookup: lookup, reader: reader, budget: budget)
                reader.close(waitForPeer: false)
                return found
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let AppServerError.serverError(error) {
            throw BridgeFailure(upstreamError: error, method: "thread/turns/list")
        } catch let failure as BridgeFailure {
            throw failure
        } catch {
            throw TurnHistoryReadError(underlying: error)
        }
    }

    private func findTurn(
        in thread: String,
        lookup: TurnLookup,
        reader: any BridgeUpstream,
        budget: AppServerRequestBudget
    ) throws -> BridgeJSON? {
        let limit = if case .latest = lookup {
            1
        } else {
            100
        }
        var newer: BridgeJSON?
        var params: [String: BridgeJSON] = ["threadId": .string(thread), "limit": .integer(limit), "sortDirection": "desc", "itemsView": "notLoaded"]
        var visited = Set<String>()
        repeat {
            try budget.check()
            let page = try reader.call("thread/turns/list", params)
            try budget.check()
            let turns = page["data"].elements
            switch lookup {
            case .latest: return turns.first
            case let .matching(id):
                if let match = turns.first(where: { $0["id"].text == id }) {
                    return match
                }
            case let .following(id):
                for entry in turns {
                    if entry["id"].text == id {
                        return newer
                    }
                    newer = entry
                }
            }
            guard let next = page["nextCursor"].text else { return nil }
            guard visited.insert(next).inserted else { throw BridgeFailure("invalid_history_cursor") }
            params["cursor"] = .string(next)
        } while true
    }

    nonisolated static func activeStatus(_ status: BridgeJSON) -> BridgeTurnStatus? {
        guard status["type"] == "active" else { return nil }
        let waiting = status["activeFlags"].elements.contains { $0 == "waitingOnApproval" || $0 == "waitingOnUserInput" }
        return waiting ? .waiting : .running
    }

    func applyActiveStatus(_ status: BridgeTurnStatus?, to id: String) throws {
        guard let status, let record = try taskRecord(for: id), let turn = record.latestTurnID, record.status.isActive else { return }
        try setStatus(status, taskID: id, turnID: turn)
    }

    func setStatus(_ status: BridgeTurnStatus, taskID: String, turnID: String, beforeUpdatingTurn: () throws -> Void = {}) throws {
        guard var task = try taskRecord(for: taskID), task.latestTurnID != turnID || task.status != status else { return }
        let advanced = task.latestTurnID != turnID || (task.status.isActive && status.isTerminal)
        task.updateTurn(turnID, status: status)
        let store = try store
        try store.db.transaction {
            try beforeUpdatingTurn()
            try store.updateTask(task)
            if advanced {
                try store.finishUnconfirmedClientReplies(for: task)
            }
        }
        rememberStatus(task)
    }

    func rememberStatus(_ task: BridgeTaskRecord) {
        activeTasks[task.id] = task.status.isActive ? task : nil
        for request in requests.closeFinishedRequests(for: task) {
            append(task: task.id, turn: request.turn, event: ["type": "request_closed", "requestId": .string(request.id)])
        }
        if task.status.isTerminal {
            for (id, waiter) in waiters where waiter.task == task.id && waiter.turn == task.latestTurnID {
                wake(id)
            }
        }
    }

    // MARK: - 输入投递与回执

    private enum InputMode {
        case first
        case followUp
        case answer(BridgePendingRequest, startsTurn: Bool)
        case steer(String)

        var startsFirstTurn: Bool {
            if case .first = self {
                return true
            }
            return false
        }

        var question: BridgePendingRequest? {
            if case let .answer(request, _) = self {
                return request
            }
            return nil
        }

        var target: String? {
            switch self {
            case let .steer(turn): turn
            case let .answer(request, startsTurn): startsTurn ? nil : request.turn
            default: nil
            }
        }
    }

    /// 同一操作重试时先核对回执, 线程已经创建但首轮尚未发送时沿用原线程
    func submit(
        _ submission: BridgeSubmission,
        configuration: BridgeConfiguration,
        modes: Set<BridgeElicitationMode>,
        presentForm: @escaping @Sendable (BridgeJSON) async throws -> BridgeJSON
    ) async throws -> BridgeJSON {
        let tool: BridgeTool = switch submission.target {
        case .workspace: .start
        case .task: .reply
        }
        let key = BridgeOperationKey(configurationID: configuration.id, tool: tool, id: "client/" + submission.operationID)
        let fingerprint = submission.argumentsDigest
        try pruneIfNeeded()
        if let pending = interactiveStarts[key], pending.callerCount > 0, pending.digest != fingerprint {
            throw BridgeFailure("operation_conflict")
        }
        let previous = try store.replay(key, digest: fingerprint)
        if case let .receipt(value) = previous {
            return value
        }
        let id: String
        let mode: InputMode
        switch submission.target {
        case let .workspace(path):
            let workspace = try resolveWorkspace(path)
            mode = .first
            if case let .firstTurnPending(createdThread) = previous {
                let original = try requireTask(createdThread, configurationID: configuration.id)
                guard original.workspace == workspace else { throw BridgeFailure("workspace_changed") }
                try attach(original, clientModes: modes)
                id = createdThread
            } else {
                if submission.interactive {
                    return try await startInteractive(
                        submission,
                        in: workspace,
                        key: key,
                        configuration: configuration,
                        modes: modes,
                        presentForm: presentForm
                    )
                }
                return try startTaskWithFirstTurn(
                    submission,
                    in: workspace,
                    key: key,
                    configuration: configuration,
                    modes: modes,
                    registry: nil
                )
            }
        case let .task(taskID, turn):
            let record = try requireTask(taskID, configurationID: configuration.id)
            guard try resolveWorkspace(record.workspace) == record.workspace else { throw BridgeFailure("workspace_changed") }
            try attach(record, clientModes: modes)
            id = taskID
            mode = turn.map(InputMode.steer) ?? .followUp
        }
        return try sendInput(id, mode: mode, operation: key) { (submission.message, fingerprint) }
    }

    private func startTaskWithFirstTurn(
        _ submission: BridgeSubmission,
        in workspace: String,
        key: BridgeOperationKey,
        configuration: BridgeConfiguration,
        modes: Set<BridgeElicitationMode>,
        registry: BridgeInteractiveThreadRegistry?
    ) throws -> BridgeJSON {
        var options = try configuration.permissions.threadOptions(workspace: workspace, protectedDirectories: protectedDirectories)
        options["threadSource"] = registry == nil ? "codexbar_bridge" : "user"
        let route = BridgeFormCapabilities(modes, standardInput: configuration.permissions.standardFormInput)
        try open(route)
        try Task.checkCancellation()
        if let receipt = try store.reserve(key, digest: submission.argumentsDigest, task: nil) {
            return receipt
        }
        let response = try deliver("thread/start", options, key: key, task: nil, route: route)
        guard let id = response["thread"]["id"].text, !id.isEmpty else { throw BridgeFailure("outcome_unknown") }
        privacy.register(id)
        if let registry {
            guard response["thread"]["threadSource"] == "user" else { throw BridgeFailure("outcome_unknown", id) }
            do { try registry.record(id) } catch { throw BridgeFailure("outcome_unknown", id) }
        }
        let task = BridgeTaskRecord(id: id, configurationID: configuration.id, workspace: workspace, title: String(submission.message.prefix(64)))
        do { try store.recordThread(task, for: key) } catch { throw BridgeFailure("outcome_unknown", id) }
        routes[id] = ThreadRoute(clientModes: modes, capabilities: route)
        try configuration.permissions.validate(response, workspace: workspace)
        subscriptions[id] = .verified(configuration.permissions, userThread: registry != nil)
        return try sendInput(id, mode: .first, operation: key) { (submission.message, submission.argumentsDigest) }
    }

    typealias StartReplies = AsyncStream<Result<BridgeJSON, Error>>

    /// 相同操作和参数共用一次交互确认, 每个调用方可以单独退出等待
    final nonisolated class InteractiveStart: Sendable {
        let id: UUID
        let digest: Data
        let task: Task<Void, Never>
        private let callers: OSAllocatedUnfairLock<[UUID: StartReplies.Continuation]>

        init(id: UUID, digest: Data, task: Task<Void, Never>, first: StartReplies.Continuation) {
            self.id = id
            self.digest = digest
            self.task = task
            callers = OSAllocatedUnfairLock(initialState: [id: first])
        }

        var callerCount: Int {
            callers.withLock { $0.count }
        }

        func join(_ id: UUID, digest: Data, reply: StartReplies.Continuation) throws -> Bool {
            try callers.withLock { waiting in
                guard !waiting.isEmpty else { return false }
                guard self.digest == digest else { throw BridgeFailure("operation_conflict") }
                waiting[id] = reply
                return true
            }
        }

        /// 等待上游响应时 actor 可能无法处理取消请求, 最后一个调用方直接取消任务, 以便在预留操作标识前停止
        func cancel(_ id: UUID) {
            let (reply, last) = callers.withLock { waiting in
                (waiting.removeValue(forKey: id), waiting.isEmpty)
            }
            guard let reply else { return }
            if last {
                task.cancel()
            }
            reply.finish()
        }

        func finish(_ result: Result<BridgeJSON, Error>) {
            let replies = callers.withLock { waiting in
                let replies = waiting.values
                waiting.removeAll()
                return replies
            }
            for reply in replies {
                reply.yield(result)
                reply.finish()
            }
        }
    }

    private func startInteractive(
        _ submission: BridgeSubmission,
        in workspace: String,
        key: BridgeOperationKey,
        configuration: BridgeConfiguration,
        modes: Set<BridgeElicitationMode>,
        presentForm: @escaping @Sendable (BridgeJSON) async throws -> BridgeJSON
    ) async throws -> BridgeJSON {
        guard configuration.permissions.usesInteractiveInput, modes.contains(.form), let registry = privacy.interactive else {
            throw BridgeFailure("interactive_input_unavailable", "Enable interactive input for this Bridge configuration and use a client with MCP forms.")
        }
        let caller = UUID()
        let (replies, reply) = StartReplies.makeStream(bufferingPolicy: .bufferingNewest(1))
        let pending: InteractiveStart
        if let current = interactiveStarts[key], try current.join(caller, digest: submission.argumentsDigest, reply: reply) {
            pending = current
        } else {
            let task = Task {
                let result: Result<BridgeJSON, Error>
                do {
                    try await confirmInteractiveTask(submission.message, in: workspace, presentForm: presentForm)
                    // 用户确认期间权限和目录指向都可能变化, 重新核对后再创建线程
                    guard try requireConfiguration(configuration.id).permissions == configuration.permissions else { throw BridgeFailure("policy_mismatch") }
                    guard try resolveWorkspace(workspace) == workspace else { throw BridgeFailure("workspace_changed") }
                    try registry.prepare()
                    result = try .success(startTaskWithFirstTurn(
                        submission,
                        in: workspace,
                        key: key,
                        configuration: configuration,
                        modes: modes,
                        registry: registry
                    ))
                } catch is CancellationError {
                    result = .failure(BridgeFailure("client_form_expired"))
                } catch {
                    result = .failure(error)
                }
                // 同一操作可能已发起新的确认, 迟到的旧答复不能结束这次重试
                if interactiveStarts[key]?.id == caller {
                    interactiveStarts.removeValue(forKey: key)?.finish(result)
                }
            }
            pending = InteractiveStart(id: caller, digest: submission.argumentsDigest, task: task, first: reply)
            interactiveStarts[key] = pending
        }
        return try await withTaskCancellationHandler {
            var iterator = replies.makeAsyncIterator()
            guard let result = await iterator.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return try result.get()
        } onCancel: { pending.cancel(caller) }
    }

    func cancelInteractiveStarts(for configurationID: UUID? = nil, error: BridgeFailure) {
        for (key, pending) in interactiveStarts where configurationID == nil || key.configurationID == configurationID {
            interactiveStarts[key] = nil
            pending.task.cancel()
            pending.finish(.failure(error))
        }
    }

    private func confirmInteractiveTask(
        _ message: String, in workspace: String, presentForm: @Sendable (BridgeJSON) async throws -> BridgeJSON
    ) async throws {
        try Task.checkCancellation()
        let form = BridgeApprovalOptions(locale: Locale.preferredLanguages.first).interactiveTask(workspace: workspace, message: message)
        let reply = try await presentForm(form)
        try Task.checkCancellation()
        guard reply["action"] == "accept", reply["content"]["decision"] == "confirm" else { throw BridgeFailure("interactive_start_declined") }
    }

    /// 上游明确拒绝或不支持请求时, 普通提交记为失败, 提问则允许重新作答
    /// 断线时无法判断上游是否已收到消息, 保留未决记录以免重复投递
    private func deliver(
        _ method: String,
        _ params: [String: BridgeJSON],
        key: BridgeOperationKey,
        task: String?,
        route: BridgeFormCapabilities,
        question: Bool = false
    ) throws -> BridgeJSON {
        do {
            return try exchange(method, params, route: route)
        } catch let failure as BridgeFailure where ["codex_rejected", "unsupported_capability"].contains(failure.code) {
            do {
                if question {
                    try store.release(key)
                } else {
                    try store.fail(key, error: failure)
                }
            } catch { throw BridgeFailure("outcome_unknown", task ?? "") }
            throw failure
        } catch {
            throw BridgeFailure("outcome_unknown", task ?? "")
        }
    }

    private func prepareInput(_ id: String, mode: InputMode) throws -> BridgeTaskRecord {
        if !mode.startsFirstTurn, mode.target == nil {
            try refreshLatestTurnStatus(for: id)
        }
        guard let current = try taskRecord(for: id) else { throw BridgeFailure("task_not_found") }
        if let target = mode.target {
            guard current.latestTurnID == target, current.status.isActive else { throw BridgeFailure("turn_changed") }
            let permissions = try requireConfiguration(current.configurationID).permissions
            guard subscriptions[id]?.hasVerifiedPolicy(permissions) == true else { throw BridgeFailure("policy_mismatch") }
        } else {
            if case .first = mode, current.latestTurnID != nil {
                throw BridgeFailure("turn_changed")
            }
            if let question = mode.question {
                guard current.latestTurnID == question.turn, current.status == .completed else { throw BridgeFailure("turn_changed") }
                try ensureQuestionsRecovered(current, turn: question.turn)
            }
            guard !current.status.isActive, current.status != .unknown else { throw BridgeFailure("turn_active") }
            // 准备下一轮时可能重建订阅并更新任务, 发送前再核对一次轮次
            try prepareNextTurn(current)
            guard let refreshed = try taskRecord(for: id),
                  !refreshed.status.isActive,
                  refreshed.status != .unknown else {
                throw BridgeFailure("turn_active")
            }
            if mode.startsFirstTurn, refreshed.latestTurnID != nil {
                throw BridgeFailure("turn_changed")
            }
            if let question = mode.question {
                guard refreshed.latestTurnID == question.turn else { throw BridgeFailure("turn_changed") }
            }
            return refreshed
        }
        return current
    }

    private func sendInput(
        _ id: String,
        mode: InputMode,
        operation: BridgeOperationKey,
        input: () throws -> (message: String, digest: Data)
    ) throws -> BridgeJSON {
        var current = try prepareInput(id, mode: mode)
        let (message, digest) = try input()
        var params: [String: BridgeJSON] = ["threadId": .string(id), "input": [["type": "text", "text": .string(message), "text_elements": []]]]
        let target = mode.target
        if let target {
            params["expectedTurnId"] = .string(target)
        }
        let question = mode.question
        // 预留操作标识前检查取消, 预留后等上游回执, 否则重试时无法判断是否已经送达
        let owner = route(for: id)
        try open(owner)
        try Task.checkCancellation()
        if case .first = mode {
            try store.beginFirstTurn(operation)
        } else if let receipt = try store.reserve(operation, digest: digest, task: id) {
            return receipt
        }
        let response = try deliver(
            target == nil ? "turn/start" : "turn/steer",
            params,
            key: operation,
            task: id,
            route: owner,
            question: question != nil
        )
        let turn: String
        let cursorPosition: Int
        var updatedTask: BridgeTaskRecord?
        if let target {
            guard response["turnId"].text == target else { throw BridgeFailure("outcome_unknown", id) }
            turn = target
            cursorPosition = buffers[target]?.sequence ?? 0
        } else {
            guard let started = response["turn"]["id"].text, !started.isEmpty else { throw BridgeFailure("outcome_unknown", id) }
            turn = started
            cursorPosition = 0
            current.updateTurn(turn, status: BridgeTurnStatus(upstream: response["turn"]["status"]))
            updatedTask = current
        }
        let buffer = ensureBuffer(turn, task: id)
        let cursor = BridgeCursor(epoch: buffer.epoch, task: id, turn: turn, sequence: cursorPosition)
        do {
            try commitInput(operation, cursor: cursor, updatedTask: updatedTask, previous: question?.turn, answered: question?.messageID)
        } catch { throw BridgeFailure("outcome_unknown", id) }
        return cursor.receipt
    }

    func commitInput(
        _ operation: BridgeOperationKey,
        cursor: BridgeCursor,
        updatedTask: BridgeTaskRecord?,
        previous: String?,
        answered item: String?
    ) throws {
        try store.complete(operation, cursor: cursor, task: updatedTask) {
            if let previous, updatedTask != nil {
                try carryQuestions(task: cursor.task, from: previous, to: cursor.turn)
            }
            if let item {
                try store.markQuestionClosed(task: cursor.task, item: item, turn: cursor.turn)
            }
        }
        if let updatedTask {
            if let previous {
                requests.moveQuestions(task: cursor.task, from: previous, to: cursor.turn)
            }
            buffers[cursor.turn]?.needsHistory = previous != nil
            rememberStatus(updatedTask)
        }
    }

    private func carryQuestions(task: String, from previous: String, to turn: String) throws {
        try store.moveCarriedQuestions(task: task, from: previous, to: turn)
        for request in requests.forTurn(.init(task: task, turn: previous)) {
            if case let .message(questions, origin) = request.source {
                try store.carryQuestion(task: task, item: questions.itemID, from: origin, to: turn)
            }
        }
    }

    // MARK: - 表单答复

    private func pending(task taskID: String, id: String, configurationID: UUID) throws -> BridgePendingRequest {
        _ = try requireTask(taskID, configurationID: configurationID)
        let request = try requests.pending(task: taskID, id: id)
        if request.submissionUncertain {
            throw BridgeFailure("outcome_unknown", taskID)
        }
        return request
    }

    func respond(
        task: String,
        id: String,
        configurationID: UUID,
        approvalOptions: BridgeApprovalOptions,
        modes: Set<BridgeElicitationMode>,
        presentForm: @escaping @Sendable (BridgeJSON) async throws -> BridgeJSON
    ) async throws -> BridgeJSON {
        var request = try pending(task: task, id: id, configurationID: configurationID)
        let requestID = BridgeJSON.string(id)
        while let presentation = request.presentation(modes: modes, approvalOptions: approvalOptions) {
            let stage = request.stage
            var response = try await presentWhilePending(
                presentation.form,
                task: task,
                requestID: id,
                configurationID: configurationID,
                using: presentForm
            )
            // 用户填表期间, 请求可能已关闭或进入下一步
            request = try pending(task: task, id: id, configurationID: configurationID)
            guard request.stage == stage else { throw BridgeFailure("request_phase_changed") }
            var customText = BridgeJSON.null
            if response["action"] == "accept", let textForm = try request.questions?.customTextForm(for: response["content"], excluding: request.answered, options: approvalOptions) {
                let followUp = try await presentWhilePending(
                    textForm,
                    task: task,
                    requestID: id,
                    configurationID: configurationID,
                    using: presentForm
                )
                try Task.checkCancellation()
                request = try pending(task: task, id: id, configurationID: configurationID)
                if followUp["action"] == "accept" {
                    customText = followUp["content"]
                } else {
                    response = followUp
                }
            }
            switch request.source {
            case let .rpc(rpc):
                if try request.invalidated(by: requireConfiguration(configurationID).permissions) {
                    try decline(request)
                    throw BridgeFailure("request_closed")
                }
                switch try rpc.reply(to: response, customText: customText, presentation: presentation) {
                case let .advance(next):
                    requests.advance(id, to: next)
                    append(task: task, turn: request.turn, event: ["type": "request_updated", "requestId": requestID])
                    request = try pending(task: task, id: id, configurationID: configurationID)
                case let .submit(result):
                    try Task.checkCancellation()
                    try submitRPCResult(result, for: request, rpc: rpc)
                    return ["status": "submitted", "requestId": requestID]
                }
            case let .message(questions, origin):
                try Task.checkCancellation()
                switch response["action"] {
                case "decline", "cancel":
                    try store.markQuestionClosed(task: task, item: questions.itemID, turn: request.turn)
                    requests.close(request.id)
                    append(task: task, turn: request.turn, event: ["type": "request_closed", "requestId": requestID])
                    return ["status": "dismissed", "requestId": requestID]
                case "accept": break
                default: throw BridgeFailure("invalid_form_response")
                }
                let key = try BridgeOperationKey.question(configurationID, task: task, origin: origin, item: questions.itemID)
                let receipt = try submitQuestionReply(
                    response["content"],
                    customText: customText,
                    questions: questions,
                    request: request,
                    key: key,
                    clientModes: modes
                )
                requests.close(request.id)
                append(task: task, turn: request.turn, event: ["type": "response_submitted", "requestId": requestID])
                return ["status": "submitted", "requestId": requestID, "taskId": receipt["taskId"], "turnId": receipt["turnId"], "cursor": receipt["cursor"]]
            }
        }
        throw try BridgeFailure("client_form_required", request.requiredClient(canInterrupt: taskRecord(for: task)?.status.isActive == true))
    }

    private func submitQuestionReply(
        _ content: BridgeJSON,
        customText: BridgeJSON,
        questions: BridgeAsyncQuestions,
        request: BridgePendingRequest,
        key: BridgeOperationKey,
        clientModes: Set<BridgeElicitationMode>
    ) throws -> BridgeJSON {
        let task = request.task
        guard let original = try taskRecord(for: task), original.latestTurnID == request.turn else { throw BridgeFailure("turn_changed") }
        guard try resolveWorkspace(original.workspace) == original.workspace else { throw BridgeFailure("workspace_changed") }
        try attach(original, clientModes: clientModes)
        guard let current = try taskRecord(for: task), current.latestTurnID == request.turn else { throw BridgeFailure("turn_changed") }

        func send(startsTurn: Bool) throws -> BridgeJSON {
            try sendInput(task, mode: .answer(request, startsTurn: startsTurn), operation: key) {
                // 发送前的历史补读可能发现其他客户端刚刚答过的题
                let latest = try pending(task: task, id: request.id, configurationID: key.configurationID)
                let message = try questions.reply(to: content, customText: customText, excluding: latest.answered)
                return (message, BridgeStore.digest(Data(message.utf8)))
            }
        }
        do {
            if current.status.isActive {
                do {
                    return try send(startsTurn: false)
                } catch let failure as BridgeFailure where failure.code == "codex_rejected" {
                    // 上游明确拒绝后才检查原轮次是否结束
                }
            }
            return try send(startsTurn: true)
        } catch let failure as BridgeFailure where failure.code == "outcome_unknown" {
            _ = ensureBuffer(request.turn, task: task)
            requests.markSubmissionUncertain(request.id)
            buffers[request.turn]?.needsHistory = true
            throw failure
        }
    }

    func decline(_ request: BridgePendingRequest) throws {
        guard case let .rpc(rpc) = request.source else { throw BridgeFailure("request_closed") }
        try submitRPCResult(rpc.method.declinedResult, for: request, rpc: rpc)
    }

    private func submitRPCResult(_ result: BridgeJSON, for request: BridgePendingRequest, rpc: BridgeRPCRequest) throws {
        try sendRPCResponse(result, to: rpc.method, id: rpc.id, task: request.task)
        requests.close(request.id)
        append(task: request.task, turn: request.turn, event: ["type": "response_submitted", "requestId": .string(request.id)])
    }

    func sendRPCResponse(_ result: BridgeJSON, to method: BridgeRPCRequest.Method, id: BridgeJSON, task: String) throws {
        guard let connection = connection(for: task) else { throw BridgeFailure("request_closed") }
        do {
            try AppServerRequestBudget.$finishesCurrentExchange.withValue(true) {
                try connection.answer(method, id: id, result: result)
            }
        } catch {
            disconnect(route(for: task))
            throw BridgeFailure("outcome_unknown")
        }
    }
}
