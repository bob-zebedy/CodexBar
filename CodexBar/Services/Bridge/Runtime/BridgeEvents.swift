import Foundation

/// epoch 区分轮次缓存的不同版本, sequence 记录事件进度, offset 记录答复已读的 UTF-8 字节数
nonisolated struct BridgeCursor: Codable {
    let epoch: UUID
    let task: String
    let turn: String
    var sequence: Int
    var offset: Int = 0
    var resultVersion: Int?

    var encoded: BridgeJSON {
        .string((try? StorageJSON.stableEncoder.encode(self).base64EncodedString()) ?? "")
    }

    var receipt: BridgeJSON {
        ["taskId": .string(task), "turnId": .string(turn), "cursor": encoded]
    }

    static func decode(_ value: String) throws -> Self {
        guard let data = Data(base64Encoded: value), let cursor = try? JSONDecoder().decode(Self.self, from: data),
              cursor.sequence >= 0, cursor.offset >= 0 else { throw BridgeFailure("invalid_cursor") }
        return cursor
    }
}

nonisolated struct BridgeListCursor: Codable {
    let configurationID: UUID
    let workspace: String?
    let status: String?
    let updated: Date
    let id: String

    private enum CodingKeys: String, CodingKey {
        case configurationID = "owner"
        case workspace, status, updated, id
    }

    func encoded() throws -> BridgeJSON {
        try .string(JSONEncoder().encode(self).base64EncodedString())
    }

    static func decode(_ value: String) throws -> Self {
        guard let data = Data(base64Encoded: value), let cursor = try? JSONDecoder().decode(Self.self, from: data) else {
            throw BridgeFailure("invalid_cursor")
        }
        return cursor
    }
}

nonisolated struct BridgeTurnEvents {
    static let capacity = 192
    let task: String
    let epoch = UUID()
    var updated = Date()
    nonisolated struct Delta {
        let kind: String
        let item: BridgeJSON
        let text: String
        let since: Date
    }

    nonisolated struct CapturedAnswer {
        let isExplicit: Bool
        /// 超限答复只保留来源, 以免把较早的消息当作最终答复
        let text: String?
    }

    var delta: Delta?
    var sequence = 0
    var events: [BridgeJSON] = []
    private(set) var answer: CapturedAnswer?
    // 历史补读用此计数判断扫描期间是否收到实时答复, 重复正文也计数
    private(set) var answerRevision = 0
    private(set) var resultVersion = 0
    var historyUnavailable = false
    var terminalHistoryRead = false
    var needsHistory = true
    var historyScan: BridgeHistoryScan?
    var liveReplies: [String: Set<Int>] = [:]
    var hasDeferredQuestions = false
    var historyRetry: BridgeHistoryRetry?
    var failureMessage: String?

    mutating func captureAnswer(_ item: BridgeJSON, newestFirst: Bool = false) {
        if let candidate = Self.preferredAnswer(from: item, over: answer, newestFirst: newestFirst) {
            replaceAnswer(with: candidate)
            answerRevision += 1
        }
    }

    /// 优先采用标为 final_answer 的正文, 同等条件下选最新一条
    /// 实时通知用后到的覆盖, 倒序读历史时保留先遇到的那条
    static func preferredAnswer(from item: BridgeJSON, over answer: CapturedAnswer?, newestFirst: Bool) -> CapturedAnswer? {
        guard item["type"] == "agentMessage", item["delivery"] != "async" || item["questions"].elements.isEmpty,
              let text = item["text"].text, !text.isEmpty else { return nil }
        let explicit = item["phase"] == "final_answer"
        guard explicit || (item["phase"] == .null && answer?.isExplicit != true),
              !newestFirst || answer?.isExplicit != explicit else { return nil }
        return CapturedAnswer(isExplicit: explicit, text: text.utf8.count <= 2 * 1024 * 1024 ? text : nil)
    }

    mutating func finishHistoryAnswer(_ candidate: CapturedAnswer?, since revision: Int) {
        guard let candidate, candidate.isExplicit || answer?.isExplicit != true,
              answerRevision == revision || (candidate.isExplicit && answer?.isExplicit != true) else { return }
        replaceAnswer(with: candidate)
    }

    private mutating func replaceAnswer(with candidate: CapturedAnswer) {
        // 正文偏移按 UTF-8 字节计算, 相同正文的重复通知可以沿用已有偏移
        if let previous = answer?.text, candidate.text?.utf8.elementsEqual(previous.utf8) != true {
            resultVersion += 1
        }
        answer = candidate
    }

    mutating func append(_ event: BridgeJSON) {
        updated = Date()
        sequence += 1
        events.append(event)
        if events.count > Self.capacity {
            events.removeFirst()
        }
    }

    func page(from cursor: inout BridgeCursor) -> ([BridgeJSON], Bool) {
        let start = sequence - events.count
        let offset = cursor.sequence - start
        guard (0 ... events.count).contains(offset) else { return ([], false) }
        let page = Array(events.dropFirst(offset).prefix(16))
        cursor.sequence += page.count
        return (page, cursor.sequence < sequence)
    }

    func result(from cursor: inout BridgeCursor) -> (BridgeJSON, Bool) {
        guard let finalText = answer?.text else { return (.null, false) }
        let bytes = finalText.utf8
        guard cursor.offset <= bytes.count else { return (.null, false) }
        let start = bytes.index(bytes.startIndex, offsetBy: cursor.offset)
        var end = bytes.index(start, offsetBy: min(16384, bytes.distance(from: start, to: bytes.endIndex)))
        // 分页边界落在 UTF-8 编码中间时, 把整个字符留给下一页
        while end < bytes.endIndex, bytes[end] & 0xC0 == 0x80 {
            bytes.formIndex(before: &end)
        }
        guard let section = String(bytes: bytes[start ..< end], encoding: .utf8) else { return (.null, false) }
        cursor.offset += bytes.distance(from: start, to: end)
        cursor.resultVersion = resultVersion
        return (.string(section), end < bytes.endIndex)
    }
}
