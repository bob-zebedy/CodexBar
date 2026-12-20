import os

/// 一次中断只记录一次原因, 手动重启后的首次重连失败单独报告
struct ActivityConnectionLog {
    enum Reason: String {
        case daemonRestart, initialConnectionFailed, disconnected, reconnectFailed

        func record() {
            if self == .daemonRestart {
                AppLog.activity.notice("活动连接已断开: reason=daemonRestart")
            } else {
                AppLog.activity.error("活动数据源不可用: reason=\(rawValue, privacy: .public)")
            }
        }
    }

    private enum Restart {
        case running
        case succeeded(ContinuousClock.Instant)
    }

    private var restart: Restart?
    private var interruption: LogDuration?

    mutating func restartChanged(_ phase: AppServerStartup.RestartPhase, isConnected: Bool, now: ContinuousClock.Instant = .now) -> Reason? {
        switch phase {
        case .started:
            // 连续重启时只接管上一次重启引起的中断, 保留原有计时
            let canTrackRestart = interruption == nil ? isConnected : restart != nil
            if canTrackRestart {
                restart = .running
            }
        case .succeeded:
            if case .running = restart {
                restart = .succeeded(now)
            }
        case .failed:
            guard case .running = restart else { return nil }
            restart = nil
            if interruption != nil { return .disconnected }
        }
        return nil
    }

    mutating func failed(_ error: any Error, hasConnected: Bool, now: ContinuousClock.Instant = .now) -> Reason? {
        if interruption != nil {
            guard case .succeeded = restart else { return nil }
            restart = nil
            return .reconnectFailed
        }

        interruption = LogDuration()
        // 命令返回可能早于读取器察觉旧连接关闭, 只给这次断开留出短暂的轮询时间
        if case let .succeeded(finishedAt) = restart, now - finishedAt > .seconds(1) {
            restart = nil
        }
        if restart != nil, case AppServerError.serverConnectionClosed = error {
            return .daemonRestart
        }
        restart = nil
        return hasConnected ? .disconnected : .initialConnectionFailed
    }

    mutating func connected() -> LogDuration? {
        defer {
            interruption = nil
            restart = nil
        }
        return interruption
    }
}
