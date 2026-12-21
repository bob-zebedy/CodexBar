import Foundation

nonisolated enum CodexPercentageFormat {
    static func string(from percent: Int, locale: Locale = .autoupdatingCurrent) -> String {
        percent.formatted(
            .percent
                .scale(1)
                .precision(.fractionLength(0))
                .locale(locale)
        )
    }
}

/// 菜单面板把账户, 额度窗口和用量汇总在同一份快照中
nonisolated struct CodexQuotaSnapshot: Equatable {
    let account: CodexAccount
    let planType: String?
    let ordinaryUsageAllowed: Bool?
    let credits: RateLimitCreditsSnapshot?
    let resetCreditsAvailableCount: Int?
    let resetCreditExpirationDates: [Date]?
    let autoResetCandidates: [AutoResetCandidate]?
    let generatedAt: Date
    let limits: [CodexQuotaLimitSnapshot]
    let usage: CodexUsageSnapshot?
    let isRateLimitsStale: Bool
    let isUsageStale: Bool

    var accountLabel: String {
        account.displayName
    }

    var planLabel: String? {
        account.planType ?? planType
    }

    var hasTrustedData: Bool {
        hasTrustedRateLimitsData || hasTrustedUsageData
    }

    var codexLimit: CodexQuotaLimitSnapshot? {
        limits.first {
            $0.limitID.compare("codex", options: [.caseInsensitive]) == .orderedSame
        }
    }

    private var hasTrustedRateLimitsData: Bool {
        !limits.isEmpty && !isRateLimitsStale
    }

    private var hasTrustedUsageData: Bool {
        usage != nil && !isUsageStale
    }
}

/// 界面按 limitID 区分额度, 服务端省略名称时也用它作为标题
nonisolated struct CodexQuotaLimitSnapshot: Equatable, Identifiable {
    let limitID: String
    let limitName: String?
    let windows: [QuotaWindow]

    var id: String {
        limitID
    }

    func window(ofKind kind: QuotaWindowKind) -> QuotaWindow? {
        windows.first { $0.kind == kind }
    }

    var title: String {
        if let limitName, !limitName.isEmpty {
            return limitName.capitalizingFirstLetter()
        }

        return limitID.capitalizingFirstLetter()
    }
}

private nonisolated extension String {
    func capitalizingFirstLetter() -> String {
        guard let first else {
            return self
        }

        return first.uppercased() + dropFirst()
    }
}

/// 菜单栏指示器用 primary 或 secondary 选择对应的额度窗口
nonisolated enum QuotaWindowKind: String, Equatable {
    case primary
    case secondary
}

/// 用 kind 标识额度窗口, 周期长短由服务端返回的分钟数决定
nonisolated struct QuotaWindow: Equatable, Identifiable {
    let kind: QuotaWindowKind
    let windowDurationMins: Int?
    let usedPercent: Int?
    let resetsAt: Date?

    var id: String {
        kind.rawValue
    }

    var label: String {
        Self.windowLabel(for: windowDurationMins)
    }

    /// 缺少用量时这里也返回 0, 判断额度是否用尽前先检查 hasData
    var remainingPercent: Int {
        guard let usedPercent else {
            return 0
        }

        return max(0, min(100, 100 - usedPercent))
    }

    var hasData: Bool {
        usedPercent != nil
    }

    private static func windowLabel(for minutes: Int?) -> String {
        guard let minutes, minutes > 0 else {
            return String(localized: "quota.window.fallback")
        }

        let minutesPerHour = 60
        let minutesPerDay = 24 * minutesPerHour
        let minutesPerWeek = 7 * minutesPerDay
        let minutesPerMonth = 4 * minutesPerWeek

        if minutes.isMultiple(of: minutesPerMonth) {
            let months = minutes / minutesPerMonth
            return months == 1 ? "Monthly" : "\(months) Months"
        }

        if minutes.isMultiple(of: minutesPerWeek) {
            let weeks = minutes / minutesPerWeek
            return weeks == 1 ? "Weekly" : "\(weeks) Weeks"
        }

        if minutes.isMultiple(of: minutesPerDay) {
            let days = minutes / minutesPerDay
            return days == 1 ? "Daily" : "\(days) Days"
        }

        if minutes.isMultiple(of: minutesPerHour) {
            let hours = minutes / minutesPerHour
            return hours == 1 ? "Hourly" : "\(hours) Hours"
        }

        return "\(minutes) Mins"
    }
}

