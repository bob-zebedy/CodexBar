import AppKit
import Combine
import os

/// 创建并持有应用级服务和 ViewModel
@MainActor
final class CodexBarLifecycle: NSObject, NSApplicationDelegate {
    private lazy var codexStatusService = CodexStatusService(logStorage: .shared, startup: appServerStartup)
    private let desktopLaunchSettings = CodexDesktopLaunchSettings()
    private lazy var appServerStartup = AppServerStartup(
        onDaemonRestart: { [weak self] phase in self?.activityMonitor.daemonRestartChanged(phase) },
        onFirstReady: desktopLaunchSettings.applySavedPreference
    )
    lazy var viewModel = CodexStatusViewModel(service: codexStatusService, serviceStatusMonitor: serviceStatusMonitor)
    lazy var tuiNotificationSettings = TUINotificationSettings(
        codexStatusService: codexStatusService,
        connectionAvailability: viewModel.$codexConnectionInfo.map { $0 != nil }.eraseToAnyPublisher()
    )
    let protectionSettings = ProtectionSettings()
    lazy var activityMonitor = ActivityMonitor(
        protectionSettings: protectionSettings, logStorage: .shared
    )
    lazy var keepAliveController = KeepAliveController(
        activityMonitor: activityMonitor
    )
    let syncSettings = SyncSettings()
    private lazy var historyViewModel = HistoryViewModel(service: HistoryService(
        syncService: SyncService(onLifecycleEvent: { [weak syncSettings] in
            syncSettings?.receiveSyncLifecycleEvent($0)
        })
    ))
    private lazy var historyWorkScheduler = HistoryWorkScheduler(viewModel: historyViewModel) { [syncSettings] in
        syncSettings.activation()
    }

    let globalHotKeySettings = GlobalHotKeySettings()
    let menuBarIndicatorSettings = MenuBarIndicatorSettings()
    let appearanceSettings = AppearanceSettings()
    let mainPanelSettings = MainPanelSettings()
    let serviceStatusMonitor = CodexServiceStatusMonitor()
    let taskGlowSettings = TaskGlowSettings()
    let notificationSettings = NotificationSettings()
    let autoResetSettings = AutoResetSettings()
    let appUpdater = AppUpdater()

    private var statusItemController: StatusItemController?
    private var appearanceObserver: AnyCancellable?
    private var historyObservers = Set<AnyCancellable>()
    private var windowAppearanceTransition: WindowAppearanceTransition?
    private var taskGlowController: TaskGlowController?
    private var notificationService: NotificationService?
    private var autoResetController: AutoResetController?
    private var startupTask: Task<Void, Never>?
    private var terminationPreparationTask: Task<Void, Never>?
    private var hasPreparedForTermination = false

    // MARK: - 启动服务

