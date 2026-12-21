import Foundation
import os

nonisolated struct HistoryMaintenanceCounts {
    var attemptedDateCount = 0
    var eventCountDelta = 0
    var written = 0
    var failed = 0
    var pruned = 0
    var dateRange = "-"
    /// 此前连续无变化的轮数, 用于确认日志静默期间维护仍在执行
    var idle = 0

    /// 本轮是否有聚合处理结果或过期清理, 包括处理失败的情况
    var hasWork: Bool {
        attemptedDateCount > 0 || failed > 0 || pruned > 0
    }
}

/// 原始事件与聚合进度由数据库事务维护, 同步只读取已提交的聚合
actor HistoryService {
    private let database: HistoryDatabaseStore
    private let syncService: SyncService
    private let tokenUsageHistory: TokenUsageHistoryStore
    private var idleMaintenanceRounds = 0
    private var lastRetentionCutoff: Date?

    init(
        directoryURL: URL = AppStoragePaths.directoryURL(),
        syncService: SyncService? = nil,
        tokenUsageHistory: TokenUsageHistoryStore? = nil
    ) {
        database = HistoryDatabaseStore.shared(in: directoryURL)
        self.syncService = syncService ?? SyncService(directoryURL: directoryURL)
        self.tokenUsageHistory = tokenUsageHistory ?? TokenUsageHistoryStore(directoryURL: directoryURL)
    }

    func refreshSnapshot(synchronize: Bool = false, trigger: LogTrigger = .auto) async -> HistorySnapshot {
        var aggregates: [ActivityDataAggregate] = []
        var pending = Set<String>()
        var readable = true
        do {
            (aggregates, pending) = try await database.access { database in
                var aggregates: [ActivityDataAggregate] = []
                let pending = try database.pendingActivityDataDates { aggregates.append($0) }
                return (aggregates, Set(pending))
            }
        } catch {
            readable = false
            AppLog.history.error("活动历史读取失败: \(error.localizedDescription, privacy: .public)")
        }
        let tokenUsageSnapshot: TokenUsageHistorySnapshot
        do {
            tokenUsageSnapshot = try await tokenUsageHistory.refreshSnapshot()
        } catch {
            // 保留上次汇总供面板展示, 无法核对原始记录时暂停上传这些日期的用量
            tokenUsageSnapshot = await TokenUsageHistorySnapshot(aggregates: (try? tokenUsageHistory.persistedAggregates()) ?? [], coverage: .unavailable)
            AppLog.history.error("Token 历史读取失败: \(error.localizedDescription, privacy: .public)")
        }
        // 待重算的日期仍可显示上次汇总, 上传时先排除, 防止旧值覆盖云端结果
        let sync: SyncSnapshot = if synchronize {
            await syncService.synchronizeIfEnabled(
                localActivityDataAggregates: aggregates.filter { !pending.contains($0.date) }, tokenUsage: tokenUsageSnapshot, trigger: trigger
            )
        } else {
            await syncService.snapshotFromCacheIfEnabled(tokenUsage: tokenUsageSnapshot)
        }
        var snapshot = HistorySnapshot(localActivityDataAggregates: aggregates, syncedActivityDataRecords: sync.activityDataByID, currentDeviceID: sync.currentDeviceID)
        snapshot.tokenUsageByDate = sync.tokenUsageByDate ?? TokenUsageAggregate.tokenUsageByDate(tokenUsageSnapshot.aggregates)
        snapshot.isActivityDataComplete = snapshot.isActivityDataComplete && readable && sync.isActivityDataComplete
        // 本机还没算出当天的汇总时, 只有本机的同步副本能补齐这部分数据
        let known = Set(aggregates.map(\.date)).union(sync.activityDataByID.values.lazy.filter { $0.deviceID == sync.currentDeviceID }.map(\.date))
        snapshot.unavailableActivityDataDates.formUnion(pending.subtracting(known))
        return snapshot
    }

    func refreshSnapshotWithMaintenance(
        synchronize: Bool, trigger: LogTrigger, now: Date = Date()
    ) async -> (snapshot: HistorySnapshot, counts: HistoryMaintenanceCounts?) {
        await syncService.pruneLocalCaches(now: now)
        var counts = HistoryMaintenanceCounts()
        do {
            let cutoff = HistoryStorage.retentionCutoffDate(today: now)
            if lastRetentionCutoff != cutoff {
                counts.pruned = try await database.access { try $0.prune(now: now) }
                lastRetentionCutoff = cutoff
            }
            let (dates, previous) = try await database.access { database in
                var previous: [String: Int] = [:]
                let dates = try database.pendingActivityDataDates { previous[$0.date] = $0.eventCount ?? 0 }
                return (dates, previous)
            }
            counts.dateRange = dates.first.map { $0 == dates.last ? $0 : $0 + ".." + (dates.last ?? $0) } ?? "-"
            // 每天单独提交, 某天失败不影响后面的日期, 下轮再处理失败的那天
            for date in dates {
                counts.attemptedDateCount += 1
                do {
                    let aggregate = try await database.access { try $0.aggregateActivityData(date: date, now: now) }
                    counts.eventCountDelta += (aggregate.eventCount ?? 0) - (previous[date] ?? 0)
                    counts.written += 1
                } catch {
                    counts.failed += 1
                    AppLog.history.error("活动聚合失败: date=\(date, privacy: .public) detail=\(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            counts.failed += 1
            AppLog.history.error("历史维护失败: \(error.localizedDescription, privacy: .public)")
        }
        counts.idle = idleMaintenanceRounds
        idleMaintenanceRounds = counts.hasWork ? 0 : idleMaintenanceRounds + 1
        return await (refreshSnapshot(synchronize: synchronize, trigger: trigger), counts.hasWork ? counts : nil)
    }

    /// 活动和 Token 各自从原始记录重建, 同一天只计一次, 任一项失败就从成功天数里扣除
    func rebuildData(for dateKeys: [String], synchronize: Bool) async throws -> HistoryDataRebuildOutcome {
        let dates = Set(dateKeys.filter(HistoryStorage.isValidDateKey))
        guard !dates.isEmpty else { throw HistoryDataRebuildError.sourceUnavailable }
        let available = try await database.access { try Set($0.dates()) }
        var rebuilt: [ActivityDataAggregate] = []
        var failed: [String] = []
        for date in dates.intersection(available).sorted() {
            do {
                try await rebuilt.append(database.access { try $0.aggregateActivityData(date: date, rebuilding: true) })
            } catch {
                failed.append(date)
            }
        }
        let tokenUsageRebuild: TokenUsageRebuildResult
        do {
            tokenUsageRebuild = try await tokenUsageHistory.rebuild(for: Array(dates))
        } catch {
            tokenUsageRebuild = TokenUsageRebuildResult(failedDateKeys: dates.sorted())
        }
        guard !rebuilt.isEmpty || !tokenUsageRebuild.dateKeys.isEmpty else { throw HistoryDataRebuildError.sourceUnavailable }
        let snapshot = await refreshSnapshot(synchronize: synchronize, trigger: .manual)
        let tokenUsageAggregates = await (try? tokenUsageHistory.persistedAggregates()) ?? []
        let tokenUsagePending = await syncService.hasPendingTokenUsageUpdates(local: tokenUsageAggregates)
        let localActivityData = await (try? database.access { try $0.activityDataAggregates() }) ?? []
        let activityDataPending = await syncService.hasPendingActivityDataUpdates(local: localActivityData)
        let tokenUsageFailures = tokenUsageRebuild.failedDateKeys
        let summary = HistoryDataRebuildSummary(
            rebuiltDateCount: Set(rebuilt.map(\.date)).union(tokenUsageRebuild.dateKeys).subtracting(failed).subtracting(tokenUsageFailures).count,
            eventCount: rebuilt.reduce(0) { $0 + ($1.eventCount ?? 0) }, isSyncPending: tokenUsagePending || activityDataPending,
            failedDateKeys: failed, failedTokenUsageDateKeys: tokenUsageFailures,
            tokenUsageEventCount: tokenUsageRebuild.eventCount
        )
        return HistoryDataRebuildOutcome(snapshot: snapshot, summary: summary)
    }
}

nonisolated struct HistoryDataRebuildSummary: Equatable, Sendable {
    let rebuiltDateCount: Int
    let eventCount: Int
    let isSyncPending: Bool
    let failedDateKeys: [String]
    let failedTokenUsageDateKeys: [String]
    let tokenUsageEventCount: Int

    var didFailTokenUsageRebuild: Bool {
        !failedTokenUsageDateKeys.isEmpty
    }
}

nonisolated struct HistoryDataRebuildOutcome {
    let snapshot: HistorySnapshot
    let summary: HistoryDataRebuildSummary
}

nonisolated enum HistoryDataRebuildError: LocalizedError {
    case sourceUnavailable

    var errorDescription: String? {
        switch self {
        case .sourceUnavailable:
            String(localized: "history.rebuild.error.source-unavailable")
        }
    }
}
