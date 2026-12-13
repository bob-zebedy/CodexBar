import CloudKit
import Foundation

nonisolated enum ActivityDataSyncRecordCodec {
    static let schemaVersion = 1
    static let metadataSchemaVersion = 1

    enum RecordTypes {
        static let metadata = "Metadata"
        static let activityData = "ActivityData"
    }

    enum FieldKeys {
        static let salt = "salt"
        static let schemaVersion = "schemaVersion"
        static let aggregationVersion = "aggregationVersion"
        static let deviceID = "deviceID"
        static let date = "date"
        static let activityData = "activityData"
        static let updatedAt = "updatedAt"
    }

    static func apply(
        _ aggregate: SyncedActivityData,
        deviceID: String,
        to record: CKRecord
    ) throws {
        record[FieldKeys.schemaVersion] = schemaVersion as CKRecordValue
        record[FieldKeys.aggregationVersion] = aggregate.aggregationVersion as CKRecordValue
        record[FieldKeys.deviceID] = deviceID as CKRecordValue
        record[FieldKeys.date] = aggregate.date as CKRecordValue
        // 云端只保存按日汇总的计数, 去重用的会话和轮次 ID 留在本地
        record[FieldKeys.activityData] = try StorageJSON.stableEncoder.encode(aggregate.counts) as CKRecordValue
        record[FieldKeys.updatedAt] = Date() as CKRecordValue
    }

    static func remoteDailyRecord(from record: CKRecord) throws -> ActivityDataSyncRecord? {
        guard record.recordType == RecordTypes.activityData else { return nil }
        try StorageVersion.require(optionalIntValue(record[FieldKeys.schemaVersion]) ?? -1, current: schemaVersion, name: "CloudActivityData")
        let aggregationVersion = optionalIntValue(record[FieldKeys.aggregationVersion]) ?? -1
        try AggregationVersion.require(aggregationVersion, current: AggregationVersion.activityData, name: "activityData")
        guard
            let deviceID = record[FieldKeys.deviceID] as? String,
            let date = record[FieldKeys.date] as? String,
            HistoryStorage.isValidDateKey(date) else {
            throw ActivityDataSyncError.invalidRecordIdentity
        }

        guard let activityDataPayload = record[FieldKeys.activityData] as? Data else {
            throw StorageCompatibilityError.incompleteSource
        }
        let counts = try JSONDecoder().decode(ActivityDataCounts.self, from: activityDataPayload)
        guard counts.hasNonnegativeCounts else {
            throw StorageCompatibilityError.incompleteSource
        }

        return try ActivityDataSyncRecord(
            deviceID: deviceID,
            activityData: SyncedActivityData(aggregationVersion: aggregationVersion, date: date, counts: counts),
            updatedAt: record[FieldKeys.updatedAt] as? Date ?? record.modificationDate,
            recordName: record.recordID.recordName
        )
    }

    static func optionalIntValue(_ value: CKRecordValue?) -> Int? {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let value = value as? Int {
            return value
        }
        return nil
    }
}
