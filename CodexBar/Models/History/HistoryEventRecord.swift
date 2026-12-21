import Foundation

/// 重建聚合时从这里读取原始活动事件和 Token 用量观测
nonisolated struct HistoryEventRecord: Codable, Equatable {
    enum Kind: String, Codable { case activityData, tokenUsage }

    static let schemaVersion = 1
    let schemaVersion: Int
    /// 回填时 recordedAt 可能比事件晚几天, 按日聚合优先使用活动时间或用量归属日期
    let recordedAt: Date
    let context: ActivityDataContext?
    private let storedActivityData: ActivityDataRecord?
    let tokenUsage: TokenUsageObservation?

    var kind: Kind {
        storedActivityData == nil ? .tokenUsage : .activityData
    }

    /// 活动和用量共用一张事件表, 用来源前缀区分两类记录中相同的 ID
    var deduplicationID: String? {
        if let id = storedActivityData?.id {
            return "activityData:" + id
        }
        if let tokenUsage {
            return "tokenUsage:" + tokenUsage.id
        }
        return nil
    }

    var activityData: ActivityDataRecord? {
        guard var activityData = storedActivityData else { return nil }
        activityData.context = context
        return activityData
    }

    init(activityData: ActivityDataRecord, recordedAt: Date = Date()) {
        schemaVersion = Self.schemaVersion
        self.recordedAt = recordedAt
        context = activityData.context
        var payload = activityData
        payload.context = nil
        storedActivityData = payload
        tokenUsage = nil
    }

    init(tokenUsage: TokenUsageObservation, recordedAt: Date) {
        schemaVersion = Self.schemaVersion
        self.recordedAt = recordedAt
        context = nil
        storedActivityData = nil
        self.tokenUsage = tokenUsage
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == Self.schemaVersion else {
            throw DecodingError.dataCorruptedError(forKey: .schemaVersion, in: container, debugDescription: "Unsupported event schema version")
        }
        recordedAt = try container.decode(Date.self, forKey: .recordedAt)
        context = try container.decodeIfPresent(ActivityDataContext.self, forKey: .context)
        tokenUsage = try container.decodeIfPresent(TokenUsageObservation.self, forKey: .tokenUsage)
        storedActivityData = try container.decodeIfPresent(ActivityDataRecord.self, forKey: .storedActivityData)
        guard (storedActivityData != nil) != (tokenUsage != nil) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Expected exactly one event payload"))
        }
    }

    func jsonLineData() throws -> Data {
        try Self.encoder.encode(self) + Data([StorageJSON.newlineByte])
    }

    static func decode(from data: Data) throws -> Self {
        try decoder.decode(Self.self, from: data)
    }

    private static let encoder = StorageJSON.stableEncoder
    private static let decoder = StorageJSON.decoder

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case recordedAt
        case context
        case storedActivityData = "activityData"
        case tokenUsage
    }
}
