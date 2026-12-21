import Combine
import Foundation
import os

nonisolated enum CodexStatusRefreshInterval: Int, CaseIterable, Sendable {
    case oneMinute = 60
    case twoMinutes = 120
    case threeMinutes = 180
    case fiveMinutes = 300
    case tenMinutes = 600

    var seconds: TimeInterval {
        TimeInterval(rawValue)
    }

    var title: String {
        String(localized: "duration.minutes", defaultValue: "\(rawValue / 60, specifier: "%lld")")
    }

    func remainingTime(since startedAt: Date?, now: Date) -> TimeInterval {
        guard let startedAt else {
            return 0
        }

        return max(0, seconds - now.timeIntervalSince(startedAt))
    }
}

/// UI 展示状态, 具体的连接和接口错误由服务层汇总到日志
nonisolated enum CodexLoadState: Equatable {
    case loading
    case loaded
    case notInstalled
    case notLoggedIn
    case unsupportedVersion(minimum: String)
    case initializationFailed

    var isError: Bool {
        switch self {
        case .notInstalled, .notLoggedIn, .unsupportedVersion, .initializationFailed: true
        case .loading, .loaded: false
        }
    }
}

enum CodexConnectionFailure: Equatable {
    case restart(String, reconnect: String? = nil)
    case reconnect(String, afterRestart: Bool = false)

    var message: String {
        switch self {
        case let .restart(reason, reconnect):
            guard let reconnect, reconnect != reason else { return reason }
            return reason + "\n" + reconnect
        case let .reconnect(reason, afterRestart):
            return afterRestart ? String(localized: "settings.codex.connection.error.after-restart", defaultValue: "\(reason)") : reason
        }
    }

    static func reason(for error: any Error) -> String {
        if let connection = error as? AppServerConnectionError {
            switch connection.code {
            case EACCES, EPERM: return String(localized: "settings.codex.connection.error.permission")
            case ETIMEDOUT: return String(localized: "settings.codex.connection.error.timeout")
            default: return String(localized: "codex.daemon.not-ready")
            }
        }
        return switch error {
        case AppServerError.serverTimeout:
            String(localized: "settings.codex.connection.error.timeout")
        case AppServerError.authenticationRequired:
            String(localized: "settings.codex.connection.error.authentication")
        case let AppServerStartup.StartupError.retryDeferred(cause), let AppServerStartup.StartupError.retryExhausted(cause):
            cause.map(reason(for:)) ?? String(localized: "codex.daemon.not-ready")
        case is AppServerStartup.StartupError, AppServerError.unsupportedVersion, AppServerError.invalidServerResponse:
            error.localizedDescription
        default:
            String(localized: "codex.daemon.not-ready")
        }
    }
}

/// 菜单面板主状态模型, 将服务层结果转换为状态并发布给 SwiftUI
@MainActor
final class CodexStatusViewModel: ObservableObject {
    @Published private(set) var snapshot: CodexQuotaSnapshot?
    @Published private(set) var isRefreshing = false
    @Published private(set) var loadState: CodexLoadState = .loading
    @Published private(set) var codexConnectionInfo: CodexServerConnectionInfo?
    @Published private(set) var autoRefreshCountdownStartedAt: Date?
    @Published private(set) var refreshIntervalOption: CodexStatusRefreshInterval

    /// 额度刷新完成后触发统计维护, 沿用本次刷新的触发来源
    private(set) var lastRefreshTrigger: LogTrigger = .launch

    enum ConnectionAction { case reconnect, restart }
    @Published private(set) var connectionAction: ConnectionAction?
    @Published private(set) var connectionFailure: CodexConnectionFailure?
    private var actionAwaitingRefresh: ConnectionAction?

    var autoRefreshIntervalSeconds: TimeInterval {
        refreshIntervalOption.seconds
    }

    private static let refreshIntervalKey = "DataUpdate.intervalSeconds"

    private let fetchResults = CurrentValueSubject<CodexFetchOutcome?, Never>(nil)
    var fetchOutcomes: AnyPublisher<CodexFetchOutcome, Never> {
        fetchResults.compactMap(\.self).eraseToAnyPublisher()
    }