// MARK: - 额度与重置凭证响应

/// account/rateLimits/read 返回主额度, 也可能附带按 ID 分组的额度和重置凭证
nonisolated struct AccountRateLimitsResponse: Decodable {
    let ordinaryUsageAllowed: Bool?
    let rateLimits: RateLimitSnapshot
    let rateLimitsByLimitID: [String: RateLimitSnapshot]?
    let rateLimitResetCredits: RateLimitResetCreditsSummary?

    private enum CodingKeys: String, CodingKey {
        case ordinaryUsageAllowed
        case rateLimits
        case rateLimitsByLimitID = "rateLimitsByLimitId"
        case rateLimitResetCredits
    }
}

/// 可用次数和凭证明细分开返回, 仅凭次数无法判断哪张凭证即将过期
nonisolated struct RateLimitResetCreditsSummary: Decodable {
    let availableCount: Int
    let credits: [RateLimitResetCredit]?

    func availableExpirationDates(now: Date) -> [Date]? {
        guard availableCount > 0, let credits else {
            return nil
        }

        return credits.compactMap { credit in
            guard credit.status == "available", let expirationDate = credit.expirationDate,
                  expirationDate > now else {
                return nil
            }

            return expirationDate
        }
        .sorted()
    }

    /// 仅保留状态为 available 且有过期时间的 codexRateLimits 凭证
    /// 明细缺失时返回 nil, 有明细但没有符合条件的凭证时返回空数组
    var autoResetCandidates: [AutoResetCandidate]? {
        guard let credits else {
            return nil
        }

        return credits.compactMap { credit in
            guard credit.status == "available",
                  credit.resetType == "codexRateLimits",
                  let expirationDate = credit.expirationDate else {
                return nil
            }

            return AutoResetCandidate(
                id: credit.id,
                expirationDate: expirationDate
            )
        }
    }
}

