import Foundation

nonisolated enum UsageHeatmapTokenState: Equatable {
    case available(Int)
    case pending
    case unavailable

    var count: Int? {
        guard case let .available(count) = self else {
            return nil
        }

        return count
    }
}

/// 每日 Token 总量取自 app-server, 活动统计和 Token 明细取自历史快照
nonisolated struct UsageHeatmapDay: Equatable, Identifiable {
    let startDate: String
    let tokenState: UsageHeatmapTokenState
    let activityData: ActivityDataMetrics
    var tokenUsage: TokenUsage?

    var id: String {
        startDate
    }

    var tokenCount: Int? {
        tokenState.count
    }

    var tokensForHeatmap: Int {
        tokenCount ?? 0
    }

    static func grid(
        usage: CodexUsageSnapshot?,
        history: HistorySnapshot,
        columnCount: Int,
        today: Date
    ) -> [UsageHeatmapDay?] {
        let hasDailyUsageBuckets = usage?.hasDailyUsageBuckets == true
        let todayString = CodexDateFormat.dayString(from: today)

        return CodexWeekGrid.dates(
            columnCount: columnCount,
            today: today
        )
        .map { date -> UsageHeatmapDay? in
            guard let date else {
                return nil
            }

            let startDate = CodexDateFormat.dayString(from: date)
            // 先确认接口提供了按日用量, 才能把缺少的历史日期记为 0, 今天的用量可能还没到
            let tokenState: UsageHeatmapTokenState = if !hasDailyUsageBuckets {
                .unavailable
            } else if let count = usage?.tokenCount(on: startDate) {
                .available(count)
            } else {
                startDate == todayString ? .pending : .available(0)
            }
            return UsageHeatmapDay(
                startDate: startDate,
                tokenState: tokenState,
                activityData: history.unavailableActivityDataDates.contains(startDate) ? .unavailable(startDate: startDate)
                    : history.activityDataByDate[startDate] ?? (history.isActivityDataComplete ? .empty(startDate: startDate) : .unavailable(startDate: startDate)),
                tokenUsage: history.tokenUsageByDate[startDate]
            )
        }
    }
}

nonisolated enum UsageHeatmapMode: String {
    case daily
    case weekly
}

/// 日详情保留已采集数据, 周汇总只累计接口总量已知的日期
nonisolated struct UsageHeatmapPeriod: Equatable {
    let startDate: String
    let endDate: String
    let tokenState: UsageHeatmapTokenState
    let activityData: ActivityDataMetrics
    let tokenUsage: TokenUsage?

    var tokensForHeatmap: Int {
        tokenState.count ?? 0
    }

    init(day: UsageHeatmapDay) {
        startDate = day.startDate
        endDate = day.startDate
        tokenState = day.tokenState
        activityData = day.activityData
        tokenUsage = day.tokenUsage
    }

    private init?(weekDays days: [UsageHeatmapDay]) {
        guard let first = days.first,
              let weekStart = CodexDateFormat.dayDate(from: first.startDate),
              let weekEnd = CodexDateFormat.localGregorianCalendar.date(byAdding: .day, value: CodexWeekGrid.rowCount - 1, to: weekStart) else {
            return nil
        }
        startDate = first.startDate
        endDate = CodexDateFormat.dayString(from: weekEnd)
        tokenState = Self.totalTokenState(days)
        let countedDays = days.filter { $0.tokenCount != nil }
        // 每日快照不含会话标识, 周计数沿用每日统计之和
        let firstActivityData = countedDays.first?.activityData ?? .unavailable(startDate: first.startDate)
        activityData = countedDays.dropFirst().reduce(firstActivityData) { $0.adding($1.activityData) }
        let usages = countedDays.compactMap(\.tokenUsage)
        tokenUsage = usages.dropFirst().reduce(usages.first) { total, usage in
            total?.adding(usage)
        }
    }

    func filledRowCount(peakTokens: Int) -> Int {
        guard tokensForHeatmap > 0, peakTokens > 0 else { return 0 }
        let fraction = min(Double(tokensForHeatmap) / Double(peakTokens), 1)
        return max(1, Int(ceil(fraction * Double(CodexWeekGrid.rowCount))))
    }

    static func weeks(in days: [UsageHeatmapDay?]) -> [UsageHeatmapPeriod?] {
        stride(from: 0, to: days.count, by: CodexWeekGrid.rowCount).map { start in
            let weekDays = days[start ..< min(start + CodexWeekGrid.rowCount, days.count)].compactMap(\.self)
            return UsageHeatmapPeriod(weekDays: weekDays)
        }
    }

    /// 今天仍在等数据时先合计已知日期, 整周都在等待时保留 pending
    /// 任一天的数据源不可用, 就无法给出可靠的周总量
    private static func totalTokenState(_ days: [UsageHeatmapDay]) -> UsageHeatmapTokenState {
        var total = 0
        var hasAvailableDay = false
        for day in days {
            switch day.tokenState {
            case let .available(count):
                let sum = total.addingReportingOverflow(count)
                guard !sum.overflow else { return .unavailable }
                total = sum.partialValue
                hasAvailableDay = true
            case .pending:
                continue
            case .unavailable:
                return .unavailable
            }
        }
        return hasAvailableDay ? .available(total) : .pending
    }
}