    private let service: CodexStatusService
    private let serviceStatusMonitor: CodexServiceStatusMonitor?
    private let defaults: UserDefaults
    private var autoRefreshTask: Task<Void, Never>?
    private var pendingRefreshTask: Task<Void, Never>?
    private var accountNotificationTask: Task<Void, Never>?
    private var notificationRefreshTask: Task<Void, Never>?
    private var notificationSchedule = AccountNotificationSchedule()
    private var pendingForcedRefreshTrigger: LogTrigger?
    private let refreshCoordinator = RefreshTaskCoordinator()
    private var connectionInfoGeneration: UInt64 = 0

    init(
        service: CodexStatusService,
        serviceStatusMonitor: CodexServiceStatusMonitor? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.service = service
        self.serviceStatusMonitor = serviceStatusMonitor
        self.defaults = defaults
        refreshIntervalOption = (defaults.object(forKey: Self.refreshIntervalKey) as? Int)
            .flatMap(CodexStatusRefreshInterval.init(rawValue:)) ?? .oneMinute
    }

    deinit {
        autoRefreshTask?.cancel()
        accountNotificationTask?.cancel()
        notificationRefreshTask?.cancel()
        pendingRefreshTask?.cancel()
        refreshCoordinator.cancel()
    }

    // MARK: - 手动与定时刷新

    func refreshIfNeeded(trigger: LogTrigger) {
        guard refreshIntervalOption.remainingTime(since: autoRefreshCountdownStartedAt, now: Date()) == 0 else {
            return
        }

        refresh(trigger: trigger)
    }

    func startAutoRefresh() {
        guard autoRefreshTask == nil else {
            return
        }

        startAccountNotifications()
        refreshAfterCurrent(trigger: .launch)
        scheduleAutoRefresh()
    }

    func setRefreshIntervalOption(_ interval: CodexStatusRefreshInterval) {
        guard refreshIntervalOption != interval else {
            return
        }

        defaults.set(interval.rawValue, forKey: Self.refreshIntervalKey)
        refreshIntervalOption = interval
        AppLog.settings.notice("数据更新间隔变更: seconds=\(interval.rawValue)")
        if autoRefreshTask != nil {
            scheduleAutoRefresh()
        }
    }

    private func scheduleAutoRefresh() {
        autoRefreshTask?.cancel()
        autoRefreshTask = Task { [weak self] in
            // 每轮按剩余时间等待, 手动刷新后倒计时会自然重新对齐
            while !Task.isCancelled {
                guard let delay = self?.autoRefreshDelay else {
                    break
                }
                if await (try? Task.sleep(for: .seconds(delay))) == nil {
                    break
                }

                self?.refreshIfNeeded(trigger: .auto)
            }
        }
    }

    func refresh(trigger: LogTrigger) {
        guard !isRefreshing, connectionAction == nil else {
            return
        }

        // 持续推送和慢查询不能挤占已到期的定时维护
        let trigger = trigger == .accountNotification && autoRefreshTask != nil
            && refreshIntervalOption.remainingTime(since: autoRefreshCountdownStartedAt, now: Date()) == 0 ? .auto : trigger
        notificationRefreshTask?.cancel()
        notificationRefreshTask = nil
        notificationSchedule.didStartRefresh(at: .now)
        lastRefreshTrigger = trigger
        AppLog.app.notice("额度刷新开始: trigger=\(trigger.rawValue, privacy: .public)")
        let duration = LogDuration()

        refreshCoordinator.run(
            setRefreshing: { [weak self] in self?.setRefreshing($0) },
            operation: { [service = self.service, serviceStatusMonitor = self.serviceStatusMonitor] in
                // 账户推送不刷新服务状态, 常规刷新要等额度和服务状态都返回后再更新时间
                async let serviceStatus: Void? = trigger == .accountNotification ? nil : serviceStatusMonitor?.refresh()
                let result = await (
                    fetch: service.fetchOutcome(),
                    connectionInfo: service.currentConnectionInfo()
                )
                await serviceStatus
                return result
            },
            commit: { [weak self] result in
                guard let self else {
                    return
                }

                switch result.fetch.outcome {
                case let .data(snapshot):
                    self.snapshot = snapshot
                    loadState = .loaded
                case .notLoggedIn:
                    snapshot = nil
                    loadState = .notLoggedIn
                case .notInstalled:
                    snapshot = nil
                    loadState = .notInstalled
                case let .unsupportedVersion(minimum):
                    snapshot = nil
                    loadState = .unsupportedVersion(minimum: minimum)
                case .authenticationRequired, .initializationFailed:
                    snapshot = nil
                    loadState = .initializationFailed
                }

                fetchResults.send(result.fetch.outcome)

                // 系统日志只记各步结果, 额度和用量等请求详情仅在交互日志中保留
                logRefreshOutcome(
                    trigger: trigger,
                    trace: result.fetch.trace,
                    elapsed: duration.elapsed
                )
                codexConnectionInfo = result.connectionInfo
                finishConnectionRefresh(error: result.fetch.trace.connectionError)
                // 账户推送不重置倒计时, 避免连续推送推迟历史维护和同步
                if trigger != .accountNotification {
                    autoRefreshCountdownStartedAt = Date()
                }
            }
        )
    }

