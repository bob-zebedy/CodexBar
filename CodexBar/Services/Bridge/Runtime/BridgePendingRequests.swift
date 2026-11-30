import Foundation

nonisolated struct BridgePendingRequest {
    enum Source {
        case rpc(BridgeRPCRequest)
        case message(BridgeAsyncQuestions, origin: String)
    }

    let id: String
    let source: Source
    let task: String
    var turn: String
    var submissionUncertain = false
    var answered = Set<Int>()
    var presentations: [UUID: Task<BridgeJSON, Error>] = [:]

    var messageID: String? {
        guard case let .message(questions, _) = source else { return nil }
        return questions.itemID
    }

    var isMessageQuestion: Bool {
        messageID != nil
    }

    func disallowsApproval(under permissions: BridgePermissions) -> Bool {
        guard case let .rpc(rpc) = source, rpc.method.isApproval else { return false }
        return !rpc.permissions.hasSamePolicy(as: permissions)
    }

    var questions: BridgeQuestionForm? {
        switch source {
        case let .message(group, _): group.form
        case let .rpc(request):
            if case let .questions(form) = request.form {
                form
            } else {
                nil
            }
        }
    }

    var blocking: Bool {
        if case let .rpc(request) = source {
            return request.params["isBlocking"] != .bool(false)
        }
        return false
    }

    private var content: String {
        switch source {
        case let .rpc(request): request.summary
        case let .message(questions, _): questions.form.summary(excluding: answered)
        }
    }

    var info: BridgeJSON {
        let kind: BridgeJSON = switch source {
        case let .rpc(request) where request.method.isApproval: "approval"
        default: "input"
        }
        var fields: [String: BridgeJSON] = ["requestId": .string(id), "kind": kind, "summary": .string(String(content.prefix(2048)))]
        if submissionUncertain {
            fields["status"] = "outcome_unknown"
        }
        return .object(fields)
    }

    func form(approvalOptions: BridgeApprovalOptions = .init()) -> BridgeJSON? {
        switch source {
        case let .rpc(request):
            switch request.form {
            case let .approval(scopes, details):
                let message = scopes.contains(.session) ? details + "\n\n" + approvalOptions.sessionDescription(for: request) : details
                return ["message": .string(message), "requestedSchema": approvalOptions.schema(for: scopes)]
            case let .input(schema): return ["message": .string(content), "requestedSchema": schema]
            case let .questions(form): return form.presentation(options: approvalOptions)
            }
        case let .message(questions, _):
            return questions.form.presentation(excluding: answered, options: approvalOptions)
        }
    }
}

