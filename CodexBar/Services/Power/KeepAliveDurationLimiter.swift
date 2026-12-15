import Combine
import Foundation
import os

/// 只累计防睡眠实际生效的时长
/// SuspendingClock 不受系统校时影响, 睡眠期间也不计时
/// 达到上限后保留 hasReached, 直到开始新周期或调整上限
@MainActor
final class KeepAliveDurationLimiter: ObservableObject {
    typealias MaximumDuration = KeepAliveController.MaximumDuration

    @Published private(set) var maximumDuration: MaximumDuration
    @Published private(set) var hasReached = false

    /// 状态变化时通知控制器重新判断能否防睡眠
    /// 开始, 暂停或重置计时时调用方会自行检查, 无需再通知
    var onStateChanged: ((LogTrigger) -> Void)?

    private let defaults: UserDefaults
    private var task: Task<Void, Never>?
    /// 已结束计时段的累计时长
    private var accumulated: TimeInterval = 0
    /// 当前这一段的起点, nil 表示没在累加
    private var runningSince: SuspendingClock.Instant?
    /// 防止在途回调在 stop 后重新启动计时器
    private var isRunning = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        maximumDuration = (defaults.object(forKey: Self.maximumDurationKey) as? Int)
            .flatMap(MaximumDuration.init(rawValue:)) ?? .twelveHours
    }

    func start() {
        isRunning = true
    }

    func stop() {
        isRunning = false
        reset()
    }

    func setMaximumDuration(_ maximumDuration: MaximumDuration) {
        guard maximumDuration != self.maximumDuration else {
            return
        }

        AppLog.keepAlive.notice("KeepAlive 防睡眠时间上限变更: threshold=\(maximumDuration.loggedHours)")
        self.maximumDuration = maximumDuration
        defaults.set(maximumDuration.rawValue, forKey: Self.maximumDurationKey)

        // 本轮还没开始计时, 调整上限不会改变防睡眠状态
        guard hasAccumulated else {
            return
        }

        // 调高上限后仍可能超时, 由 fireReached 避免重复记录和通知
        if let limit = maximumDuration.timeInterval, elapsed >= limit {
            fireReached()
            return
        }

        clearReached()
        schedule()
        onStateChanged?(.settings)
    }

    /// 防睡眠生效后开始计时, 已在计时则保留当前段
    func begin() {
        if runningSince == nil {
            runningSince = .now
            clearReached()
        }
        schedule()
    }

    /// 系统睡眠, 低电量阻断或 Power Helper 断开时只结算当前计时段
    func pause() {
        guard let runningSince else {
            return
        }

        accumulated += TimeInterval(runningSince.duration(to: .now))
        self.runningSince = nil
        cancelTask()
    }

    /// 有新任务或等待任务恢复运行时重新计时
    /// 调用方传入 isPreventingSleep, 尚未生效时只清零, 等 begin 开始计时
    func restart(isPreventingSleep: Bool, reason: KeepAliveTaskState.RunningChange) {
        if isRunning, hasAccumulated, maximumDuration != .unlimited {
            AppLog.keepAlive.notice("KeepAlive 最长持续时间计时已重置: reason=\(reason.rawValue, privacy: .public)")
        }
        accumulated = 0
        clearReached()
        runningSince = isPreventingSleep ? .now : nil
        schedule()
    }

    func reset() {
        cancelTask()
        runningSince = nil
        accumulated = 0
        clearReached()
    }

    /// objectWillChange 会转发给 KeepAliveController, 重复写入相同的值也会刷新设置页和活动卡片
    private func clearReached() {
        guard hasReached else {
            return
        }

        hasReached = false
    }

    /// 本轮防睡眠总时长, 包括当前计时段
    private var elapsed: TimeInterval {
        guard let runningSince else {
            return accumulated
        }

        return accumulated + TimeInterval(runningSince.duration(to: .now))
    }

    private var hasAccumulated: Bool {
        runningSince != nil || accumulated > 0
    }

    private func schedule() {
        let wasScheduled = task != nil
        cancelTask()

        guard isRunning,
              runningSince != nil,
              !hasReached,
              let limit = maximumDuration.timeInterval else {
            return
        }

        let remaining = limit - elapsed
        guard remaining > 0 else {
            fireReached()
            return
        }

        if !wasScheduled {
            let threshold = maximumDuration.loggedHours
            let timeLeft = LogDuration.seconds(remaining)
            AppLog.keepAlive.notice("KeepAlive 最长持续时间计时已开始: threshold=\(threshold); remaining=\(timeLeft, privacy: .public)")
        }

        // 到期计时与累计时长使用同一种时钟, 避免唤醒后提前触发上限
        let deadline = SuspendingClock.Instant.now.advanced(by: .seconds(remaining))
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: SuspendingClock())
            guard !Task.isCancelled, let self else {
                return
            }
            task = nil
            fireReached()
        }
    }

    private func fireReached() {
        guard hasAccumulated, !hasReached else {
            return
        }

        markReached()
        onStateChanged?(.limitReached)
    }

    private func markReached() {
        cancelTask()
        hasReached = true
        let thresholdHours = maximumDuration.loggedHours
        AppLog.keepAlive.notice("KeepAlive 已达上限: threshold=\(thresholdHours)")
    }

    private func cancelTask() {
        task?.cancel()
        task = nil
    }

    private static let maximumDurationKey = "KeepAlive.maximumContinuousDurationSeconds"
}
