import Foundation
import os

/// 维护或刷新期间收到的同步请求先入队, 多次请求合并执行
@MainActor
final class HistoryWorkScheduler {
    typealias RebuildCompletion = (Result<HistoryDataRebuildSummary, Error>) -> Void
    typealias RebuildHandler = ([String], @escaping RebuildCompletion) -> Void

    private static let syncCooldown: TimeInterval = 8

    private let maintenance: (Bool, LogTrigger) async -> HistoryMaintenanceCounts?
    private let rebuild: ([String], Bool) async throws -> HistoryDataRebuildSummary
    private let syncActivation: () -> SyncActivation
    private var runningWork: RunningWork?
    private var pendingRebuild: RebuildRequest?
    private var cooldownTask: Task<Void, Never>?
    private var lastSyncFinishedAt: Date?
    /// 已排队的请求只保留最早的触发来源
    private var pendingSyncTrigger: LogTrigger?
    private var pendingMaintenanceTrigger: LogTrigger?

    convenience init(viewModel: HistoryViewModel, syncActivation: @escaping () -> SyncActivation) {
        self.init(
            syncActivation: syncActivation,
            maintenance: { await viewModel.refreshMaintenance(synchronize: $0, trigger: $1) },
            rebuild: { try await viewModel.rebuildData(for: $0, synchronize: $1) }
        )
    }

    init(
        syncActivation: @escaping () -> SyncActivation,
        maintenance: @escaping (Bool, LogTrigger) async -> HistoryMaintenanceCounts?,
        rebuild: @escaping ([String], Bool) async throws -> HistoryDataRebuildSummary
    ) {
        self.syncActivation = syncActivation
        self.maintenance = maintenance
        self.rebuild = rebuild
    }

    deinit {
        runningWork?.task.cancel()
        cooldownTask?.cancel()
    }

    func requestMaintenance(trigger: LogTrigger) {
        pendingMaintenanceTrigger = pendingMaintenanceTrigger ?? trigger
        if syncActivation().isActive {
            pendingSyncTrigger = pendingSyncTrigger ?? trigger
        }

        drain()
    }

    func requestSync(trigger: LogTrigger) {
        let activation = syncActivation()
        guard activation.isActive else {
            let details = LogFields.joined(
                "trigger=\(trigger.rawValue)",
                "reason=\(activation.rawValue)"
            )
            AppLog.sync.notice("同步已跳过: \(details, privacy: .public)")
            cancelSyncKeepingLocalMaintenance()
            return
        }

        pendingSyncTrigger = pendingSyncTrigger ?? trigger
        drain()
    }

    func requestRebuild(
        for dateKeys: [String],
        completion: @escaping RebuildCompletion
    ) {
        pendingRebuild?.completion(.failure(CancellationError()))
        pendingRebuild = RebuildRequest(dateKeys: dateKeys, completion: completion)
        cancelCooldownTask()
        drain()
    }

    private func cancelSyncKeepingLocalMaintenance() {
        if let runningWork, runningWork.synchronizes {
            // 当前任务同时负责本地维护时, 取消同步前先把维护请求放回队列
            if let trigger = runningWork.localMaintenanceTrigger {
                pendingMaintenanceTrigger = trigger
            }
            runningWork.task.cancel()
        }
        pendingSyncTrigger = nil
        cancelCooldownTask()
        drain()
    }

    func cancel() {
        runningWork?.task.cancel()
        pendingSyncTrigger = nil
        pendingMaintenanceTrigger = nil
        cancelCooldownTask()
        pendingRebuild?.completion(.failure(CancellationError()))
        pendingRebuild = nil
    }

    // MARK: - 任务调度与执行

    private func drain() {
        guard runningWork == nil else {
            return
        }

        if let pendingRebuild {
            startRebuild(pendingRebuild)
            return
        }

        // 同步冷却期间仍可单独执行本地维护, 同步请求留到冷却结束
        var syncCooldownRemaining: TimeInterval?
        if pendingSyncTrigger != nil, syncActivation().isActive {
            let remaining = remainingSyncCooldown()
            if remaining <= 0 {
                startMaintenance(synchronize: true)
                return
            }

            syncCooldownRemaining = remaining
        } else {
            pendingSyncTrigger = nil
            cancelCooldownTask()
        }

        if pendingMaintenanceTrigger != nil {
            startMaintenance(synchronize: false)
            return
        }

        if let syncCooldownRemaining {
            scheduleCooldownDrain(after: syncCooldownRemaining)
        }
    }

