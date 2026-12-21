import Foundation

nonisolated struct SyncedActivityData: Equatable {
    var aggregationVersion = AggregationVersion.activityData
    let date: String
    var counts = ActivityDataCounts()

    var metrics: ActivityDataMetrics {
        ActivityDataMetrics(
            startDate: date,
            threadCount: counts.threadCount,
            turnCount: counts.turnCount,
            toolStartedCount: counts.toolStartedCount ?? 0,
            toolCompletedCount: counts.toolCompletedCount ?? 0,
            approvalRequestedCount: counts.approvalRequestedCount ?? 0,
            compactionStartedCount: counts.compactionStartedCount ?? 0,
            compactionCompletedCount: counts.compactionCompletedCount ?? 0,
            subagentStartedCount: counts.subagentStartedCount ?? 0,
            subagentEndedCount: counts.subagentEndedCount ?? 0,
            modelCounts: counts.modelCounts,
            turnAbortedCount: counts.turnAbortedCount ?? 0
        )
    }
}

nonisolated struct ActivityDataCounts: Codable, Equatable {
    var eventCount: Int?
    var turnStartedCount: Int?
    var turnCompletedCount: Int?
    var turnAbortedCount: Int?
    var toolStartedCount: Int?
    var toolCompletedCount: Int?
    var approvalRequestedCount: Int?
    var compactionStartedCount: Int?
    var compactionCompletedCount: Int?
    var subagentStartedCount: Int?
    var subagentEndedCount: Int?
    var threadCount: Int?
    var turnCount: Int?
    var projectCounts: [String: Int] = [:]
    var modelCounts: [String: Int] = [:]

    var hasNonnegativeCounts: Bool {
        let totals = [
            eventCount, turnStartedCount, turnCompletedCount, turnAbortedCount, toolStartedCount,
            toolCompletedCount, approvalRequestedCount, compactionStartedCount, compactionCompletedCount,
            subagentStartedCount, subagentEndedCount, threadCount, turnCount
        ]
        return totals.compactMap(\.self).allSatisfy { $0 >= 0 }
            && projectCounts.values.allSatisfy { $0 >= 0 }
            && modelCounts.values.allSatisfy { $0 >= 0 }
    }

    private enum CodingKeys: String, CodingKey {
        case eventCount
        case turnStartedCount
        case turnCompletedCount
        case turnAbortedCount
        case toolStartedCount
        case toolCompletedCount
        case approvalRequestedCount
        case compactionStartedCount
        case compactionCompletedCount
        case subagentStartedCount
        case subagentEndedCount
        case threadCount
        case turnCount
        case projectCounts
        case modelCounts
    }
}

nonisolated extension ActivityDataCounts {
    init(from decoder: Decoder) throws {
        try self.init(from: decoder, requiresBreakdown: true)
    }

    init(from decoder: Decoder, requiresBreakdown: Bool) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        eventCount = try container.decodeIfPresent(Int.self, forKey: .eventCount)
        turnStartedCount = try container.decodeIfPresent(Int.self, forKey: .turnStartedCount)
        turnCompletedCount = try container.decodeIfPresent(Int.self, forKey: .turnCompletedCount)
        turnAbortedCount = try container.decodeIfPresent(Int.self, forKey: .turnAbortedCount)
        toolStartedCount = try container.decodeIfPresent(Int.self, forKey: .toolStartedCount)
        toolCompletedCount = try container.decodeIfPresent(Int.self, forKey: .toolCompletedCount)
        approvalRequestedCount = try container.decodeIfPresent(Int.self, forKey: .approvalRequestedCount)
        compactionStartedCount = try container.decodeIfPresent(Int.self, forKey: .compactionStartedCount)
        compactionCompletedCount = try container.decodeIfPresent(Int.self, forKey: .compactionCompletedCount)
        subagentStartedCount = try container.decodeIfPresent(Int.self, forKey: .subagentStartedCount)
        subagentEndedCount = try container.decodeIfPresent(Int.self, forKey: .subagentEndedCount)
        threadCount = try container.decodeIfPresent(Int.self, forKey: .threadCount)
        turnCount = try container.decodeIfPresent(Int.self, forKey: .turnCount)
        if requiresBreakdown {
            projectCounts = try container.decode([String: Int].self, forKey: .projectCounts)
            modelCounts = try container.decode([String: Int].self, forKey: .modelCounts)
        } else {
            projectCounts = try container.decodeIfPresent([String: Int].self, forKey: .projectCounts) ?? [:]
            modelCounts = try container.decodeIfPresent([String: Int].self, forKey: .modelCounts) ?? [:]
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(eventCount, forKey: .eventCount)
        try container.encode(turnStartedCount, forKey: .turnStartedCount)
        try container.encode(turnCompletedCount, forKey: .turnCompletedCount)
        try container.encode(turnAbortedCount, forKey: .turnAbortedCount)
        try container.encode(toolStartedCount, forKey: .toolStartedCount)
        try container.encode(toolCompletedCount, forKey: .toolCompletedCount)
        try container.encode(approvalRequestedCount, forKey: .approvalRequestedCount)
        try container.encode(compactionStartedCount, forKey: .compactionStartedCount)
        try container.encode(compactionCompletedCount, forKey: .compactionCompletedCount)
        try container.encode(subagentStartedCount, forKey: .subagentStartedCount)
        try container.encode(subagentEndedCount, forKey: .subagentEndedCount)
        try container.encode(threadCount, forKey: .threadCount)
        try container.encode(turnCount, forKey: .turnCount)
        try container.encode(projectCounts, forKey: .projectCounts)
        try container.encode(modelCounts, forKey: .modelCounts)
    }
}

