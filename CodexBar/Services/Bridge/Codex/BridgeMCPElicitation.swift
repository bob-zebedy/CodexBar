import Foundation

nonisolated enum BridgeMCPElicitation {
    struct Link {
        let url: String
        let host: String
        let id: String
        let message: String
        let server: String

        var presentation: BridgeJSON {
            ["mode": "url", "url": .string(url), "elicitationId": .string(id), "message": .string("\(server) → \(host)\n\(message)")]
        }
    }

    struct Suggestion {
        let action: String
        let name: String
        let id: String
        let reason: String
        let link: Link?
        let canDisable: Bool
    }

    struct Input {
        let mode: BridgeElicitationMode
        let message: String
        let schema: BridgeJSON
        let meta: BridgeJSON
        var approval: (server: String, scopes: [BridgeApprovalOptions.Scope])?
    }

    case input(Input)
    case acknowledgement(String)
    case confirmation(details: String, scopes: [BridgeApprovalOptions.Scope], tool: String?)
    case url(Link, confirmsSignIn: Bool)
    case suggestion(Suggestion)
    case browser(origin: String)

    init?(_ params: BridgeJSON) {
        guard let mode = params["mode"].text.flatMap(BridgeElicitationMode.init(rawValue:)) else { return nil }
        let schema = params["requestedSchema"]
        let meta = params["_meta"]
        let message = params["message"].text ?? ""
        let server = Self.nonempty(params["serverName"])
        if mode == .url {
            guard let server, let interaction = Self.urlRequest(params, server: server) else { return nil }
            self = interaction
            return
        }
        guard mode == .form ? schema["type"] == "object" : params.fields?["requestedSchema"] != nil else { return nil }
        // 带有 Codex 审批标记的表单只能按对应的审批类型解析, 未知类型不能当成普通输入
        if meta.fields?["codex_approval_kind"] != nil {
            guard mode == .form, Self.isFieldless(schema), let server else { return nil }
            switch meta["codex_approval_kind"] {
            case "mcp_tool_call":
                guard let approval = Self.toolApproval(meta, server: server, message: message) else { return nil }
                self = approval
            case "browser_auth":
                guard let origin = Self.httpsURL(meta["origin"]), let address = origin.string, ["", "/"].contains(origin.path),
                      origin.query == nil, origin.fragment == nil, Self.nonempty(meta["browser_auth_challenge_id"]) != nil else { return nil }
                self = .browser(origin: address)
            case "tool_suggestion":
                guard server == "codex_apps", params["environmentId"] == .null, let suggestion = Self.toolSuggestion(params) else { return nil }
                self = .suggestion(suggestion)
            default: return nil
            }
            return
        }
        if let persist = meta.fields?["persist"] {
            guard mode == .form, let server, !message.isEmpty,
                  let metadata = Self.inputMetadata(meta, ignoring: ["persist"]), let offered = Self.persistModes(persist) else { return nil }
            let scopes = Self.scopes(for: offered)
            if Self.isFieldless(schema) {
                self = .confirmation(details: "\(server)\n\(message)", scopes: scopes, tool: nil)
            } else {
                self = .input(Input(mode: mode, message: message, schema: schema, meta: metadata, approval: (server, scopes)))
            }
            return
        }
        guard let metadata = Self.inputMetadata(meta) else { return nil }
        if mode == .form, meta["codex_requires_user_input"] == .bool(true), Self.isFieldless(schema) {
            self = .acknowledgement(message)
        } else {
            self = .input(Input(mode: mode, message: message, schema: schema, meta: metadata))
        }
    }

    private static func isFieldless(_ schema: BridgeJSON) -> Bool {
        schema["type"] == "object" && schema["properties"] == [:] && (schema["required"] == .null || schema["required"] == [])
    }

    private static func nonempty(_ value: BridgeJSON) -> String? {
        guard let text = value.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func httpsURL(_ value: BridgeJSON) -> URLComponents? {
        guard let text = value.text, !text.contains("\\"),
              let url = URLComponents(string: text, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.url != nil else { return nil }
        return url
    }

    // MARK: - 链接与工具请求

    private static func urlRequest(_ params: BridgeJSON, server: String) -> Self? {
        let meta = params["_meta"]
        let connector = server == "codex_apps" && params["environmentId"] == .null && meta.fields?["_codex_apps"] != nil
        guard inputMetadata(meta, ignoring: connector ? ["_codex_apps"] : []) != nil,
              let url = httpsURL(params["url"]), let host = url.host?.lowercased(), let address = params["url"].text,
              let id = params["elicitationId"].text, id.contains(where: { !$0.isWhitespace }), let message = params["message"].text else { return nil }
        if connector {
            guard meta["_codex_apps"]["connector_auth_failure"]["is_auth_failure"] == .bool(true),
                  ["chatgpt.com", "chatgpt-staging.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        }
        return .url(.init(url: address, host: host, id: id, message: message, server: server), confirmsSignIn: connector)
    }

    private static func toolApproval(_ meta: BridgeJSON, server: String, message: String) -> Self? {
        guard let tool = nonempty(meta["tool_name"]), let arguments = toolArguments(meta) else { return nil }
        let name = "\(server).\(tool)"
        let details = ([name, message] + arguments).filter { !$0.isEmpty }.joined(separator: "\n")
        guard details.utf8.count <= 16384 else { return nil }
        let persist = meta["persist"]
        let offersSession = persist == "session" || persist.elements.contains("session")
        return .confirmation(details: details, scopes: offersSession ? [.once, .session] : [.once], tool: name)
    }

    private static func toolArguments(_ meta: BridgeJSON) -> [String]? {
        let display = meta["tool_params_display"]
        let lines = display.elements.compactMap { parameter -> String? in
            guard let name = parameter["display_name"].text ?? parameter["name"].text, !name.isEmpty,
                  let value = parameter.fields?["value"], let text = try? value.jsonText() else { return nil }
            return "\(name): \(text)"
        }
        if !lines.isEmpty, lines.count == display.elements.count {
            return lines
        }
        let arguments = meta["tool_params"]
        if arguments == .null || arguments == [:] {
            return display == .null || display == [] ? [] : nil
        }
        guard let text = try? arguments.jsonText() else { return nil }
        return [text]
    }

    private static func toolSuggestion(_ params: BridgeJSON) -> Suggestion? {
        let meta = params["_meta"]
        guard ["connector", "plugin"].contains(meta["tool_type"].text), let action = meta["suggest_type"].text, ["install", "enable"].contains(action),
              let name = nonempty(meta["tool_name"]), let id = nonempty(meta["tool_id"]), let reason = nonempty(meta["suggest_reason"]) else { return nil }
        let link: Link?
        if meta["install_url"] == .null {
            link = nil
        } else {
            guard let url = httpsURL(meta["install_url"]), let host = url.host, let address = meta["install_url"].text else { return nil }
            // 安装建议通过表单发来, Bridge 为客户端打开链接的这一步另建请求 ID
            link = Link(url: address, host: host, id: UUID().uuidString, message: "\(action.capitalized) \(name) (\(id))\n\(reason)", server: "codex_apps")
        }
        return Suggestion(action: action, name: name, id: id, reason: reason, link: link, canDisable: persistModes(meta["persist"])?.contains("always") == true)
    }

    // MARK: - 授权范围与表单元数据

    private static func scopes(for offered: [String]) -> [BridgeApprovalOptions.Scope] {
        var scopes: [BridgeApprovalOptions.Scope] = [.once]
        if offered.contains("session") {
            scopes.append(.session)
        }
        if offered.contains("always") {
            scopes.append(.always)
        }
        return scopes
    }

    private static func persistModes(_ value: BridgeJSON) -> [String]? {
        if let text = value.text {
            return [text]
        }
        guard case let .array(values) = value, values.allSatisfy({ $0.text != nil }) else { return nil }
        return values.compactMap(\.text)
    }

    /// 服务方可能使用不带命名空间的字段名, 要单独排除 MCP 和 Codex 审批的保留字段
    private static func inputMetadata(_ meta: BridgeJSON, ignoring keys: Set<String> = []) -> BridgeJSON? {
        if meta == .null {
            return .null
        }
        guard let fields = meta.fields else { return nil }
        var result: [String: BridgeJSON] = [:]
        for (key, value) in fields where !keys.contains(key) {
            if key == "progressToken" {
                guard value.rpcID != nil else { return nil }
                continue
            } else if key == "codex_requires_user_input" {
                guard case .bool = value else { return nil }
            } else {
                guard isProviderKey(key) else { return nil }
            }
            result[key] = value
        }
        return result.isEmpty ? .null : .object(result)
    }

    private static func isProviderKey(_ key: String) -> Bool {
        let parts = key.components(separatedBy: "/")
        guard parts.count <= 2, let name = parts.last,
              name.isEmpty || name.wholeMatch(of: #/[A-Za-z0-9](?:[A-Za-z0-9_.-]*[A-Za-z0-9])?/#) != nil else { return false }
        if parts.count == 1 {
            let reserved = [
                "persist",
                "progressToken",
                "origin",
                "fields",
                "browser_auth_challenge_id",
                "tool_name",
                "tool_type",
                "tool_id",
                "tool_params",
                "tool_params_display",
                "suggest_type",
                "suggest_reason",
                "install_url"
            ]
            return !key.hasPrefix("codex_") && !reserved.contains(key)
        }
        let labels = parts[0].lowercased().components(separatedBy: ".")
        return labels.allSatisfy { $0.wholeMatch(of: #/[a-z](?:[a-z0-9-]*[a-z0-9])?/#) != nil }
            && !labels[0].hasPrefix("codex") && !["openai", "mcp"].contains(labels[0])
            && !["modelcontextprotocol", "mcp", "openai"].contains(labels.dropFirst().first ?? "")
    }

    var summary: String {
        switch self {
        case let .input(input): Self.inputSummary(input.message)
        case let .acknowledgement(message): Self.inputSummary(message)
        case let .confirmation(details, _, tool): tool ?? details
        case let .url(link, _): "\(link.server) → \(link.host)"
        case let .suggestion(suggestion): "\(suggestion.action.capitalized) \(suggestion.name) (\(suggestion.id))"
        case let .browser(origin): "Browser sign-in at \(origin)"
        }
    }

    private static func inputSummary(_ message: String) -> String {
        message.utf8.count > 2048 || message.localizedCaseInsensitiveContains(";base64,") ? "MCP input form" : message
    }

    var isApproval: Bool {
        switch self {
        case let .input(input): input.approval != nil
        case .acknowledgement: false
        case .confirmation, .url, .suggestion, .browser: true
        }
    }

    var requiredModes: Set<BridgeElicitationMode>? {
        switch self {
        case let .input(input): [input.mode]
        case let .url(_, confirmsSignIn): confirmsSignIn ? [.form, .url] : [.url]
        case .acknowledgement, .confirmation, .suggestion: [.form]
        case .browser: nil
        }
    }

    // MARK: - 客户端展示与答复

    func presentation(
        modes: Set<BridgeElicitationMode>,
        options: BridgeApprovalOptions,
        stage: BridgePendingRequest.Stage
    ) -> BridgePendingRequest.Presentation? {
        switch self {
        case let .input(input):
            let scope: BridgeApprovalOptions.Scope?
            // 需要授权的表单先确认授权范围, 再向客户端索取输入
            if let approval = input.approval, stage == .initial {
                let prompt = "\(approval.server)\n\(input.message)"
                return .init(form: ["message": .string(prompt), "requestedSchema": options.schema(for: approval.scopes)], mcpStep: .chooseScope(approval.scopes))
            } else if case let .input(choice) = stage {
                scope = choice
            } else {
                scope = nil
            }
            var fields: [String: BridgeJSON] = ["message": .string(input.message), "requestedSchema": input.schema]
            if input.mode != .form {
                fields["mode"] = .string(input.mode.rawValue)
            }
            if input.meta != .null {
                fields["_meta"] = input.meta
            }
            return .init(form: .object(fields), mcpStep: .input(scope))
        case let .acknowledgement(message): return .init(form: options.confirmation(message), mcpStep: .confirmation(content: [:]))
        case let .confirmation(details, scopes, tool):
            return .init(form: ["message": .string(details), "requestedSchema": options.schema(for: scopes)], mcpStep: .approval(scopes, isTool: tool != nil))
        case let .url(link, confirmsSignIn):
            if stage == .completion {
                return .init(form: options.confirmSignIn(host: link.host), mcpStep: .confirmation())
            }
            return .init(form: link.presentation, mcpStep: .url(requiresConfirmation: confirmsSignIn))
        case let .suggestion(suggestion):
            if stage == .initial, modes.contains(.url), let link = suggestion.link {
                return .init(form: link.presentation, mcpStep: .url(requiresConfirmation: true))
            }
            return .init(form: options.confirmSuggestion(suggestion), mcpStep: .confirmation(canDisable: suggestion.canDisable))
        case .browser: return nil
        }
    }

    enum Step {
        case chooseScope([BridgeApprovalOptions.Scope])
        case input(BridgeApprovalOptions.Scope?)
        case approval([BridgeApprovalOptions.Scope], isTool: Bool)
        case url(requiresConfirmation: Bool)
        case confirmation(content: BridgeJSON = .null, canDisable: Bool = false)

        func reply(to response: BridgeJSON) throws -> BridgeRPCRequest.Reply {
            let action = response["action"]
            let content = response["content"]
            func result(_ action: BridgeJSON, content: BridgeJSON = .null, meta: BridgeJSON = .null) -> BridgeRPCRequest.Reply {
                .submit(["action": action, "content": content, "_meta": meta])
            }
            if action == "cancel", case .approval(_, isTool: true) = self {
                return result(action, meta: ["codex_approval_cancellation_reason": "user"])
            }
            guard action == "accept" else { return result(action) }
            switch self {
            case let .input(scope):
                var meta = response["_meta"].fields?.filter { BridgeMCPElicitation.isProviderKey($0.key) } ?? [:]
                if let scope {
                    meta["persist"] = scope.persistence
                }
                return result(action, content: content, meta: meta.isEmpty ? .null : .object(meta))
            case let .chooseScope(scopes), let .approval(scopes, _):
                let decision = content["decision"].text
                if decision == "deny" {
                    return result("decline")
                }
                if decision == nil, case .approval(_, isTool: true) = self {
                    return result("decline")
                }
                guard let choice = decision.flatMap(BridgeApprovalOptions.Scope.init(rawValue:)), scopes.contains(choice) else { throw BridgeFailure("unsupported_approval") }
                if case .chooseScope = self {
                    return .advance(.input(choice))
                }
                return result(action, meta: choice.persistence.map { ["persist": $0] } ?? .null)
            case let .url(requiresConfirmation):
                return requiresConfirmation ? .advance(.completion) : result(action)
            case let .confirmation(acceptedContent, canDisable):
                switch content["decision"] {
                case "confirm": return result(action, content: acceptedContent)
                case "deny": return result("decline")
                case "never_suggest":
                    guard canDisable else { throw BridgeFailure("unsupported_approval") }
                    return result("decline", meta: ["persist": "always"])
                default: throw BridgeFailure("invalid_form_response")
                }
            }
        }
    }
}
