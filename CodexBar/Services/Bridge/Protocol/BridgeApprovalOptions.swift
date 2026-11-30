import Foundation

nonisolated struct BridgeApprovalOptions {
    enum Scope: String {
        case once = "allow_once"
        case turn = "allow_for_turn"
        case session = "allow_for_session"
    }

    var locale: String?

    private var usesChinese: Bool {
        let language = Locale.Language(identifier: locale ?? "en")
        return language.languageCode?.identifier == "zh" && language.script?.identifier == "Hans"
    }

    var otherAnswerTitle: String {
        usesChinese ? "其他（填写自己的答案）" : "Other (enter your own answer)"
    }

    func schema(for scopes: [Scope]) -> BridgeJSON {
        var choices = scopes.map { scope -> BridgeJSON in
            let title: String = switch scope {
            case .once: usesChinese ? "允许本次操作" : "Allow once"
            case .turn: usesChinese ? "允许当前轮次" : "Allow for this turn"
            case .session: usesChinese ? "允许当前会话" : "Allow for this session"
            }
            return ["const": .string(scope.rawValue), "title": .string(title)]
        }
        choices.append(["const": "deny", "title": .string(usesChinese ? "拒绝" : "Deny")])
        let decision: BridgeJSON = ["type": "string", "oneOf": .array(choices)]
        return ["type": "object", "properties": ["decision": decision], "required": ["decision"]]
    }

    func sessionDescription(for request: BridgeRPCRequest) -> String {
        switch request.method {
        case .command where request.params["networkApprovalContext"] != .null:
            usesChinese ? "允许在当前会话中再次连接此地址。" : "Allows further connections to this address during this session."
        case .command:
            usesChinese ? "允许在当前会话中执行符合本次审批条件的命令。" : "Allows commands that match this approval to run during this session."
        case .fileChange where request.params["grantRoot"].text != nil:
            usesChinese ? "当前会话的修改权限可能包括此目录下的其他文件。" : "Edit access during this session may include other files in this directory."
        case .fileChange:
            usesChinese ? "允许在当前会话中继续修改这些文件。" : "Allows further edits to these files during this session."
        case .permissions:
            usesChinese ? "这些权限在当前会话的后续轮次中仍然有效。" : "These permissions remain available in later turns of this session."
        case .userInput, .elicitation: ""
        }
    }
}