nonisolated struct RateLimitResetCredit: Decodable {
    let id: String
    let status: String
    let resetType: String
    let expiresAt: Int64?

    var expirationDate: Date? {
        expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

/// 自动重置只保留凭证 ID 和过期时间
nonisolated struct AutoResetCandidate: Equatable, Sendable {
    let id: String
    let expirationDate: Date
}

/// 自动重置前重新读取的账户和凭证明细
nonisolated struct AutoResetRead: Sendable {
    let accountIdentity: String
    let availableCount: Int?
    let candidates: [AutoResetCandidate]?
}

nonisolated enum ResetCreditConsumeOutcome: String, Decodable, Sendable {
    case reset
    case nothingToReset
    case noCredit
    case alreadyRedeemed
}

nonisolated struct ResetCreditConsumeResponse: Decodable, Sendable {
    let outcome: ResetCreditConsumeOutcome
}

nonisolated struct ResetCreditConsumeResult: Sendable {
    let outcome: ResetCreditConsumeOutcome
    let refreshedRead: AutoResetRead?
}

nonisolated enum AutoResetServiceError: Error, Sendable {
    case accountChanged
    case deadlineReached
}

/// 同一额度可以单独缺少 primary 或 secondary 窗口
nonisolated struct RateLimitSnapshot: Decodable {
    let limitID: String?
    let limitName: String?
    let planType: String?
    let primary: RateLimitWindow?
    let secondary: RateLimitWindow?
    let credits: RateLimitCreditsSnapshot?

    private enum CodingKeys: String, CodingKey {
        case limitID = "limitId"
        case limitName, planType, primary, secondary, credits
    }
}

nonisolated struct RateLimitCreditsSnapshot: Decodable, Equatable {
    let balance: String?
    let hasCredits: Bool
    let unlimited: Bool
}

/// resetsAt 使用 Unix 时间戳, 转成 Date 后再按本地时间展示
nonisolated struct RateLimitWindow: Decodable {
    let usedPercent: Int?
    let resetsAt: Int?
    let windowDurationMins: Int?

    var resetDate: Date? {
        guard let resetsAt else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(resetsAt))
    }
}

// MARK: - 菜单快照的组装

nonisolated extension CodexQuotaSnapshot {
    init(
        accountResponse: AccountReadResponse,
        rateLimitsResponse: AccountRateLimitsResponse?,
        usageResponse: AccountUsageResponse? = nil,
        isRateLimitsStale: Bool = false,
        isUsageStale: Bool = false,
        generatedAt: Date = Date()
    ) throws {
        guard let account = accountResponse.account else {
            throw AppServerError.notLoggedIn
        }

        let limits = rateLimitsResponse.map { response in
            Self.orderedSnapshots(from: response).compactMap { entry in
                CodexQuotaLimitSnapshot(limitID: entry.limitID, snapshot: entry.snapshot)
            }
        } ?? []

        let usage = usageResponse.map {
            CodexUsageSnapshot(summary: $0.summary, dailyBuckets: $0.dailyUsageBuckets)
        }
        let resetCreditExpirationDates = rateLimitsResponse?
            .rateLimitResetCredits?
            .availableExpirationDates(now: generatedAt)
        let autoResetCandidates = rateLimitsResponse?
            .rateLimitResetCredits?
            .autoResetCandidates

        // 账户有效时即使额度和用量都缺失, 菜单仍显示已登录并提示暂无数据
        self.init(
            account: account,
            planType: rateLimitsResponse?.rateLimits.planType,
            ordinaryUsageAllowed: rateLimitsResponse?.ordinaryUsageAllowed,
            credits: rateLimitsResponse.flatMap { Self.primaryCredits(from: $0) },
            resetCreditsAvailableCount: rateLimitsResponse?.rateLimitResetCredits?.availableCount,
            resetCreditExpirationDates: resetCreditExpirationDates,
            autoResetCandidates: autoResetCandidates,
            generatedAt: generatedAt,
            limits: limits,
            usage: usage,
            isRateLimitsStale: isRateLimitsStale,
            isUsageStale: isUsageStale
        )
    }

    private static func primaryCredits(from response: AccountRateLimitsResponse) -> RateLimitCreditsSnapshot? {
        let primaryLimitID = response.rateLimits.limitID ?? "codex"
        return response.rateLimitsByLimitID?[primaryLimitID]?.credits ?? response.rateLimits.credits
    }

    /// 顶层 rateLimits 指向的主额度排在首位, 其余按名称排序
    private static func orderedSnapshots(
        from response: AccountRateLimitsResponse
    ) -> [(limitID: String, snapshot: RateLimitSnapshot)] {
        let primaryLimitID = response.rateLimits.limitID ?? "codex"

        guard let byLimitID = response.rateLimitsByLimitID, !byLimitID.isEmpty else {
            return [(primaryLimitID, response.rateLimits)]
        }

        return byLimitID
            .map { (limitID: $0.key, snapshot: $0.value) }
            .sorted { lhs, rhs in
                if (lhs.limitID == primaryLimitID) != (rhs.limitID == primaryLimitID) {
                    return lhs.limitID == primaryLimitID
                }

                let lhsName = lhs.snapshot.limitName ?? lhs.limitID
                let rhsName = rhs.snapshot.limitName ?? rhs.limitID
                let nameOrder = lhsName.localizedStandardCompare(rhsName)
                if nameOrder != .orderedSame {
                    return nameOrder == .orderedAscending
                }

                return lhs.limitID.localizedStandardCompare(rhs.limitID) == .orderedAscending
            }
    }
}

nonisolated extension CodexQuotaLimitSnapshot {
    init?(limitID: String, snapshot: RateLimitSnapshot) {
        let windows = [(QuotaWindowKind.primary, snapshot.primary), (.secondary, snapshot.secondary)]
            .compactMap { kind, window in
                window.map { QuotaWindow(kind: kind, window: $0) }
            }

        guard !windows.isEmpty else {
            return nil
        }

        self.init(
            limitID: limitID,
            limitName: snapshot.limitName,
            windows: windows
        )
    }
}

nonisolated extension QuotaWindow {
    init(kind: QuotaWindowKind, window: RateLimitWindow) {
        self.init(
            kind: kind,
            windowDurationMins: window.windowDurationMins,
            usedPercent: window.usedPercent,
            resetsAt: window.resetDate
        )
    }
}