    // MARK: - 账户推送与待处理的刷新

    private func startAccountNotifications() {
        guard accountNotificationTask == nil else { return }
        accountNotificationTask = Task { [weak self, service] in
            while !Task.isCancelled, self != nil {
                let generation = self?.connectionInfoGeneration
                let change = await service.pollAccountChanges()
                guard !Task.isCancelled else { return }
                if generation == self?.connectionInfoGeneration, let change {
                    self?.receiveAccountChange(change)
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    func receiveAccountChange(_ change: AccountChange) {
        notificationSchedule.receive(change, at: .now)
        scheduleNotificationRefresh()
    }

    private func scheduleNotificationRefresh() {
        notificationRefreshTask?.cancel()
        notificationRefreshTask = nil
        guard !isRefreshing, connectionAction == nil, let deadline = notificationSchedule.readyAt else { return }
        notificationRefreshTask = Task { @MainActor [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard let self, !Task.isCancelled else { return }
            notificationRefreshTask = nil
            refresh(trigger: .accountNotification)
        }
    }

    /// 自动兑换后必须再核对一次额度, 已有刷新或重连时先记下这次请求
    func refreshAfterCurrent(trigger: LogTrigger) {
        guard isRefreshing || connectionAction != nil else {
            refresh(trigger: trigger)
            return
        }

        pendingForcedRefreshTrigger = trigger
    }

    private func setRefreshing(_ refreshing: Bool) {
        isRefreshing = refreshing
        guard !refreshing else { return }
        // 兑换后的主动复查优先, 没有待处理的复查时才按账户推送的时间安排刷新
        guard let trigger = pendingForcedRefreshTrigger else {
            scheduleNotificationRefresh()
            return
        }

        pendingForcedRefreshTrigger = nil
        pendingRefreshTask?.cancel()
        pendingRefreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else {
                return
            }

            pendingRefreshTask = nil
            refresh(trigger: trigger)
        }
    }

    /// 成功时合并各步结果为一条日志, 失败时附上出错步骤
    private func logRefreshOutcome(
        trigger: LogTrigger,
        trace: CodexFetchTrace,
        elapsed: String
    ) {
        let triggerName = trigger.rawValue
        let state = String(describing: loadState)
        switch loadState {
        case .loaded:
            let connection = trace.connection?.rawValue ?? "-"
            let account = trace.account?.rawValue ?? "-"
            let rateLimits = trace.rateLimits?.rawValue ?? "-"
            let usage = trace.usage?.rawValue ?? "-"
            let resetCredits = trace.resetCredits?.rawValue ?? "-"
            let details = LogFields.joined(
                "trigger=\(triggerName)",
                "state=\(state)",
                "conn=\(connection)",
                "account=\(account)",
                "rateLimits=\(rateLimits)",
                "usage=\(usage)",
                "reset=\(resetCredits)",
                "elapsed=\(elapsed)"
            )
            AppLog.app.notice("额度刷新完成: \(details, privacy: .public)")
        case .notInstalled, .notLoggedIn:
            let details = LogFields.joined(
                "trigger=\(triggerName)",
                "reason=\(state)",
                "elapsed=\(elapsed)"
            )
            AppLog.app.notice("额度刷新已跳过: \(details, privacy: .public)")
        case let .unsupportedVersion(minimum):
            let details = LogFields.joined(
                "trigger=\(triggerName)",
                "reason=unsupportedCodexVersion",
                "minimum=\(minimum)",
                "elapsed=\(elapsed)"
            )
            AppLog.app.error("额度刷新失败: \(details, privacy: .public)")
        case .initializationFailed, .loading:
            let stage = trace.failureStage?.rawValue ?? "-"
            let details = LogFields.joined(
                "trigger=\(triggerName)",
                "stage=\(stage)",
                "state=\(state)",
                "elapsed=\(elapsed)"
            )
            AppLog.app.error("额度刷新失败: \(details, privacy: .public)")
        }
    }

    // MARK: - 连接信息与手动操作

    func refreshCodexConnectionInfo() {
        guard connectionAction == nil else {
            return
        }
        let generation = connectionInfoGeneration
        Task {
            let info = await service.currentConnectionInfo()
            guard generation == connectionInfoGeneration, connectionAction == nil else {
                return
            }
            codexConnectionInfo = info
        }
    }

    func clearConnectionFailure() {
        connectionFailure = nil
        actionAwaitingRefresh = nil
    }

    private func finishConnectionRefresh(error: (any Error)?) {
        guard let action = actionAwaitingRefresh else { return }
        actionAwaitingRefresh = nil
        guard codexConnectionInfo == nil, let error else { return }
        let reason = CodexConnectionFailure.reason(for: error)
        if case let .restart(original, _) = connectionFailure {
            connectionFailure = .restart(original, reconnect: reason)
        } else {
            connectionFailure = .reconnect(reason, afterRestart: action == .restart)
        }
    }

    func performConnectionAction(_ action: ConnectionAction) async {
        guard connectionAction == nil else { return }
        // 确认弹窗打开期间可能已经开始了另一轮刷新
        guard !isRefreshing else {
            if action == .restart {
                clearConnectionFailure()
                connectionFailure = .restart(AppServerStartup.StartupError.busy.localizedDescription)
            }
            return
        }
        clearConnectionFailure()
        connectionAction = action
        do {
            switch action {
            case .reconnect:
                clearConnectionState()
                codexConnectionInfo = try await service.reconnect()
            case .restart:
                try await service.restartDaemon()
                clearConnectionState()
            }
            actionAwaitingRefresh = action
            finishConnectionAction(refreshAccount: true)
        } catch {
            let reason = CodexConnectionFailure.reason(for: error)
            switch action {
            case .reconnect:
                connectionFailure = .reconnect(reason)
                loadState = switch error {
                case let error as AppServerStartup.StartupError where error.isMissingInstallation: .notInstalled
                case let AppServerError.unsupportedVersion(minimum): .unsupportedVersion(minimum: minimum)
                default: .initializationFailed
                }
            case .restart:
                connectionFailure = .restart(reason)
                // 旧服务可能仍然正常, 只接收下一次实际刷新结果, 不额外发起重连
                actionAwaitingRefresh = .restart
            }
            finishConnectionAction(refreshAccount: false)
        }
    }

    private func clearConnectionState() {
        notificationRefreshTask?.cancel()
        notificationRefreshTask = nil
        notificationSchedule = AccountNotificationSchedule()
        codexConnectionInfo = nil
        snapshot = nil
        loadState = .loading
        connectionInfoGeneration &+= 1
    }

    private func finishConnectionAction(refreshAccount: Bool) {
        connectionAction = nil
        let trigger = pendingForcedRefreshTrigger
        pendingForcedRefreshTrigger = nil
        if refreshAccount || trigger != nil {
            refresh(trigger: trigger ?? .manual)
        } else {
            scheduleNotificationRefresh()
        }
    }

    private var autoRefreshDelay: TimeInterval {
        guard let autoRefreshCountdownStartedAt else {
            return autoRefreshIntervalSeconds
        }

        let remaining = refreshIntervalOption.remainingTime(since: autoRefreshCountdownStartedAt, now: Date())
        return max(1, remaining)
    }
}

/// 合并期限从首条通知算起, 后续通知不推迟刷新
nonisolated struct AccountNotificationSchedule {
    private(set) var readyAt: ContinuousClock.Instant?
    private var lastRefreshStartedAt: ContinuousClock.Instant?

    mutating func receive(_ change: AccountChange, at now: ContinuousClock.Instant) {
        let deadline = now.advanced(by: .seconds(1))
        if change == .account {
            readyAt = min(readyAt ?? deadline, deadline)
        } else if readyAt == nil {
            readyAt = max(deadline, lastRefreshStartedAt?.advanced(by: .seconds(10)) ?? deadline)
        }
    }

    mutating func didStartRefresh(at now: ContinuousClock.Instant) {
        readyAt = nil
        lastRefreshStartedAt = now
    }
}
