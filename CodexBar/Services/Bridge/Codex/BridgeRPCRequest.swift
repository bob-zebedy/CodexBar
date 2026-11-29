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

    let id: BridgeJSON
    let method: Method
    let params: BridgeJSON
    let permissions: BridgePermissions
    let changedPaths: [String]?

    static func changedPaths(in item: BridgeJSON, project: String) -> [String]? {
        let changes = item["changes"].elements
        guard !changes.isEmpty, changes.count <= 32 else { return nil }
        var paths: [String] = []
        for change in changes {
            guard let path = change["path"].text, ["add", "delete", "update"].contains(change["kind"]["type"].text) else { return nil }
            for path in [path, change["kind"]["move_path"].text].compactMap(\.self) {
                guard !path.isEmpty, path.utf8.count <= 1024 else { return nil }
                let absolute = path.hasPrefix("/") ? path : (project as NSString).appendingPathComponent(path)
                paths.append(CodexPaths.canonicalPath(absolute))
            }
        }
        return paths
    }

    private var requestContent: String {
        switch method {
        case .command: networkDestination ?? params["command"].text ?? ""
        case .fileChange:
            ((changedPaths ?? []) + [params["grantRoot"].text].compactMap(\.self)).joined(separator: "\n")
        case .permissions: (try? params["permissions"].jsonText()) ?? ""
        case .elicitation: params["message"].text ?? ""
        case .userInput: params["questions"].elements.compactMap { $0["question"].text }.joined(separator: "\n")
        }
    }

    var summary: String {
        if method.isApproval, let reason = params["reason"].text, reason.contains(where: { !$0.isWhitespace }) {
            return reason
        }
        return requestContent
    }

    enum Form {
        case approval([BridgeApprovalOptions.Scope])
        case input(BridgeJSON)
    }

    var networkDestination: String? {
        let context = params["networkApprovalContext"]
        guard let host = context["host"].text, !host.isEmpty, let scheme = context["protocol"].text,
              ["http", "https", "socks5Tcp", "socks5Udp"].contains(scheme) else { return nil }
        return scheme + "://" + host
    }

    var approvalDetails: String {
        var details = [requestContent]
        if method == .command || method == .permissions, let cwd = params["cwd"].text {
            details.append(cwd)
        }
        if let reason = params["reason"].text, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            details.append(reason)
        }
        return details.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func permits(_ requestedPermissions: BridgeJSON) -> Bool {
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

    var form: Form? {
        if method.isApproval {
            guard permissions.approval == .ask, !approvalDetails.isEmpty, approvalDetails.utf8.count <= 16384 else { return nil }
        }
        switch method {
        case .command:
            guard params["kind"] == .null || params["kind"] == "command", params["additionalPermissions"] == .null else { return nil }
            if params["networkApprovalContext"] != .null {
                guard networkDestination != nil else { return nil }
            } else {
                guard params["cwd"].text?.hasPrefix("/") == true, params["command"].text?.isEmpty == false else { return nil }
            }
            let decisions = params["availableDecisions"]
            var scopes: [BridgeApprovalOptions.Scope] = []
            if decisions == .null || decisions.elements.contains("accept") {
                scopes.append(.once)
            }
            // Codex 未列出选项时, 普通命令仅允许一次, 网络目标可以在会话内复用授权
            if decisions.elements.contains("acceptForSession") || (decisions == .null && networkDestination != nil) {
                scopes.append(.session)
            }
            return scopes.isEmpty ? nil : .approval(scopes)
        case .permissions:
            guard permits(params["permissions"]), params["cwd"].text?.hasPrefix("/") == true else { return nil }
            return .approval([.turn, .session])
        case .fileChange:
            let root = params["grantRoot"].text
            guard changedPaths?.isEmpty == false || root?.hasPrefix("/") == true else { return nil }
            return .approval([.once, .session])
        case .userInput:
            return questionForm.map { .input($0.schema) }
        case .elicitation:
            guard params["mode"] == "form", params["_meta"] == .null, params["requestedSchema"]["type"] == "object" else { return nil }
            return .input(params["requestedSchema"])
        }
    }

    private var questionForm: BridgeQuestionForm? {
        var questions: [BridgeQuestionForm.Question] = []
        var keys = Set<String>()
        for question in params["questions"].elements {
            guard question["isSecret"] != .bool(true), let key = try? question.required("id"),
                  let title = question["question"].text, keys.insert(key).inserted else { return nil }
            let options = question["options"].elements.compactMap { $0["label"].text }
            questions.append(.init(key: key, title: title, options: options, allowsOther: question["isOther"] == .bool(true)))
        }
        return questions.isEmpty ? nil : BridgeQuestionForm(questions)
    }

    func answer(_ response: BridgeJSON) throws -> BridgeJSON {
        guard ["accept", "decline", "cancel"].contains(response["action"].text) else { throw BridgeFailure("invalid_form_response") }
        if response["action"] == "decline" {
            return method.declinedResult
        }
        let content = response["content"]
        let accepted = response["action"] == "accept"
        switch method {
        case .command, .fileChange, .permissions:
            guard accepted, let decision = content["decision"].text, decision != "deny" else { return method.declinedResult }
            guard let scope = BridgeApprovalOptions.Scope(rawValue: decision), case let .approval(scopes) = form,
                  scopes.contains(scope) else { throw BridgeFailure("unsupported_approval") }
            if method == .permissions {
                return ["permissions": params["permissions"], "scope": .string(scope == .session ? "session" : "turn")]
            }
            return ["decision": .string(scope == .session ? "acceptForSession" : "accept")]
        case .userInput:
            var answers: [String: BridgeJSON] = [:]
            if accepted {
                guard let form = questionForm else { throw BridgeFailure("invalid_form_response") }
                for question in form.questions {
                    answers[question.key] = try ["answers": [.string(form.answer(question, in: content))]]
                }
            }
            return ["answers": .object(answers)]
        case .elicitation: return ["action": response["action"], "content": accepted ? content : .null, "_meta": .null]
        }
    }
}