nonisolated struct ActivityDataSyncRecord: SyncCacheRecord {
    private static let schemaVersion = 1
    let deviceID: String
    let activityData: SyncedActivityData
    var updatedAt: Date?
    let recordName: String

    var id: String {
        recordName
    }

    var date: String {
        activityData.date
    }

    init(deviceID: String, activityData: SyncedActivityData, updatedAt: Date? = nil, recordName: String) throws {
        guard !deviceID.isEmpty, HistoryStorage.isValidDateKey(activityData.date),
              recordName == Self.recordName(deviceID: deviceID, date: activityData.date) else {
            throw ActivityDataSyncError.invalidRecordIdentity
        }
        self.deviceID = deviceID
        self.activityData = activityData
        self.updatedAt = updatedAt
        self.recordName = recordName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            let deviceID = try container.decode(String.self, forKey: .deviceID)
            let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
            let aggregationVersion = try container.decode(Int.self, forKey: .aggregationVersion)
            let date = try container.decode(String.self, forKey: .date)
            try StorageVersion.require(schemaVersion, current: Self.schemaVersion, name: "ActivityDataAggregate")
            try AggregationVersion.require(aggregationVersion, current: AggregationVersion.activityData, name: "activityData")
            // 旧缓存可缺少项目和模型分组, 补空字典时仍保留各项计数的缺失状态
            let counts = try ActivityDataCounts(from: container.superDecoder(forKey: .activityData), requiresBreakdown: false)
            try self.init(
                deviceID: deviceID,
                activityData: SyncedActivityData(aggregationVersion: aggregationVersion, date: date, counts: counts),
                updatedAt: container.decodeIfPresent(Date.self, forKey: .updatedAt),
                recordName: container.decode(String.self, forKey: .recordName)
            )
        } catch let error as ActivityDataSyncError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Invalid activity record identity",
                underlyingError: error
            ))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.schemaVersion, forKey: .schemaVersion)
        try container.encode(activityData.aggregationVersion, forKey: .aggregationVersion)
        try container.encode(deviceID, forKey: .deviceID)
        try container.encode(date, forKey: .date)
        try container.encode(recordName, forKey: .recordName)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(activityData.counts, forKey: .activityData)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, aggregationVersion, deviceID, date, recordName, updatedAt, activityData
    }

    static func recordName(deviceID: String, date: String) -> String {
        "activityData_\(deviceID)_\(date)"
    }
}

nonisolated enum ActivityDataSyncError: LocalizedError {
    case invalidRecordIdentity

    var errorDescription: String? {
        switch self {
        case .invalidRecordIdentity:
            String(localized: "sync.error.activity-data-identity")
        }
    }
}
