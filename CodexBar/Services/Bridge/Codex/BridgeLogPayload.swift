import Foundation

/// 缩短日志中的对话正文, 隐去 MCP 表单里的凭据和授权链接
nonisolated enum BridgeLogPayload {
    static let characterLimit = AppServerLogEntry.summaryPreviewLength

    static func text(_ data: Data, method: String) -> String {
        func original() -> String {
            String(data: data, encoding: .utf8) ?? ""
        }
        guard data.count > characterLimit else { return original() }
        var edits = Edits()
        switch method {
        case "turn/start", "turn/steer":
            let root = Value(data).fields
            edits.input(root["params"]?.fields["input"])
            edits.turn(root["result"]?.fields["turn"])
        case "thread/start", "thread/resume", "thread/started":
            let root = Value(data).fields
            edits.thread((root["result"] ?? root["params"])?.fields["thread"])
        case "turn/started", "turn/completed":
            edits.turn(Value(data).fields["params"]?.fields["turn"])
        case "thread/turns/list":
            for turn in Value(data).fields["result"]?.fields["data"]?.elements ?? [] {
                edits.turn(turn)
            }
        case "thread/items/list":
            for entry in Value(data).fields["result"]?.fields["data"]?.elements ?? [] {
                edits.item(entry.fields["item"] ?? entry)
            }
        case "item/started", "item/completed", "rawResponseItem/completed":
            edits.item(Value(data).fields["params"]?.fields["item"])
        case "item/tool/requestUserInput":
            let root = Value(data).fields
            for question in root["params"]?.fields["questions"]?.elements ?? [] {
                edits.shorten(question.fields["question"])
            }
            for answer in root["result"]?.fields["answers"]?.fields.values ?? [:].values {
                for text in answer.fields["answers"]?.elements ?? [] {
                    edits.shorten(text)
                }
            }
        default: return original()
        }
        return edits.apply(to: data)
    }

    /// 提示, 扩展字段和默认答案都可能含有授权链接或认证信息, 日志只保留识别请求所需的字段
    static func elicitationRequest(_ message: [String: Any]?) -> String {
        guard let message, let params = message["params"] as? [String: Any] else { return "{}" }
        var routing: [String: BridgeJSON] = [:]
        for key in ["threadId", "turnId", "serverName", "mode"] {
            routing[key] = (params[key] as? String).map(BridgeJSON.string)
        }
        if let meta = params["_meta"] as? [String: Any], let kind = meta["codex_approval_kind"] as? String,
           ["browser_auth", "tool_suggestion", "mcp_tool_call"].contains(kind) {
            routing["_meta"] = ["codex_approval_kind": .string(kind)]
        }
        var fields: [String: BridgeJSON] = ["params": .object(routing)]
        fields["id"] = AppServerRPC.integer(message["id"]).map(BridgeJSON.integer) ?? (message["id"] as? String).map(BridgeJSON.string)
        fields["method"] = (message["method"] as? String).map(BridgeJSON.string)
        fields["jsonrpc"] = (message["jsonrpc"] as? String).map(BridgeJSON.string)
        return (try? BridgeJSON.object(fields).jsonText()) ?? "{}"
    }

    static func elicitationResponse(_ response: BridgeJSON) -> String {
        var fields: [String: BridgeJSON] = [:]
        fields["id"] = response["id"].rpcID
        fields["jsonrpc"] = response["jsonrpc"].text.map(BridgeJSON.string)
        if let action = response["result"]["action"].text, ["accept", "decline", "cancel"].contains(action) {
            var decision: [String: BridgeJSON] = ["action": .string(action)]
            if let persist = response["result"]["_meta"]["persist"].text, ["session", "always"].contains(persist) {
                decision["_meta"] = ["persist": .string(persist)]
            }
            fields["result"] = .object(decision)
        } else if let code = response["error"]["code"].int {
            fields["error"] = ["code": .integer(code)]
        } else {
            return "{}"
        }
        return (try? BridgeJSON.object(fields).jsonText()) ?? "{}"
    }

    // MARK: - 正文裁剪与替换

    private struct Edits {
        var replacements: [(Range<Int>, Data)] = []

        func apply(to data: Data) -> String {
            guard !replacements.isEmpty else { return String(data: data, encoding: .utf8) ?? "" }
            var result = Data()
            var start = data.startIndex
            // 所有范围都指向原始字节, 按起点依次拼接可避免前一次替换改变后面的偏移
            for (range, replacement) in replacements.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
                result.append(data[start ..< range.lowerBound])
                result.append(replacement)
                start = range.upperBound
            }
            result.append(data[start...])
            return String(data: result, encoding: .utf8) ?? ""
        }

        mutating func shorten(_ value: Value?) {
            guard let value, value.bytes.count > characterLimit + 2, let text = value.string else { return }
            let prefix = text.prefix(characterLimit)
            guard prefix.endIndex != text.endIndex else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            if let replacement = try? encoder.encode(String(prefix) + "…") {
                replacements.append((value.bytes.indices, replacement))
            }
        }

        mutating func input(_ content: Value?) {
            for part in content?.elements ?? [] {
                let fields = part.fields
                if fields["type"]?.string == "text" {
                    shorten(fields["text"])
                }
            }
        }

        mutating func thread(_ thread: Value?) {
            guard let fields = thread?.fields else { return }
            shorten(fields["preview"])
            for entry in fields["turns"]?.elements ?? [] {
                turn(entry)
            }
        }

        mutating func turn(_ turn: Value?) {
            for entry in turn?.fields["items"]?.elements ?? [] {
                item(entry)
            }
        }

        mutating func item(_ item: Value?) {
            guard let fields = item?.fields else { return }
            switch fields["type"]?.string {
            case "userMessage": input(fields["content"])
            case "agentMessage":
                shorten(fields["text"])
                for question in fields["questions"]?.elements ?? [] {
                    shorten(question.fields["title"])
                }
            case "agent_message", "message":
                guard fields["type"]?.string == "agent_message" || ["assistant", "user"].contains(fields["role"]?.string ?? "") else { return }
                for part in fields["content"]?.elements ?? [] {
                    let content = part.fields
                    if ["input_text", "output_text"].contains(content["type"]?.string ?? "") {
                        shorten(content["text"])
                    }
                }
            default: break
            }
        }
    }

    /// 在协议层已解析的 JSON 中定位字段, 只对选中的字符串重新编解码
    private struct Value {
        let bytes: Data

        init(_ data: Data) {
            bytes = data.drop(while: Self.whitespace)
        }

        var string: String? {
            guard bytes.first == 34, bytes.last == 34 else { return nil }
            let content = bytes.dropFirst().dropLast()
            if content.contains(92) {
                return try? JSONDecoder().decode(String.self, from: bytes)
            }
            return String(data: content, encoding: .utf8)
        }

        var fields: [String: Value] {
            guard bytes.first == 123 else { return [:] }
            var fields: [String: Value] = [:]
            var rest = bytes.dropFirst()
            while let key = Self.take(from: &rest)?.string, let value = Self.take(from: &rest) {
                fields[key] = value
            }
            return fields
        }

        var elements: [Value] {
            guard bytes.first == 91 else { return [] }
            var elements: [Value] = []
            var rest = bytes.dropFirst()
            while let value = Self.take(from: &rest) {
                elements.append(value)
            }
            return elements
        }

        static func whitespace(_ byte: UInt8) -> Bool {
            byte == 32 || byte == 9 || byte == 10 || byte == 13
        }

        private static func take(from rest: inout Data) -> Value? {
            rest = rest.drop { whitespace($0) || $0 == 58 || $0 == 44 }
            guard let first = rest.first, first != 125, first != 93 else { return nil }
            var end = rest.startIndex
            var depth = 0
            repeat {
                let byte = rest[end]
                end += 1
                switch byte {
                case 34:
                    while end < rest.endIndex {
                        let character = rest[end]
                        end += 1
                        if character == 34 {
                            break
                        }
                        if character == 92, end < rest.endIndex {
                            end += 1
                        }
                    }
                case 123, 91: depth += 1
                case 125, 93: depth -= 1
                default:
                    if depth == 0 {
                        while end < rest.endIndex, !whitespace(rest[end]), ![44, 93, 125].contains(rest[end]) {
                            end += 1
                        }
                    }
                }
            } while depth > 0 && end < rest.endIndex
            let value = Value(rest[..<end])
            rest = rest[end...]
            return value
        }
    }
}
