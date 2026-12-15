import Foundation
import os

/// 根据任务快照判断防睡眠需求, 只在最后一个计入防睡眠的任务结束时开始延迟
@MainActor
final class KeepAliveTaskState {
    typealias ReleaseDelay = KeepAliveController.ReleaseDelay

    enum RunningChange: String {
        case newTask
        case taskResumed
        case newAndResumed
    }

    private var running = Set<UUID>()
    private var waiting = Set<UUID>()
    private var pendingRelease: (startedAt: ContinuousClock.Instant, task: Task<Void, Never>)?
    var onDelayExpired: (() -> Void)?

    var isEmpty: Bool {
        running.isEmpty && waiting.isEmpty
    }

    var isDelayingRelease: Bool {
        pendingRelease != nil
    }

    func hasTasks(includingWaiting: Bool) -> Bool {
        !running.isEmpty || (includingWaiting && !waiting.isEmpty)
    }

    /// 区分新任务和从等待恢复的任务, 同一份快照只重置一次时限
    func update(
        _ snapshot: ActivitySnapshot,
        includingWaiting: Bool,
        releaseDelay: ReleaseDelay,
        now: ContinuousClock.Instant = .now
    ) -> RunningChange? {
        let previousRunning = running
        let previousWaiting = waiting
        (running, waiting) = snapshot.keepAliveTaskIDs
        if hasTasks(includingWaiting: includingWaiting) {
            cancelDelay(reason: "taskActive")
        } else if releaseDelay != .immediate, !isDelayingRelease {
            let previous = includingWaiting ? previousRunning.union(previousWaiting) : previousRunning
            if !previous.isEmpty, didFinishTask(in: snapshot, matching: previous) {
                scheduleRelease(after: releaseDelay, now: now)
            }
        }
        guard !running.isSubset(of: previousRunning) else { return nil }
        guard !running.isDisjoint(with: previousWaiting) else { return .newTask }
        let hasNewTask = running.contains { !previousRunning.contains($0) && !previousWaiting.contains($0) }
        return hasNewTask ? .newAndResumed : .taskResumed
    }

    /// 转为等待, 异常任务被隐藏或数据源断开也会清空运行列表, 只有匹配的终态才算结束
    private func didFinishTask(in snapshot: ActivitySnapshot, matching previous: Set<UUID>) -> Bool {
        snapshot.recentCompletions.contains { $0.taskID.map(previous.contains) == true }
            || snapshot.recentTerminations.contains { $0.taskID.map(previous.contains) == true }
    }

    /// 调整时长仍从任务结束时算起, 重复快照也不会延长等待
    func rescheduleRelease(after delay: ReleaseDelay, now: ContinuousClock.Instant = .now) {
        guard isDelayingRelease else { return }
        scheduleRelease(after: delay, now: now)
    }

    private func scheduleRelease(after delay: ReleaseDelay, now: ContinuousClock.Instant) {
        let startedAt = pendingRelease?.startedAt ?? now
        let deadline = startedAt.advanced(by: .seconds(delay.rawValue))
        if let pendingRelease {
            let remaining = LogDuration.seconds(max(.zero, now.duration(to: deadline)))
            AppLog.keepAlive.notice("KeepAlive 延迟解除倒计时已调整: seconds=\(delay.rawValue); remaining=\(remaining, privacy: .public)")
            pendingRelease.task.cancel()
        } else {
            AppLog.keepAlive.notice("KeepAlive 延迟解除倒计时已开始: seconds=\(delay.rawValue)")
        }
        guard delay != .immediate, deadline > now else {
            finishDelay()
            return
        }
        let task = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, clock: ContinuousClock()) } catch { return }
            guard !Task.isCancelled, let self else { return }
            finishDelay()
            onDelayExpired?()
        }
        pendingRelease = (startedAt, task)
    }

    private func finishDelay() {
        pendingRelease = nil
        AppLog.keepAlive.notice("KeepAlive 延迟解除倒计时已结束")
    }

    func cancelDelay(reason: String) {
        guard let pendingRelease else { return }
        pendingRelease.task.cancel()
        self.pendingRelease = nil
        AppLog.keepAlive.notice("KeepAlive 延迟解除倒计时已取消: reason=\(reason, privacy: .public)")
    }

    func reset() {
        cancelDelay(reason: "stopped")
        running.removeAll()
        waiting.removeAll()
    }
}
