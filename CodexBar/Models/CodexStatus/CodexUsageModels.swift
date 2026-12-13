import Foundation

/// account/usage 可以只返回汇总, 不提供每日明细
nonisolated struct AccountUsageResponse: Decodable {
    let summary: UsageSummary
    let dailyUsageBuckets: [DailyUsageBucket]?
}

nonisolated struct UsageSummary: Decodable, Equatable {
    let currentStreakDays: Int?
    let lifetimeTokens: Int?
    let longestRunningTurnSec: Int?
    let longestStreakDays: Int?
    let peakDailyTokens: Int?
}

/// startDate 是按日汇总用的 yyyy-MM-dd 日期键
nonisolated struct DailyUsageBucket: Decodable {
    let startDate: String
    let tokens: Int
}

/// 同一天可能有多条记录, 创建快照时先按日期求和, 供热力图反复查询
nonisolated struct CodexUsageSnapshot: Equatable {
    let summary: UsageSummary
    /// nil 表示接口没提供每日明细, 空字典表示提供了明细但没有记录
    private let tokensByDate: [String: Int]?

    var hasDailyUsageBuckets: Bool {
        tokensByDate != nil
    }

    init(summary: UsageSummary, dailyBuckets: [DailyUsageBucket]?) {
        self.summary = summary
        tokensByDate = dailyBuckets.map { buckets in
            buckets.reduce(into: [String: Int]()) { result, bucket in
                result[bucket.startDate, default: 0] += bucket.tokens
            }
        }
    }

    func tokenCount(on date: Date) -> Int? {
        let startDate = CodexDateFormat.dayString(from: date)
        return tokensByDate?[startDate]
    }
}
