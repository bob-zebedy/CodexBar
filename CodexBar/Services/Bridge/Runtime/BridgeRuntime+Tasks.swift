import Foundation

extension BridgeRuntime {
    func resolveWorkspace(_ input: String) throws -> String {
        guard input.hasPrefix("/"), !input.utf8.contains(0) else { throw BridgeFailure("workspace_required", "Pass the absolute path to the workspace directory.") }
        let path = CodexPaths.canonicalPath(input)
        guard (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw BridgeFailure("workspace_required", "Pass an existing workspace directory.")
        }
        return path
    }

    func attach(_ record: BridgeTaskRecord) throws {
        guard !deletedThreads.contains(record.id) else { throw BridgeFailure("task_not_found") }
        if connection == nil || subscriptions[record.id]?.isTrackingTask != true {
            try restore(record)
        }
    }

    func restoreForObservation(_ record: BridgeTaskRecord) throws {
        guard !deletedThreads.contains(record.id) else { return }
        var current = record
        if record.status == .unknown {
            try refreshLatestTurnStatus(for: record.id)
            guard let active = activeTasks[record.id] else { return }
            current = active
        }
        do {
            try attach(current)
        } catch let failure as BridgeFailure where ["workspace_changed", "workspace_required"].contains(failure.code) {
            try refreshLatestTurnStatus(for: record.id)
        }
    }

    func restore(_ record: BridgeTaskRecord) throws {
        let configuration = try requireConfiguration(record.configurationID)
        guard try resolveWorkspace(record.workspace) == record.workspace else { throw BridgeFailure("workspace_changed") }
        var params = try configuration.permissions.threadOptions(workspace: record.workspace, bridgeDirectory: directory)
        params["threadId"] = .string(record.id)
        params["excludeTurns"] = .bool(true)
        let result = try call("thread/resume", .object(params))
        guard result["thread"]["id"].text == record.id else { throw BridgeFailure("invalid_thread") }
        // 已加载的线程可能沿用旧权限, 下一轮开始前需要核对实际生效的权限
        let policyMatches = (try? configuration.permissions.validate(result, workspace: record.workspace)) != nil
        try refreshLatestTurnStatus(for: record.id)
        try applyActiveFlags(result["thread"]["status"], to: record.id)
        subscriptions[record.id] = policyMatches ? .verified(configuration.permissions) : .unverified
    }

    private func prepareNextTurn(_ task: BridgeTaskRecord) throws {
        let permissions = try requireConfiguration(task.configurationID).permissions
        guard subscriptions[task.id]?.hasVerifiedPolicy(permissions) != true else { return }
        _ = try call("thread/unsubscribe", ["threadId": .string(task.id)])
        subscriptions[task.id] = nil
        try restore(task)
        guard subscriptions[task.id]?.hasVerifiedPolicy(permissions) == true else {
            throw BridgeFailure("policy_mismatch", "Codex has not applied the updated permissions to this thread. Start a new task to use them.")
        }
        guard try taskRecord(for: task.id)?.status.isActive != true else { throw BridgeFailure("turn_active") }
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
                defer { reader.close() }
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
                    let page = try reader.call("thread/turns/list", .object(params))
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

    func applyActiveFlags(_ status: BridgeJSON, to id: String) throws {
        guard status["type"] == "active", let record = try taskRecord(for: id), let turn = record.latestTurnID,
              record.status.isActive else { return }
        let waiting = status["activeFlags"].elements.contains { $0 == "waitingOnApproval" || $0 == "waitingOnUserInput" }
        try setStatus(waiting ? .waiting : .running, taskID: id, turnID: turn)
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

    func submit(_ submission: BridgeSubmission, configuration: BridgeConfiguration) throws -> BridgeJSON {
        let tool: BridgeTool = switch submission.target {
        case .workspace: .start
        case .task: .reply
        }
        let key = BridgeOperationKey(configurationID: configuration.id, tool: tool, id: "client/" + submission.operationID)
        let fingerprint = submission.argumentsDigest
        try pruneIfNeeded()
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
                try attach(original)
                id = createdThread
            } else {
                var options = try configuration.permissions.threadOptions(workspace: workspace, bridgeDirectory: directory)
                options["threadSource"] = "codexbar_bridge"
                try open()
                try Task.checkCancellation()
                if let receipt = try store.reserve(key, digest: fingerprint, task: nil) {
                    return receipt
                }
                let response = try deliver("thread/start", .object(options), key: key, task: nil)
                guard let created = response["thread"]["id"].text, !created.isEmpty else { throw BridgeFailure("outcome_unknown") }
                id = created
                BridgeLogPrivacy.shared.register(id)
                let task = BridgeTaskRecord(id: id, configurationID: configuration.id, workspace: workspace, title: String(submission.message.prefix(64)))
                do { try store.recordThread(task, for: key) } catch { throw BridgeFailure("outcome_unknown", id) }
                try configuration.permissions.validate(response, workspace: workspace)
                subscriptions[id] = .verified(configuration.permissions)
            }
        case let .task(taskID, turn):
            let record = try requireTask(taskID, configurationID: configuration.id)
            guard try resolveWorkspace(record.workspace) == record.workspace else { throw BridgeFailure("workspace_changed") }
            try attach(record)
            id = taskID
            mode = turn.map(InputMode.steer) ?? .followUp
        }
        return try sendInput(id, mode: mode, operation: key) { (submission.message, fingerprint) }
    }

    private func deliver(_ method: String, _ params: BridgeJSON, key: BridgeOperationKey, task: String?, question: Bool = false) throws -> BridgeJSON {
        do {
            return try exchange(method, params)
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
            try prepareNextTurn(current)
            if let question = mode.question {
                guard try taskRecord(for: id)?.latestTurnID == question.turn else { throw BridgeFailure("turn_changed") }
            }
        }
        return current
    }

