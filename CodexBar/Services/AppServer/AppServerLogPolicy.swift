import Foundation

/// 连接在创建时选择日志策略, 连接名只用于展示
nonisolated enum AppServerLogPolicy: Sendable {
    case monitoring
    case bridge

    var bodyRetention: AppServerLogStore.BodyRetention {
        self == .bridge ? .storeCapacity : .standard
    }

    var includesPeerCloseReason: Bool {
        self == .monitoring
    }

    func payload(_ data: Data, method: String, elicitation: @autoclosure () -> String = "{}") -> String {
        if method == BridgeRPCRequest.Method.elicitation.rawValue {
            return elicitation()
        }
        return self == .bridge ? BridgeLogPayload.text(data, method: method) : Self.rawPayload(data)
    }

    func received(
        _ data: Data, object: [String: Any]?, privacy: BridgeLogPrivacy
    ) -> (method: String, payload: String)? {
        if self == .monitoring, privacy.trackThreadsAndCheckRedaction(object) {
            return nil
        }
        guard shouldRecordIncoming(object) else { return nil }
        let method = object?["method"] as? String ?? "app-server/message"
        return (method, payload(data, method: method, elicitation: BridgeLogPayload.elicitationRequest(object)))
    }

    func responsePayload(_ data: Data, object: [String: Any], method: String, threadID: String?, privacy: BridgeLogPrivacy) -> String {
        if self == .monitoring, privacy.trackThreadsAndCheckRedaction(object, threadID: threadID, method: method) {
            return "{}"
        }
        return payload(data, method: method)
    }

    static func rawPayload(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? "base64:" + data.base64EncodedString()
    }

    private func shouldRecordIncoming(_ object: [String: Any]?) -> Bool {
        guard let object, let method = object["method"] as? String else { return true }
        let kind = AppServerActivityProtocol.kind(for: method)
        if self == .bridge {
            return object["id"] != nil || kind != .replyProgress
        }
        if method == "error" || method == "warning" || method == "thread/tokenUsage/updated" || AccountChange(method: method) != nil {
            return true
        }
        switch kind.category {
        case .progress, .ignored: return false
        case .state, .presentation: break
        }
        switch method {
        case "item/started", "item/completed":
            guard let params = object["params"] as? [String: Any],
                  let item = params["item"] as? [String: Any], let type = item["type"] as? String else { return true }
            return AppServerActivityProtocol.observes(itemType: type)
        case "mcpServer/elicitation/request":
            return (object["params"] as? [String: Any])?["mode"] as? String != "openai/userVerification"
        default:
            return true
        }
    }
}
