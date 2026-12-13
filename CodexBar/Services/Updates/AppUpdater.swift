import AppKit
import Combine
import os
import Sparkle

/// 设置窗口和菜单面板共用同一份 Sparkle 更新状态
@MainActor
final class AppUpdater: NSObject, ObservableObject {
    @Published private var settingsCheckMessage: String?
    @Published private var pendingInstallation: (versionLabel: String, install: () -> Void)?
    @Published private(set) var availableUpdateMessage: String?
    @Published private(set) var automaticallyChecksForUpdates = false

    var settingsStatusMessage: String? {
        if let pendingInstallation {
            return String(
                localized: "updater.status.ready-to-install.settings",
                defaultValue: "\(pendingInstallation.versionLabel)"
            )
        }
        return settingsCheckMessage
    }

    var isUpdateReadyToInstall: Bool {
        pendingInstallation != nil
    }

    var canConfigureAutomaticChecks: Bool {
        updaterController != nil
    }

    private var updaterController: SPUStandardUpdaterController?
    private var clearSettingsStatusMessageTask: Task<Void, Never>?
    private var manualCheckTimeoutTask: Task<Void, Never>?

    private var isManualCheckInProgress: Bool {
        manualCheckTimeoutTask != nil
    }

    private static let missingUpdateConfigurationMessage = String(localized: "updater.status.missing-configuration")
    /// Sparkle 启动失败时可能不会回调, 这里也要清除手动检查状态
    /// 否则下次后台检查的结果会显示为手动检查结果
    private static let manualCheckTimeout = Duration.seconds(30)

    init(bundle: Bundle = .main) {
        super.init()

        // 开发环境可能没有配置更新源或公钥, 此时保留设置界面并禁用更新

        guard Self.hasUsableSparkleConfiguration(in: bundle) else {
            return
        }

        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        refreshAutomaticCheckSetting()
    }

    func checkForUpdates() {
        if availableUpdateMessage != nil {
            clearSettingsStatusMessage()
            return
        }

        guard let updaterController else {
            showSettingsStatusMessage(Self.missingUpdateConfigurationMessage)
            return
        }

        guard !updaterController.updater.sessionInProgress else { return }

        AppLog.app.notice("检查更新开始: trigger=\(LogTrigger.manual.rawValue, privacy: .public)")
        beginManualCheck()
        showSettingsStatusMessage(
            String(localized: "updater.status.checking")
        )
        updaterController.updater.checkForUpdateInformation()
    }

    func startUpdate() {
        if let pendingInstallation {
            // 退出被取消后仍可重试, 直到 Sparkle 结束更新会话才释放回调
            pendingInstallation.install()
            return
        }

        guard let updaterController else {
            showSettingsStatusMessage(Self.missingUpdateConfigurationMessage)
            return
        }

        guard updaterController.updater.canCheckForUpdates else { return }

        NSApplication.shared.activate()
        updaterController.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ isEnabled: Bool) {
        guard let updaterController else {
            automaticallyChecksForUpdates = false
            showSettingsStatusMessage(Self.missingUpdateConfigurationMessage)
            return
        }

        AppLog.app.notice("自动检查更新变更: enabled=\(isEnabled ? 1 : 0)")
        updaterController.updater.automaticallyChecksForUpdates = isEnabled
        refreshAutomaticCheckSetting()
    }

    func refreshAutomaticCheckSetting() {
        automaticallyChecksForUpdates = updaterController?.updater.automaticallyChecksForUpdates ?? false
    }

    private func beginManualCheck() {
        manualCheckTimeoutTask?.cancel()
        manualCheckTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: Self.manualCheckTimeout)
            guard !Task.isCancelled, let self else {
                return
            }

            manualCheckTimeoutTask = nil
        }
    }

    /// 手动和自动检查共用 Sparkle 回调, 需要根据当前状态区分来源
    private var checkTrigger: LogTrigger {
        isManualCheckInProgress ? .manual : .auto
    }

    /// 手动检查结束后清除标记, 后台检查就不会在设置窗口显示结果
    private func finishManualCheck() {
        manualCheckTimeoutTask?.cancel()
        manualCheckTimeoutTask = nil
    }

    private func clearSettingsStatusMessage() {
        clearSettingsStatusMessageTask?.cancel()
        clearSettingsStatusMessageTask = nil
        settingsCheckMessage = nil
    }

    private func showSettingsStatusMessage(_ message: String, autoDismissDelay: Duration = .seconds(3)) {
        clearSettingsStatusMessage()
        settingsCheckMessage = message

        clearSettingsStatusMessageTask = Task { [weak self] in
            try? await Task.sleep(for: autoDismissDelay)
            guard !Task.isCancelled else { return }
            self?.settingsCheckMessage = nil
        }
    }

    private static func hasUsableSparkleConfiguration(in bundle: Bundle) -> Bool {
        guard
            let feedURLString = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
            let scheme = URL(string: feedURLString)?.scheme?.lowercased(),
            scheme == "https" || scheme == "http",
            let publicKey = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String else {
            return false
        }

        return !publicKey.isEmpty
    }
}

// MARK: - Sparkle 安装与检查回调

extension AppUpdater: SPUUpdaterDelegate {
    func updater(
        _: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        // 保存已下载更新的安装回调, 用户选择立即安装时无需重新检查
        pendingInstallation = (
            Bundle.displayVersionLabel(version: item.displayVersionString, build: item.versionString),
            immediateInstallHandler
        )
        return true
    }

    func updater(_: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error: Error?) {
        pendingInstallation = nil
        defer { finishManualCheck() }

        guard let error else { return }
        let errorCode = (error as NSError).code
        // 没有更新和稍后授权不作为检查失败处理
        guard errorCode != Int(SUError.noUpdateError.rawValue),
              errorCode != Int(SUError.installationAuthorizeLaterError.rawValue) else { return }

        let details = LogFields.joined(
            "trigger=\(checkTrigger.rawValue)",
            "detail=\(error.localizedDescription)"
        )
        AppLog.app.error("检查更新失败: \(details, privacy: .public)")

        if isManualCheckInProgress {
            showSettingsStatusMessage(
                String(localized: "updater.status.check-failed")
            )
        }
    }

    func updater(_: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        let versionLabel = Bundle.displayVersionLabel(version: version, build: item.versionString)
        let message = String(
            localized: "updater.status.update-available",
            defaultValue: "\(versionLabel)"
        )
        availableUpdateMessage = message
        let trigger = checkTrigger.rawValue
        let details = LogFields.joined(
            "trigger=\(trigger)",
            "result=available",
            "version=\(version)"
        )
        AppLog.app.notice("检查更新完成: \(details, privacy: .public)")

        if isManualCheckInProgress {
            clearSettingsStatusMessage()
        }

        finishManualCheck()
    }

    func updaterDidNotFindUpdate(_: SPUUpdater, error _: Error) {
        availableUpdateMessage = nil
        let trigger = checkTrigger.rawValue
        let details = LogFields.joined(
            "trigger=\(trigger)",
            "result=upToDate"
        )
        AppLog.app.notice("检查更新完成: \(details, privacy: .public)")

        if isManualCheckInProgress {
            showSettingsStatusMessage(
                String(localized: "updater.status.up-to-date"),
                autoDismissDelay: .milliseconds(1000)
            )
        }

        finishManualCheck()
    }
}
