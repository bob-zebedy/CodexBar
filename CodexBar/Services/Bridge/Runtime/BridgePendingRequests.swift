import Foundation

nonisolated struct BridgePendingRequest {
    enum Stage: Equatable {
        case initial, completion, input(BridgeApprovalOptions.Scope)
    }

    struct Presentation {
        let form: BridgeJSON
        var mcpStep: BridgeMCPElicitation.Step?
    }

    enum Source {
        case rpc(BridgeRPCRequest)
        case message(BridgeAsyncQuestions, origin: String)
    }

    let id: String
    let source: Source
    let task: String
    var turn: String
    var stage = Stage.initial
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

    func invalidated(by permissions: BridgePermissions) -> Bool {
        guard case let .rpc(rpc) = source else { return false }
        if rpc.needsUserThread(under: permissions) || rpc.needsUserThread(under: rpc.permissions) {
            return !permissions.usesInteractiveInput || !rpc.permissions.usesInteractiveInput || !rpc.permissions.hasSamePolicy(as: permissions)
        }
        return rpc.isApproval && !rpc.permissions.hasSamePolicy(as: permissions)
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
            return request.isBlocking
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
        case let .rpc(request) where request.isApproval: "approval"
        default: "input"
        }
        var fields: [String: BridgeJSON] = ["requestId": .string(id), "kind": kind, "summary": .string(String(content.prefix(2048)))]
        if submissionUncertain {
            fields["status"] = "outcome_unknown"
        }
        return .object(fields)
    }

    var elicitation: BridgeMCPElicitation? {
        guard case let .rpc(request) = source, case let .mcp(elicitation) = request.form else { return nil }
        return elicitation
    }

    private var requiredModes: Set<BridgeElicitationMode>? {
        if stage == .completion {
            return [.form]
        }
        if let elicitation {
            return elicitation.requiredModes
        }
        return [.form]
    }

    func canPresent(in modes: Set<BridgeElicitationMode>) -> Bool {
        requiredModes?.isSubset(of: modes) == true
    }

    /// 投递结果未确认时暂停作答, 已完成轮次的异步提问还要等历史补读确认是否已有答复
    func isReady(state: BridgeTurnStatus, history: BridgeHistoryStatus) -> Bool {
        !submissionUncertain && (!isMessageQuestion || state != .completed || history == .ready)
    }

    func requiredClient(canInterrupt: Bool) -> String {
        let instruction: String
        if let requiredModes {
            let names = BridgeElicitationMode.allCases.filter { requiredModes.contains($0) }.map { mode in
                switch mode {
                case .form: "MCP forms"
                case .url: "MCP URL elicitation"
                case .legacyOpenAIForm: "openai/form"
                case .openAIForm: "openai/elicitation form mode"
                }
            }
            instruction = "This request requires " + names.joined(separator: " and ") + "."
        } else {
            let thread = UUID(uuidString: task) == nil ? "thread \(task)" : "codex://threads/\(task)"
            let handoff = "Open \(thread) in Codex Desktop connected to the same app-server and finish signing in there. If Desktop uses a separate service, enable the shared background service in CodexBar and relaunch Desktop. Bridge will wait for Codex to resolve the request."
            return handoff + (canInterrupt ? " You can also interrupt this turn." : "")
        }
        return instruction + (canInterrupt ? " You can interrupt this turn." : "")
    }

    func presentation(modes: Set<BridgeElicitationMode>, approvalOptions: BridgeApprovalOptions) -> Presentation? {
        guard canPresent(in: modes) else { return nil }
        switch source {
        case let .rpc(request):
            switch request.form {
            case let .approval(_, scopes, details):
                return .init(form: ["message": .string(details), "requestedSchema": approvalOptions.schema(for: scopes)])
            case let .mcp(elicitation): return elicitation.presentation(modes: modes, options: approvalOptions, stage: stage)
            case let .questions(form): return form.presentation(options: approvalOptions).map { .init(form: $0) }
            }
        case let .message(questions, _):
            return questions.form.presentation(excluding: answered, options: approvalOptions).map { .init(form: $0) }
        }
    }
}

// MARK: - 待答请求的登记与清理

nonisolated struct BridgePendingRequests {
    private static let limit = 64
    static let maximumRPCBytes = 8 * 1024 * 1024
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
        // 异步提问可以跨轮次保留, 单独计数以免占满即时 RPC 的名额
        let sameKind = open.values.filter { $0.isMessageQuestion == request.isMessageQuestion }
        guard sameKind.count < Self.limit else { return false }
        if case let .rpc(rpc) = request.source {
            let used = sameKind.reduce(0) { sum, pending in
                guard case let .rpc(other) = pending.source else { return sum }
                return sum + other.encodedBytes
            }
            guard rpc.encodedBytes <= Self.maximumRPCBytes - used else { return false }
        }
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

    /// 同一请求可能在多个客户端展示, 切换阶段后旧表单的答复就失效了
    mutating func advance(_ id: String, to stage: BridgePendingRequest.Stage) {
        open[id]?.stage = stage
        for presentation in open[id]?.presentations.values ?? [:].values {
            presentation.cancel()
        }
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
            // 轮次正常完成后仍可回答异步提问, 中断或失败时一起关闭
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

    func invalidatedRequests(in tasks: Set<String>, permissions: BridgePermissions) -> [BridgePendingRequest] {
        open.values.filter { tasks.contains($0.task) && $0.invalidated(by: permissions) }
    }

    mutating func removeRequests(for tasks: Set<String>) -> [String: [BridgeRPCRequest]] {
        var rpcsByTask: [String: [BridgeRPCRequest]] = [:]
        for request in open.values where tasks.contains(request.task) {
            close(request.id)
            if case let .rpc(rpc) = request.source {
                rpcsByTask[request.task, default: []].append(rpc)
            }
        }
        files = files.filter { !tasks.contains($0.key.task) }
        return rpcsByTask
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
    /// 等待表单期间其他客户端可能先答复, 返回时重新核对任务归属和表单阶段
    func presentWhilePending(
        _ form: BridgeJSON, task: String, requestID: String, configurationID: UUID,
        using presentForm: @escaping @Sendable (BridgeJSON) async throws -> BridgeJSON
    ) async throws -> BridgeJSON {
        try Task.checkCancellation()
        let stage = try requests.pending(task: task, id: requestID).stage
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
        _ = try requireTask(task, configurationID: configurationID)
        guard try requests.pending(task: task, id: requestID).stage == stage else {
            throw BridgeFailure("request_phase_changed", "Retry codex_respond to continue the current step.")
        }
        return try result.get()
    }
}
