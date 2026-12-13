import Foundation

nonisolated enum BridgeElicitationMode: String, CaseIterable {
    case form, url
    case legacyOpenAIForm = "openai/form"
    case openAIForm = "openaiForm"

    static func negotiated(_ capabilities: BridgeJSON) -> Set<Self> {
        var modes: Set<Self> = []
        let standard = capabilities["elicitation"]
        // 空的 elicitation 对象表示支持基本表单, URL 模式需要客户端明确声明
        if standard == [:] || standard["form"].fields != nil {
            modes.insert(.form)
        }
        if standard["url"].fields != nil {
            modes.insert(.url)
        }
        let extensions = capabilities["extensions"]
        if extensions["openai/form"].fields != nil {
            modes.insert(.legacyOpenAIForm)
        }
        if extensions["openai/elicitation"]["form"].fields != nil {
            modes.insert(.openAIForm)
        }
        return modes
    }

    static func restored(_ session: BridgeJSON) -> Set<Self> {
        var modes = Set(session["additionalModes"].elements.compactMap { $0.text.flatMap(Self.init(rawValue:)) })
        if session["forms"] == .bool(true) {
            modes.insert(.form)
        }
        return modes
    }

    static func session(_ modes: Set<Self>, version: String) -> BridgeJSON {
        var fields: [String: BridgeJSON] = ["version": .string(version), "forms": .bool(modes.contains(.form))]
        let extra = allCases.filter { $0 != .form && modes.contains($0) }
        if !extra.isEmpty {
            fields["additionalModes"] = .array(extra.map { .string($0.rawValue) })
        }
        return .object(fields)
    }

    static func clientRequest(_ form: BridgeJSON, id: BridgeJSON) -> BridgeJSON {
        var params = form.fields ?? [:]
        let method: String
        switch params["mode"]?.text.flatMap(Self.init(rawValue:)) {
        case .legacyOpenAIForm:
            method = "openai/form"
            params.removeValue(forKey: "mode")
        case .openAIForm:
            method = "openai/elicitation/create"
            params["mode"] = "form"
        default: method = "elicitation/create"
        }
        return ["jsonrpc": "2.0", "id": id, "method": .string(method), "params": .object(params)]
    }
}