    func applicationDidFinishLaunching(_: Notification) {
        AppProcessDiagnostics.install()
        Task { await BridgeHost.shared.restoreAtLaunch() }
        configureAppearance()
        let controller = installStatusItem()
        observeHistoryMaintenance()

        let notificationService = NotificationService(
            settings: notificationSettings,
            statusViewModel: viewModel,
            activityMonitor: activityMonitor
        ) { [weak controller] in
            controller?.openMenuSurfaceFromNotification()
        }
        notificationService.start()
        self.notificationService = notificationService

        let autoResetController = AutoResetController(
            settings: autoResetSettings,
            statusViewModel: viewModel,
            service: codexStatusService,
            notificationService: notificationService,
            keepAliveController: keepAliveController
        )
        autoResetController.start()
        self.autoResetController = autoResetController
        // 低电量保护会解除防睡眠, 通知说明恢复系统睡眠策略的原因
        keepAliveController.onLowBatteryTriggered = { [weak notificationService] percent in
            await notificationService?.notifyLowBatteryProtection(percent: percent) ?? false
        }
        keepAliveController.onKeepAliveLimitTriggered = { [weak notificationService] duration in
            await notificationService?.notifyKeepAliveLimitReached(durationText: duration.title) ?? false
        }
        activityMonitor.onAccountChange = { [weak viewModel] change in
            viewModel?.receiveAccountChange(change)
        }
        activityMonitor.onProtectionTriggered = { [weak notificationService] notice in
            await notificationService?.notifyProtection(notice) ?? false
        }
        activityMonitor.onProtectionInvalidated = { [weak notificationService] taskID, attemptID in
            notificationService?.invalidateProtectionNotification(taskID: taskID, attemptID: attemptID)
        }
        let taskGlowController = TaskGlowController(
            settings: taskGlowSettings,
            activityMonitor: activityMonitor
        )
        taskGlowController.start()
        self.taskGlowController = taskGlowController
        keepAliveController.start()
        let version = Bundle.main.shortVersionString ?? "-"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        AppLog.app.notice("App 已启动: version=\(version, privacy: .public) build=\(build, privacy: .public)")
        startupTask = Task { [weak self, startup = appServerStartup] in
            do {
                try await startup.ensureStarted()
            } catch is CancellationError {
                return
            } catch {
                AppLog.app.error("Codex 后台服务准备失败")
                AppServerLogStore.shared.recordFailure(method: "daemon/start", message: error.localizedDescription)
            }
            guard let self, !Task.isCancelled else { return }
            startupTask = nil
            viewModel.startAutoRefresh()
            activityMonitor.start()
        }
    }

    // MARK: - 菜单与设置窗口

    private func installStatusItem() -> StatusItemController {
        // 在创建闭包时就让 TUI 通知设置订阅连接, 无需等用户打开设置窗口
        let settingsWindowFactory: StatusItemController.SettingsWindowFactory = { [weak self, tuiNotificationSettings] screenProvider in
            self?.makeSettingsWindowController(tuiNotificationSettings: tuiNotificationSettings, screenProvider: screenProvider)
        }
        let controller = StatusItemController(
            viewModel: viewModel,
            historyViewModel: historyViewModel,
            activityMonitor: activityMonitor,
            syncSettings: syncSettings,
            globalHotKeySettings: globalHotKeySettings,
            menuBarIndicatorSettings: menuBarIndicatorSettings,
            appearanceSettings: appearanceSettings,
            mainPanelSettings: mainPanelSettings,
            serviceStatusMonitor: serviceStatusMonitor,
            keepAliveController: keepAliveController,
            appUpdater: appUpdater,
            makeSettingsWindowController: settingsWindowFactory
        )
        controller.install()
        statusItemController = controller
        return controller
    }

    private func makeSettingsWindowController(
        tuiNotificationSettings: TUINotificationSettings,
        screenProvider: @escaping () -> NSScreen?
    ) -> SettingsWindowController {
        SettingsWindowController(
            viewModel: viewModel,
            appUpdater: appUpdater,
            tuiNotificationSettings: tuiNotificationSettings,
            syncSettings: syncSettings,
            globalHotKeySettings: globalHotKeySettings,
            desktopLaunchSettings: desktopLaunchSettings,
            menuBarIndicatorSettings: menuBarIndicatorSettings,
            appearanceSettings: appearanceSettings,
            mainPanelSettings: mainPanelSettings,
            taskGlowSettings: taskGlowSettings,
            notificationSettings: notificationSettings,
            autoResetSettings: autoResetSettings,
            protectionSettings: protectionSettings,
            keepAliveController: keepAliveController,
            screenProvider: screenProvider,
            onSyncChanged: { [weak self] _ in
                self?.historyWorkScheduler.requestSync(trigger: .settings)
            },
            onRebuildHistoryData: { [weak self] dateKeys, completion in
                guard let self else {
                    completion(.failure(CancellationError()))
                    return
                }
                historyWorkScheduler.requestRebuild(for: dateKeys, completion: completion)
            }
        )
    }

    // MARK: - 历史维护与外观订阅

