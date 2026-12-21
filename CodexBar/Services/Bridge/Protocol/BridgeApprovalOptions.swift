import Foundation

nonisolated struct BridgeApprovalOptions {
    enum Scope: String {
        case once = "allow_once"
        case turn = "allow_turn"
        case session = "allow_session"
        case always = "allow_always"

        /// 单次和本轮授权都省略 persist, 只有会话授权和永久授权需要上游记住选择
        var persistence: BridgeJSON? {
            switch self {
            case .session: "session"
            case .always: "always"
            case .once, .turn: nil
            }
        }
    }

    var locale: String?

    private var usesChinese: Bool {
        let language = Locale.Language(identifier: locale ?? "en")
        return language.languageCode?.identifier == "zh" && language.script?.identifier == "Hans"
    }

    var otherAnswerTitle: String {
        usesChinese ? "其他" : "Other"
    }

    /// 只翻译客户端显示的标题, 回传的选项值与界面语言无关
    func schema(for scopes: [Scope]) -> BridgeJSON {
        var choices = scopes.map { scope -> BridgeJSON in
            let title: String = switch scope {
            case .once: usesChinese ? "仅允许一次" : "Allow once"
            case .turn: usesChinese ? "本轮内允许" : "Allow for this turn"
            case .session: usesChinese ? "本次会话内允许" : "Allow for this session"
            case .always: usesChinese ? "始终允许此请求" : "Always allow this request"
            }
            return ["const": .string(scope.rawValue), "title": .string(title)]
        }
        choices.append(["const": "deny", "title": .string(usesChinese ? "拒绝" : "Deny")])
        return decisionSchema(choices)
    }

    private func decisionSchema(_ choices: [BridgeJSON]) -> BridgeJSON {
        let decision: BridgeJSON = ["type": "string", "oneOf": .array(choices)]
        return ["type": "object", "properties": ["decision": decision], "required": ["decision"]]
    }

    func confirmation(_ message: String, completed: Bool = false, canDisable: Bool = false) -> BridgeJSON {
        let confirm = if completed {
            usesChinese ? "已完成" : "Done"
        } else {
            usesChinese ? "确认" : "Confirm"
        }
        var choices: [BridgeJSON] = [
            ["const": "confirm", "title": .string(confirm)],
            ["const": "deny", "title": .string(usesChinese ? "拒绝" : "Decline")]
        ]
        if canDisable {
            choices.append(["const": "never_suggest", "title": .string(usesChinese ? "不再推荐此项" : "Never suggest this again")])
        }
        return ["message": .string(message), "requestedSchema": decisionSchema(choices)]
    }

    func interactiveTask(workspace: String, message: String) -> BridgeJSON {
        let prompt = usesChinese
            ? "在 \(workspace) 启动交互式提问？\nCodex 仍可通过表单进行提问，审批请求仍会自动拒绝。"
            : "Start an interactive task in \(workspace)?\nCodex can ask questions through forms. Approval requests are automatically denied."
        return confirmation(prompt + "\n\n" + message)
    }

    func confirmSignIn(host: String) -> BridgeJSON {
        confirmation(usesChinese ? "在 \(host) 完成登录后返回确认。" : "Sign in at \(host), then return here to confirm.", completed: true)
    }

    func confirmSuggestion(_ suggestion: BridgeMCPElicitation.Suggestion) -> BridgeJSON {
        let target = "\(suggestion.name) (\(suggestion.id))"
        let instruction: String
        if usesChinese {
            let action = suggestion.action == "install" ? "安装" : "启用"
            instruction = "在 Codex 的插件或应用设置中 \(action) \(target) 完成后返回确认。"
        } else {
            instruction = "\(suggestion.action.capitalized) \(target) in Codex’s plugin or app settings, then return here to confirm."
        }
        return confirmation(instruction + "\n\n" + suggestion.reason, completed: true, canDisable: suggestion.canDisable)
    }
}