    private func startMaintenance(synchronize: Bool) {
        let trigger = (synchronize ? pendingSyncTrigger : pendingMaintenanceTrigger) ?? .auto
        let duration = LogDuration()
        let localMaintenanceTrigger = pendingMaintenanceTrigger
        pendingMaintenanceTrigger = nil

        if synchronize {
            pendingSyncTrigger = nil
            cancelCooldownTask()
        }

        let task = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            let counts = await maintenance(synchronize, trigger)
            finishMaintenance(
                synchronize: synchronize,
                trigger: trigger,
                duration: duration,
                counts: counts
            )
        }
        runningWork = RunningWork(task: task, synchronizes: synchronize, localMaintenanceTrigger: localMaintenanceTrigger)
    }

    private func finishMaintenance(
        synchronize: Bool,
        trigger: LogTrigger,
        duration: LogDuration,
        counts: HistoryMaintenanceCounts?
    ) {
        logMaintenanceOutcome(
            synchronize: synchronize,
            trigger: trigger,
            duration: duration,
            counts: counts
        )
        finishRunningWork()

        if !syncActivation().isActive {
            pendingSyncTrigger = nil
            cancelCooldownTask()
        }

        drain()
    }

    private func startRebuild(_ request: RebuildRequest) {
        pendingRebuild = nil
        let synchronize = syncActivation().isActive

        let task = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else {
                return
            }

            let result: Result<HistoryDataRebuildSummary, Error>
            do {
                result = try await .success(
                    rebuild(request.dateKeys, synchronize)
                )
            } catch {
                let details = LogFields.joined(
                    "stage=request",
                    "dates=\(request.dateKeys.count)",
                    "detail=\(error.localizedDescription)"
                )
                AppLog.history.error("数据重建失败: \(details, privacy: .public)")
                result = .failure(error)
            }

            finishRunningWork()
            request.completion(result)
            drain()
        }
        runningWork = RunningWork(task: task, synchronizes: synchronize, localMaintenanceTrigger: nil)
    }

    private func finishRunningWork() {
        let synchronizes = runningWork?.synchronizes == true
        runningWork = nil
        if synchronizes, !Task.isCancelled {
            lastSyncFinishedAt = Date()
        }
    }

    /// 没有变化时省略周期日志, 同步的起止时间由 SyncService 另行记录
    private func logMaintenanceOutcome(
        synchronize: Bool,
        trigger: LogTrigger,
        duration: LogDuration,
        counts: HistoryMaintenanceCounts?
    ) {
        guard let counts else {
            return
        }

        let triggerName = trigger.rawValue
        let sync = synchronize ? 1 : 0
        let range = counts.dateRange
        let elapsed = duration.elapsed
        let details = LogFields.joined(
            "trigger=\(triggerName)",
            "sync=\(sync)",
            "idle=\(counts.idle)",
            "dates=\(counts.attemptedDateCount)",
            "range=\(range)",
            "events=\(counts.eventCountDelta)",
            "written=\(counts.written)",
            "failed=\(counts.failed)",
            "pruned=\(counts.pruned)",
            "elapsed=\(elapsed)"
        )
        AppLog.history.notice("统计刷新完成: \(details, privacy: .public)")
    }

    // MARK: - 同步冷却与延迟执行

    private func remainingSyncCooldown() -> TimeInterval {
        guard let lastSyncFinishedAt else {
            return 0
        }

        let elapsed = Date().timeIntervalSince(lastSyncFinishedAt)
        return max(0, Self.syncCooldown - elapsed)
    }

    /// 请求在冷却期结束后仍会执行, 延后原因只在入队时记一次
    private func scheduleCooldownDrain(after delay: TimeInterval) {
        guard cooldownTask == nil else {
            return
        }

        let trigger = pendingSyncTrigger ?? .auto
        let remaining = LogDuration.seconds(delay)
        let details = LogFields.joined(
            "trigger=\(trigger.rawValue)",
            "reason=cooldown",
            "remaining=\(remaining)"
        )
        AppLog.sync.notice("同步已延后: \(details, privacy: .public)")

        let milliseconds = max(1, Int((delay * 1000).rounded(.up)))
        cooldownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(milliseconds))
            guard let self, !Task.isCancelled else {
                return
            }

            cooldownTask = nil
            drain()
        }
    }

    private func cancelCooldownTask() {
        cooldownTask?.cancel()
        cooldownTask = nil
    }

    private nonisolated struct RunningWork: Sendable {
        let task: Task<Void, Never>
        let synchronizes: Bool
        let localMaintenanceTrigger: LogTrigger?
    }

    private struct RebuildRequest {
        let dateKeys: [String]
        let completion: RebuildCompletion
    }
}