    private func sendInput(_ id: String, mode: InputMode, operation: BridgeOperationKey, input: () throws -> (message: String, digest: Data)) throws -> BridgeJSON {
        var current = try prepareInput(id, mode: mode)
        let (message, digest) = try input()
        var params: [String: BridgeJSON] = ["threadId": .string(id), "input": [["type": "text", "text": .string(message), "text_elements": []]]]
        let target = mode.target
        if let target {
            params["expectedTurnId"] = .string(target)
        }
        let question = mode.question
        // 发送前先处理取消, 预留操作标识后要等上游回执, 否则重试时无法判断是否已经送达
        try open()
        try Task.checkCancellation()
        if case .first = mode {
            try store.beginFirstTurn(operation)
        } else if let receipt = try store.reserve(operation, digest: digest, task: id) {
            return receipt
        }
        let response = try deliver(target == nil ? "turn/start" : "turn/steer", .object(params), key: operation, task: id, question: question != nil)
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

    func commitInput(_ operation: BridgeOperationKey, cursor: BridgeCursor, updatedTask: BridgeTaskRecord?, previous: String?, answered item: String?) throws {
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

    static func formRequiredMessage(canInterrupt: Bool) -> String {
        let instruction = "Use the same Bridge token in a session that supports MCP forms"
        return instruction + (canInterrupt ? ", or interrupt the turn." : ".")
    }

    func respond(
        task: String,
        id: String,
        configurationID: UUID,
        approvalOptions: BridgeApprovalOptions,
        presentForm: (@Sendable (BridgeJSON) async throws -> BridgeJSON)?
    ) async throws -> BridgeJSON {
        let first = try pending(task: task, id: id, configurationID: configurationID)
        guard let presentForm, let form = first.form(approvalOptions: approvalOptions) else {
            throw try BridgeFailure("client_form_required", Self.formRequiredMessage(canInterrupt: taskRecord(for: task)?.status.isActive == true))
        }
        var response = try await presentWhilePending(form, task: task, requestID: id, configurationID: configurationID, using: presentForm)
        try Task.checkCancellation()
        // 每次填表期间, 客户端可能被撤权, 请求也可能已关闭或被其他客户端回答
        var request = try pending(task: task, id: id, configurationID: configurationID)
        var customText = BridgeJSON.null
        if response["action"] == "accept", let questions = request.questions,
           let textForm = try questions.customTextForm(for: response["content"], excluding: request.answered, options: approvalOptions) {
            let followUp = try await presentWhilePending(textForm, task: task, requestID: id, configurationID: configurationID, using: presentForm)
            try Task.checkCancellation()
            request = try pending(task: task, id: id, configurationID: configurationID)
            if followUp["action"] == "accept" {
                customText = followUp["content"]
            } else {
                response = followUp
            }
        }
        let requestID = BridgeJSON.string(request.id)
        guard case let .message(questions, origin) = request.source else {
            if try request.disallowsApproval(under: requireConfiguration(configurationID).permissions) {
                try resolve(request, response: ["action": "decline"])
                throw BridgeFailure("request_closed")
            }
            try resolve(request, response: response, customText: customText)
            return ["status": "submitted", "requestId": requestID]
        }
        switch response["action"] {
        case "decline", "cancel":
            try store.markQuestionClosed(task: task, item: questions.itemID, turn: request.turn)
            requests.close(request.id)
            append(task: request.task, turn: request.turn, event: ["type": "request_closed", "requestId": requestID])
            return ["status": "dismissed", "requestId": requestID]
        case "accept": break
        default: throw BridgeFailure("invalid_form_response")
        }
        let key = try BridgeOperationKey.question(configurationID, task: task, origin: origin, item: questions.itemID)
        let receipt = try submitQuestionReply(response["content"], customText: customText, questions: questions, request: request, key: key)
        requests.close(request.id)
        append(task: task, turn: request.turn, event: ["type": "response_submitted", "requestId": requestID])
        return ["status": "submitted", "requestId": requestID, "taskId": receipt["taskId"], "turnId": receipt["turnId"], "cursor": receipt["cursor"]]
    }

    private func submitQuestionReply(_ content: BridgeJSON, customText: BridgeJSON, questions: BridgeAsyncQuestions, request: BridgePendingRequest, key: BridgeOperationKey) throws -> BridgeJSON {
        let task = request.task
        guard let original = try taskRecord(for: task), original.latestTurnID == request.turn else { throw BridgeFailure("turn_changed") }
        guard try resolveWorkspace(original.workspace) == original.workspace else { throw BridgeFailure("workspace_changed") }
        try attach(original)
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

    func resolve(_ request: BridgePendingRequest, response: BridgeJSON, customText: BridgeJSON = .null) throws {
        guard case let .rpc(rpc) = request.source else { throw BridgeFailure("request_closed") }
        try sendRPCResponse(rpc.answer(response, customText: customText), to: rpc.method, id: rpc.id)
        requests.close(request.id)
        append(task: request.task, turn: request.turn, event: ["type": "response_submitted", "requestId": .string(request.id)])
    }

    func sendRPCResponse(_ result: BridgeJSON, to method: BridgeRPCRequest.Method, id: BridgeJSON) throws {
        guard let connection else { throw BridgeFailure("request_closed") }
        do {
            try AppServerRequestBudget.$finishesCurrentExchange.withValue(true) {
                try connection.answer(method, id: id, result: result)
            }
        } catch {
            disconnect()
            throw BridgeFailure("outcome_unknown")
        }
    }
}
