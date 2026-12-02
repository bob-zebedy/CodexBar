import Foundation

nonisolated struct BridgeRPCRequest {
    enum Method: String {
        case command = "item/commandExecution/requestApproval"
        case fileChange = "item/fileChange/requestApproval"
        case permissions = "item/permissions/requestApproval"
        case userInput = "item/tool/requestUserInput"
        case elicitation = "mcpServer/elicitation/request"

        var declinedResult: BridgeJSON {
            switch self {
            case .command, .fileChange: ["decision": "decline"]
            case .permissions: ["permissions": [:], "scope": "turn"]
            case .userInput: ["answers": [:]]
            case .elicitation: ["action": "decline", "content": .null, "_meta": .null]
            }
        }
    }

    enum Approval {
        case decision
        case permissions(BridgeJSON)
    }

    enum Form {
        case approval(Approval, scopes: [BridgeApprovalOptions.Scope], details: String)
        case questions(BridgeQuestionForm)
        case mcp(BridgeMCPElicitation)
    }

    enum Reply: Equatable {
        case advance(BridgePendingRequest.Stage)
        case submit(BridgeJSON)
    }

    let id: BridgeJSON
    let method: Method
    let isBlocking: Bool
    let permissions: BridgePermissions
    let form: Form
    let summary: String
    let encodedBytes: Int

    var isApproval: Bool {
        switch form {
        case .approval: true
        case .questions: false
        case let .mcp(elicitation): elicitation.isApproval
        }
    }

    func needsUserThread(under policy: BridgePermissions) -> Bool {
        method == .elicitation && !isApproval && policy.supportsInputException
    }

    var supportsInputException: Bool {
        guard case let .mcp(.input(input)) = form else { return false }
        return input.approval == nil && (input.mode == .form || input.mode == .openAIForm) && input.schema["properties"].fields?.isEmpty == false
    }

    init?(id: BridgeJSON, method: Method, params: BridgeJSON, permissions: BridgePermissions, changedPaths: [String]?, encodedBytes: Int = 0) {
        guard let (form, summary) = Self.parse(method, params: params, changedPaths: changedPaths) else { return nil }
        self.id = id
        self.method = method
        isBlocking = params["isBlocking"] != .bool(false)
        self.permissions = permissions
        self.form = form
        self.summary = summary
        self.encodedBytes = encodedBytes
        guard !isApproval || permissions.approval == .ask else { return nil }
    }

    private static func parse(_ method: Method, params: BridgeJSON, changedPaths: [String]?) -> (Form, String)? {
        let content: String
        let scopes: [BridgeApprovalOptions.Scope]
        let approval: Approval
        switch method {
        case .command:
            guard let command = Self.commandApproval(params) else { return nil }
            (content, scopes) = command
            approval = .decision
        case .fileChange:
            let root = params["grantRoot"].text
            guard changedPaths?.isEmpty == false || root?.hasPrefix("/") == true else { return nil }
            content = ((changedPaths ?? []) + [root].compactMap(\.self)).joined(separator: "\n")
            scopes = [.once, .session]
            approval = .decision
        case .permissions:
            guard Self.permits(params["permissions"]), params["cwd"].text?.hasPrefix("/") == true else { return nil }
            content = (try? params["permissions"].jsonText()) ?? ""
            scopes = [.turn, .session]
            approval = .permissions(params["permissions"])
        case .userInput:
            guard let questions = BridgeQuestionForm(userInput: params["questions"]) else { return nil }
            return (.questions(questions), questions.summary())
        case .elicitation:
            guard let interaction = BridgeMCPElicitation(params) else { return nil }
            return (.mcp(interaction), interaction.summary)
        }
        let reason = params["reason"].text ?? ""
        var lines = [content]
        if method != .fileChange, let cwd = params["cwd"].text {
            lines.append(cwd)
        }
        if !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append(reason)
        }
        let details = lines.filter { !$0.isEmpty }.joined(separator: "\n")
        guard !details.isEmpty, details.utf8.count <= 16384 else { return nil }
        return (.approval(approval, scopes: scopes, details: details), reason.contains(where: { !$0.isWhitespace }) ? reason : content)
    }

    static func changedPaths(in item: BridgeJSON, workspace: String) -> [String]? {
        let changes = item["changes"].elements
        guard !changes.isEmpty, changes.count <= 32 else { return nil }
        var paths: [String] = []
        for change in changes {
            guard let path = change["path"].text, ["add", "delete", "update"].contains(change["kind"]["type"].text) else { return nil }
            for path in [path, change["kind"]["move_path"].text].compactMap(\.self) {
                guard !path.isEmpty, path.utf8.count <= 1024 else { return nil }
                let absolute = path.hasPrefix("/") ? path : (workspace as NSString).appendingPathComponent(path)
                paths.append(CodexPaths.canonicalPath(absolute))
            }
        }
        return paths
    }

    private static func commandApproval(_ params: BridgeJSON) -> (String, [BridgeApprovalOptions.Scope])? {
        guard params["kind"] == .null || params["kind"] == "command", params["additionalPermissions"] == .null else { return nil }
        let context = params["networkApprovalContext"]
        let content: String
        if context != .null {
            guard let host = context["host"].text, !host.isEmpty, let scheme = context["protocol"].text,
                  ["http", "https", "socks5Tcp", "socks5Udp"].contains(scheme) else { return nil }
            content = scheme + "://" + host
        } else {
            guard params["cwd"].text?.hasPrefix("/") == true, let command = params["command"].text, !command.isEmpty else { return nil }
            content = command
        }
        let decisions = params["availableDecisions"]
        var scopes: [BridgeApprovalOptions.Scope] = []
        if decisions == .null || decisions.elements.contains("accept") {
            scopes.append(.once)
        }
        // Codex 未列出选项时, 普通命令仅允许一次, 网络目标可以在会话内复用授权
        if decisions.elements.contains("acceptForSession") || (decisions == .null && context != .null) {
            scopes.append(.session)
        }
        return scopes.isEmpty ? nil : (content, scopes)
    }

    private static func permits(_ requestedPermissions: BridgeJSON) -> Bool {
        guard let raw = requestedPermissions.fields, Set(raw.keys).isSubset(of: ["network", "fileSystem"]) else { return false }
        let network = requestedPermissions["network"]
        if network != .null {
            guard let fields = network.fields, Set(fields.keys).isSubset(of: ["enabled"]),
                  [BridgeJSON.null, .bool(true), .bool(false)].contains(network["enabled"]) else { return false }
        }
        let fs = requestedPermissions["fileSystem"]
        if fs == .null {
            return true
        }
        guard let fields = fs.fields, Set(fields.keys).isSubset(of: ["read", "write", "entries", "globScanMaxDepth"]) else { return false }
        for key in ["read", "write"] where fs[key] != .null {
            guard case let .array(paths) = fs[key], paths.allSatisfy({ $0.text?.hasPrefix("/") == true }) else { return false }
        }
        if fs["entries"] == .null {
            return true
        }
        guard case let .array(entries) = fs["entries"] else { return false }
        return entries.allSatisfy { entry in
            entry["path"]["type"] == "path" && entry["path"]["path"].text?.hasPrefix("/") == true
                && (entry["access"] == "read" || entry["access"] == "write")
        }
    }

    func reply(to response: BridgeJSON, customText: BridgeJSON, presentation: BridgePendingRequest.Presentation) throws -> Reply {
        guard ["accept", "decline", "cancel"].contains(response["action"].text) else { throw BridgeFailure("invalid_form_response") }
        if response["action"] == "decline" {
            return .submit(method.declinedResult)
        }
        let content = response["content"]
        let accepted = response["action"] == "accept"
        switch form {
        case let .approval(approval, scopes, _):
            guard accepted, let decision = content["decision"].text, decision != "deny" else { return .submit(method.declinedResult) }
            guard let scope = BridgeApprovalOptions.Scope(rawValue: decision), scopes.contains(scope) else { throw BridgeFailure("unsupported_approval") }
            if case let .permissions(granted) = approval {
                return .submit(["permissions": granted, "scope": .string(scope == .session ? "session" : "turn")])
            }
            return .submit(["decision": .string(scope == .session ? "acceptForSession" : "accept")])
        case let .questions(form):
            var answers: [String: BridgeJSON] = [:]
            if accepted {
                for question in form.questions {
                    answers[question.key] = try ["answers": [.string(form.answer(question, in: content, customText: customText))]]
                }
            }
            return .submit(["answers": .object(answers)])
        case .mcp:
            guard let step = presentation.mcpStep else { throw BridgeFailure("invalid_form_response") }
            return try step.reply(to: response)
        }
    }
}