nonisolated struct BridgePendingRequests {
    private static let limit = 64
    private var open: [String: BridgePendingRequest] = [:]
    private var files: [BridgeTurnKey: [String: [String]]] = [:]

    var hasQuestionCapacity: Bool {
        open.values.lazy.filter(\.isMessageQuestion).count < Self.limit
    }

    func needsFastPolling(activeTasks: [String: BridgeTaskRecord]) -> Bool {
        open.values.contains { !$0.isMessageQuestion || activeTasks[$0.task]?.latestTurnID == $0.turn }
    }

    var blockingTurns: Set<BridgeTurnKey> {
        Set(open.values.filter(\.blocking).map { BridgeTurnKey(task: $0.task, turn: $0.turn) })
    }

    func hasPending(in key: BridgeTurnKey) -> Bool {
        open.values.contains { $0.task == key.task && $0.turn == key.turn && !$0.submissionUncertain }
    }

    func forTurn(_ key: BridgeTurnKey) -> [BridgePendingRequest] {
        open.values.filter { $0.task == key.task && $0.turn == key.turn }.sorted { $0.id < $1.id }
    }

    func pending(task: String, id: String) throws -> BridgePendingRequest {
        guard let request = open[id], request.task == task else { throw BridgeFailure("request_closed") }
        return request
    }

    mutating func insert(_ request: BridgePendingRequest) -> Bool {
        // 异步提问可能留到轮次结束后再答, 与需要即时响应的 RPC 分开计数
        let sameKind = open.values.filter { $0.isMessageQuestion == request.isMessageQuestion }
        guard sameKind.count < Self.limit else { return false }
        open[request.id] = request
        return true
    }

    mutating func includeAnswers(_ indices: Set<Int>, for id: String) -> Set<Int> {
        open[id]?.answered.formUnion(indices)
        return open[id]?.answered ?? indices
    }

    mutating func markSubmissionUncertain(_ id: String) {
        open[id]?.submissionUncertain = true
    }

    mutating func setPresentation(_ presentation: Task<BridgeJSON, Error>?, id: UUID, for requestID: String) {
        open[requestID]?.presentations[id] = presentation
    }

    @discardableResult
    mutating func close(_ id: String) -> BridgePendingRequest? {
        guard let request = open.removeValue(forKey: id) else { return nil }
        for presentation in request.presentations.values {
            presentation.cancel()
        }
        return request
    }

    func question(task: String, item: String) -> BridgePendingRequest? {
        open.values.first { $0.task == task && $0.messageID == item }
    }

    mutating func resolveRPC(task: String, id: BridgeJSON) -> BridgePendingRequest? {
        guard let match = open.values.first(where: {
            guard case let .rpc(rpc) = $0.source else { return false }
            return $0.task == task && rpc.id == id
        }) else { return nil }
        return close(match.id)
    }

    mutating func moveQuestions(task: String, from: String, to: String) {
        for request in open.values where request.task == task && request.turn == from && request.isMessageQuestion {
            open[request.id]?.turn = to
        }
    }

    mutating func closeFinishedRequests(for task: BridgeTaskRecord) -> [BridgePendingRequest] {
        files = files.filter { key, _ in
            key.task != task.id || (key.turn == task.latestTurnID && task.status.isActive)
        }
        let closed = open.values.filter { request in
            guard request.task == task.id else { return false }
            if request.turn != task.latestTurnID {
                return true
            }
            return task.status.isTerminal && !(request.isMessageQuestion && task.status == .completed)
        }
        for request in closed {
            close(request.id)
        }
        return closed
    }

    mutating func disconnect() {
        for id in open.keys {
            close(id)
        }
        files.removeAll()
    }

    func disallowedApprovals(in tasks: Set<String>, permissions: BridgePermissions) -> [BridgePendingRequest] {
        open.values.filter { tasks.contains($0.task) && $0.disallowsApproval(under: permissions) }
    }

    mutating func removeRequests(for tasks: Set<String>) -> [BridgePendingRequest] {
        let declined = open.values.filter { tasks.contains($0.task) && !$0.isMessageQuestion }
        for request in open.values where tasks.contains(request.task) {
            close(request.id)
        }
        files = files.filter { !tasks.contains($0.key.task) }
        return declined
    }

    mutating func recordFiles(_ paths: [String]?, item: String, in key: BridgeTurnKey) {
        if let paths {
            guard files[key] != nil || files.count < Self.limit,
                  files[key]?[item] != nil || (files[key]?.count ?? 0) < 8 else { return }
            files[key, default: [:]][item] = paths
        } else {
            files[key]?[item] = nil
            if files[key]?.isEmpty == true {
                files[key] = nil
            }
        }
    }

    func changedPaths(item: String?, in key: BridgeTurnKey) -> [String]? {
        item.flatMap { files[key]?[$0] }
    }
}

extension BridgeRuntime {
    func presentWhilePending(
        _ form: BridgeJSON, task: String, requestID: String, configurationID: UUID,
        using presentForm: @escaping @Sendable (BridgeJSON) async throws -> BridgeJSON
    ) async throws -> BridgeJSON {
        try Task.checkCancellation()
        _ = try requests.pending(task: task, id: requestID)
        let id = UUID()
        let presentation = Task {
            try Task.checkCancellation()
            return try await presentForm(form)
        }
        requests.setPresentation(presentation, id: id, for: requestID)
        defer { requests.setPresentation(nil, id: id, for: requestID) }
        let result = await withTaskCancellationHandler {
            await presentation.result
        } onCancel: { presentation.cancel() }
        // 工具取消时保持静默, 其他客户端完成请求时向仍在等待的调用报告关闭
        try Task.checkCancellation()
        if presentation.isCancelled {
            _ = try requireTask(task, configurationID: configurationID)
            throw BridgeFailure("request_closed")
        }
        return try result.get()
    }
}