    private func observeHistoryMaintenance() {
        viewModel.$autoRefreshCountdownStartedAt
            .compactMap(\.self)
            .sink { [weak self] _ in
                guard let self else { return }
                syncSettings.refreshAvailabilityIfNeeded()
                historyWorkScheduler.requestMaintenance(trigger: viewModel.lastRefreshTrigger)
            }
            .store(in: &historyObservers)

        syncSettings.$syncAvailability
            .removeDuplicates()
            // 调度器会回读同步设置, 等可用性更新后再判断是否恢复同步
            .receive(on: DispatchQueue.main)
            .sink { [weak self] availability in
                guard let self, availability == syncSettings.syncAvailability else { return }
                historyWorkScheduler.requestSync(trigger: .settings)
            }
            .store(in: &historyObservers)
    }

    private func configureAppearance() {
        NSApplication.shared.appearance = appearanceSettings.theme.appearance
        windowAppearanceTransition = WindowAppearanceTransition { [weak self] in
            self?.mainPanelSettings.areAnimationsEnabled ?? false
        }
        appearanceObserver = appearanceSettings.$theme
            .dropFirst()
            // @Published 先发通知再写入主题, 等新值生效后再截图并刷新 SwiftUI
            .receive(on: RunLoop.main)
            .sink { [weak self] theme in
                guard let self,
                      theme == appearanceSettings.theme else { return }
                // 连续切换时只应用最后一次选择, 即使主题没变也要清除保存的动画起点
                let origin = appearanceSettings.takeTransitionOrigin()
                guard NSApplication.shared.appearance?.name != theme.appearance?.name else { return }
                windowAppearanceTransition?.performChange(from: origin) {
                    NSApplication.shared.appearance = theme.appearance
                    statusItemController?.applyAppearance(theme.appearance)
                }
            }
    }

    // MARK: - 退出与取消退出

    func applicationWillTerminate(_: Notification) {
        AppLog.app.notice("App 即将退出: reason=userQuit")
        windowAppearanceTransition?.stop()
        startupTask?.cancel()
        startupTask = nil
        terminationPreparationTask?.cancel()
        terminationPreparationTask = nil
        AppProcessDiagnostics.recordCleanExit()
        statusItemController?.uninstall()
        historyObservers.removeAll()
        historyWorkScheduler.cancel()
        autoResetController?.stop()
        keepAliveController.stop()
        taskGlowController?.stop()
        activityMonitor.stop()
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        if hasPreparedForTermination {
            return .terminateNow
        }
        if terminationPreparationTask != nil {
            return .terminateLater
        }

        terminationPreparationTask = Task { @MainActor [weak self] in
            guard let self else {
                NSApplication.shared.reply(toApplicationShouldTerminate: false)
                return
            }
            await desktopLaunchSettings.prepareForTermination()
            await startupTask?.value
            autoResetController?.prepareForTermination()
            let activitySaved = await activityMonitor.prepareForTermination()
            if !activitySaved {
                AppLog.app.error("退出 App 前数据保存失败")
            }
            // 即使活动数据未能写盘, 仍要清理唤醒计划和防睡眠租约
            let success = await keepAliveController.prepareForTermination()
            guard !Task.isCancelled else {
                return
            }
            if success {
                await BridgeHost.shared.stop()
                do { try await AppServerLogStore.shared.close() } catch {
                    AppLog.app.error("退出 App 前日志写入失败")
                }
            } else {
                desktopLaunchSettings.resumeAfterTerminationCancellation()
                await activityMonitor.resumeAfterTerminationCancellation()
                autoResetController?.resumeAfterTerminationCancellation()
            }
            terminationPreparationTask = nil
            hasPreparedForTermination = success
            NSApplication.shared.reply(toApplicationShouldTerminate: success)
        }
        return .terminateLater
    }

    func openSettingsFromCommand() {
        statusItemController?.openSettingsFromCommand()
    }
}
