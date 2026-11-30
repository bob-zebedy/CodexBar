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

        var isApproval: Bool {
            switch self {
            case .command, .fileChange, .permissions: true
            case .userInput, .elicitation: false
            }
        }
    }

    enum Form {
        case approval(scopes: [BridgeApprovalOptions.Scope], details: String)
        case questions(BridgeQuestionForm)
        case input(BridgeJSON)
    }

    let id: BridgeJSON
    let method: Method
    let params: BridgeJSON
    let permissions: BridgePermissions
    let form: Form
    let summary: String

    init?(id: BridgeJSON, method: Method, params: BridgeJSON, permissions: BridgePermissions, changedPaths: [String]?) {
        guard !method.isApproval || permissions.approval == .ask else { return nil }
        self.id = id
        self.method = method
        self.params = params
        self.permissions = permissions

        let content: String
        let scopes: [BridgeApprovalOptions.Scope]
        switch method {
        case .command:
            guard let approval = Self.commandApproval(params) else { return nil }
            (content, scopes) = approval
        case .fileChange:
            let root = params["grantRoot"].text
            guard changedPaths?.isEmpty == false || root?.hasPrefix("/") == true else { return nil }
            content = ((changedPaths ?? []) + [root].compactMap(\.self)).joined(separator: "\n")
            scopes = [.once, .session]
        case .permissions:
            guard Self.permits(params["permissions"]), params["cwd"].text?.hasPrefix("/") == true else { return nil }
            content = (try? params["permissions"].jsonText()) ?? ""
            scopes = [.turn, .session]
        case .userInput:
            guard let questions = BridgeQuestionForm(userInput: params["questions"]) else { return nil }
            form = .questions(questions)
            summary = questions.summary()
            return
        case .elicitation:
            guard params["mode"] == "form", params["_meta"] == .null, params["requestedSchema"]["type"] == "object" else { return nil }
            form = .input(params["requestedSchema"])
            summary = params["message"].text ?? ""
            return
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
        form = .approval(scopes: scopes, details: details)
        summary = reason.contains(where: { !$0.isWhitespace }) ? reason : content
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

    func answer(_ response: BridgeJSON, customText: BridgeJSON = .null) throws -> BridgeJSON {
        guard ["accept", "decline", "cancel"].contains(response["action"].text) else { throw BridgeFailure("invalid_form_response") }
        if response["action"] == "decline" {
            return method.declinedResult
        }
        let content = response["content"]
        let accepted = response["action"] == "accept"
        switch form {
        case let .approval(scopes, _):
            guard accepted, let decision = content["decision"].text, decision != "deny" else { return method.declinedResult }
            guard let scope = BridgeApprovalOptions.Scope(rawValue: decision), scopes.contains(scope) else { throw BridgeFailure("unsupported_approval") }
            if method == .permissions {
                return ["permissions": params["permissions"], "scope": .string(scope == .session ? "session" : "turn")]
            }
            return ["decision": .string(scope == .session ? "acceptForSession" : "accept")]
        case let .questions(form):
            var answers: [String: BridgeJSON] = [:]
            if accepted {
                for question in form.questions {
                    answers[question.key] = try ["answers": [.string(form.answer(question, in: content, customText: customText))]]
                }
            }
            return ["answers": .object(answers)]
        case .input: return ["action": response["action"], "content": accepted ? content : .null, "_meta": .null]
        }
    }
}
