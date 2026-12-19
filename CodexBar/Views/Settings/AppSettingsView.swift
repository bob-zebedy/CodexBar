import AppKit
import ServiceManagement
import SwiftUI

/// 设置窗口根视图, 按通用, 高级和关于分页汇总设置与版本信息
struct AppSettingsView: View {
    static let preferredContentWidth: CGFloat = 470

    @EnvironmentObject private var statusViewModel: CodexStatusViewModel
    @EnvironmentObject private var appUpdater: AppUpdater
    @EnvironmentObject private var animationState: SettingsWindowAnimationState
    @Environment(\.locale) private var locale
    @StateObject private var loginItemSettings = LoginItemSettings()
    @StateObject private var codexVersions = CodexVersionViewModel()
    @ObservedObject var syncSettings: SyncSettings
    @ObservedObject var globalHotKeySettings: GlobalHotKeySettings
    @ObservedObject var desktopLaunchSettings: CodexDesktopLaunchSettings
    let menuBarIndicatorSettings: MenuBarIndicatorSettings
    @ObservedObject var appearanceSettings: AppearanceSettings
    let mainPanelSettings: MainPanelSettings
    let taskGlowSettings: TaskGlowSettings
    @ObservedObject var notificationSettings: NotificationSettings
    @ObservedObject var autoResetSettings: AutoResetSettings
    @ObservedObject var keepAliveController: KeepAliveController
    let onSyncChanged: (Bool) -> Void
    let onRebuildHistoryData: HistoryWorkScheduler.RebuildHandler
    let onOptionsAction: (SettingsOptionsPanelAction) -> Void
    let onOpenBridge: () -> Void
    let onOpenSourceLicenses: () -> Void
    let onContentHeightChanged: (CGFloat) -> Void
    @State private var selectedTab = SettingsTab.general
    @State private var isTabContentSettled = true
    @State private var notificationAnchorProvider = ScreenFrameProvider()
    @State private var autoResetAnchorProvider = ScreenFrameProvider()
    @State private var keepAliveAnchorProvider = ScreenFrameProvider()
    @State private var themeAnchorProvider = ScreenFrameProvider()
    @State private var rebuildableDates = [String]()
    @State private var selectedRebuildRange: RebuildDateRange?
    @State private var isRebuildingHistoryData = false
    @State private var rebuildResult: RebuildResult?
    @State private var restartFailure: String?
    @State private var confirmation = DestructiveConfirmationPresenter()

    var body: some View {
        VStack(spacing: 0) {
            settingsTabBar
                .padding(.top, Metrics.padding)
                .padding(.bottom, Metrics.tabContentSpacing)

            ScrollView(.vertical) {
                selectedSettingsPage
                    .frame(maxWidth: .infinity, alignment: .top)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: SettingsPageHeightPreferenceKey.self,
                                value: proxy.size.height
                            )
                        }
                    }
                    .padding(.horizontal, Metrics.padding)
                    .padding(.bottom, Metrics.padding)
            }
            .id(selectedTab)
            .scrollIndicators(.automatic)
            .scaleEffect(
                isTabContentSettled ? 1 : Metrics.tabContentInitialScale,
                anchor: .top
            )
            .offset(y: isTabContentSettled ? 0 : Metrics.tabContentInitialOffset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .font(SettingsRowMetrics.bodyFont)
        .frame(width: Self.preferredContentWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .liquidGlassSurface(
            cornerRadii: RectangleCornerRadii(
                topLeading: 0,
                bottomLeading: Metrics.surfaceCornerRadius,
                bottomTrailing: Metrics.surfaceCornerRadius,
                topTrailing: 0
            ),
            isOuterSurface: true
        )
        .contentAnimations(settings: mainPanelSettings, isVisible: animationState.allowsAnimations)
        .onAppear {
            loginItemSettings.refresh()
            appUpdater.refreshAutomaticCheckSetting()
            refreshStatusRows()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItemSettings.refresh()
            syncSettings.refresh()
            menuBarIndicatorSettings.refresh()
            appearanceSettings.refresh()
            mainPanelSettings.refresh()
            taskGlowSettings.refresh()
            autoResetSettings.refresh()
            refreshStatusRows()
        }
        .onReceive(NotificationCenter.default.publisher(for: .settingsWindowDidOpen)) { _ in
            loginItemSettings.refresh()
            selectedRebuildRange = nil
            confirmation.dismiss()
            rebuildResult = nil
            restartFailure = nil
        }
        .onChange(of: selectedTab) { _, _ in
            onOptionsAction(.closeAll)
        }
        .task(id: selectedTab) {
            guard !isTabContentSettled else {
                return
            }

            await Task.yield()
            guard !Task.isCancelled else {
                return
            }

            withAnimation(Metrics.tabContentTransition) {
                isTabContentSettled = true
            }
        }
        .onPreferenceChange(SettingsPageHeightPreferenceKey.self) { pageHeight in
            guard pageHeight.isFinite, pageHeight > 0 else {
                return
            }

            onContentHeightChanged(pageHeight + Metrics.windowChromeHeight)
        }
        .destructiveConfirmation(confirmation)
        .alert(
            rebuildResult?.title ?? LocalizedStringResource("history.rebuild.result.completed"),
            isPresented: Binding(
                get: { rebuildResult != nil },
                set: {
                    if !$0 {
                        rebuildResult = nil
                    }
                }
            ),
            presenting: rebuildResult
        ) { _ in
            Button("common.action.close", role: .cancel) {}
        } message: { result in
            Text(verbatim: result.message)
        }
    }
}

private extension AppSettingsView {
    enum Metrics {
        static let padding: CGFloat = 12
        static let sectionSpacing: CGFloat = 18
        static let rowSpacing: CGFloat = 14
        static let panelPadding: CGFloat = 12
        static let githubIconSize: CGFloat = 16
        static let surfaceCornerRadius: CGFloat = 16
        static let panelCornerRadius: CGFloat = 10
        static let tabBarWidth = AppSettingsView.preferredContentWidth - padding * 2
        static let tabBarHeight: CGFloat = 38
        static let tabBarPadding: CGFloat = 4
        static let tabSpacing: CGFloat = 4
        static let tabCornerRadius: CGFloat = 6
        static let tabVerticalPadding: CGFloat = 7
        static let tabContentSpacing = padding
        static let windowChromeHeight = padding * 2 + tabBarHeight + tabContentSpacing
        static let syncStatusRowHeight: CGFloat = 16
        static let syncStatusValueWidth: CGFloat = 160
        static let tabContentInitialScale = 0.975
        static let tabContentInitialOffset: CGFloat = 8
        static let tabContentTransition = Animation.spring(
            response: 0.32,
            dampingFraction: 0.74,
            blendDuration: 0.08
        )
        static let statusAnimation = Animation.codexStatus
    }

    static let releaseNotesURL: URL = {
        var components = URLComponents(string: "https://codexbar.zabrian.app/changelog")!
        let language = Bundle.main.preferredLocalizations.first == "zh-Hans" ? "zh-CN" : "en-US"
        components.queryItems = [URLQueryItem(name: "lang", value: language)]
        components.fragment = Bundle.main.shortVersionString
        return components.url!
    }()

    static let githubProjectURL = URL(string: "https://github.com/bob-zebedy/CodexBar")!

    // MARK: - 设置分页与布局

    var settingsTabBar: some View {
        HStack(spacing: Metrics.tabSpacing) {
            ForEach(SettingsTab.allCases) { tab in
                let isSelected = selectedTab == tab
                let shape = RoundedRectangle(cornerRadius: Metrics.tabCornerRadius, style: .continuous)

                Button {
                    selectSettingsTab(tab)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.icon)
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

                        Text(tab.title)
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    }
                    .font(SettingsRowMetrics.tabFont)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Metrics.tabVerticalPadding)
                    .contentShape(shape)
                    .background {
                        if isSelected {
                            shape
                                .fill(Color.clear)
                                .liquidGlassBadge(tint: Color.accentColor, in: shape, showsTopHighlight: false)
                        }
                    }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(Metrics.tabBarPadding)
        .frame(width: Metrics.tabBarWidth, height: Metrics.tabBarHeight)
        .liquidGlassSurface(cornerRadius: Metrics.panelCornerRadius)
    }

    func selectSettingsTab(_ tab: SettingsTab) {
        guard selectedTab != tab else {
            return
        }

        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isTabContentSettled = false
            selectedTab = tab
        }
    }

    @ViewBuilder
    var selectedSettingsPage: some View {
        switch selectedTab {
        case .general:
            generalSettingsPage
        case .advanced:
            advancedSettingsPage
        case .about:
            aboutSettingsPage
        }
    }

    var generalSettingsPage: some View {
        VStack(alignment: .leading, spacing: Metrics.rowSpacing) {
            mainPanelLayoutRow
            LiquidGlassDivider()
            notificationRow
            LiquidGlassDivider()
            themeRow
            LiquidGlassDivider()
            MainPanelAnimationsSettingsRow(settings: mainPanelSettings)
            LiquidGlassDivider()
            launchAtLoginRow
            LiquidGlassDivider()
            automaticUpdateCheckRow
            LiquidGlassDivider()
            menuBarIndicatorRow
            LiquidGlassDivider()
            hotKeyRow
        }
        .padding(Metrics.panelPadding)
        .liquidGlassSurface(cornerRadius: Metrics.panelCornerRadius)
    }

    var advancedSettingsPage: some View {
        VStack(alignment: .leading, spacing: Metrics.rowSpacing) {
            TaskGlowSettingsRow(
                settings: taskGlowSettings,
                onOptionsAction: onOptionsAction
            )
            LiquidGlassDivider()
            autoResetRow
            LiquidGlassDivider()
            keepAliveRow
            LiquidGlassDivider()
            BridgeSettingsRow(open: onOpenBridge)
            LiquidGlassDivider()
            if desktopLaunchSettings.isInstalled {
                desktopDaemonRow
                LiquidGlassDivider()
            }
            syncRow
            LiquidGlassDivider()
            refreshIntervalRow
            LiquidGlassDivider()
            rebuildHistoryDataRow
        }
        .padding(Metrics.panelPadding)
        .liquidGlassSurface(cornerRadius: Metrics.panelCornerRadius)
        .onAppear { desktopLaunchSettings.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .settingsWindowDidOpen)) { _ in
            desktopLaunchSettings.refresh()
        }
    }

    var desktopDaemonRow: some View {
        SettingsRowWithCaption(desktopDaemonCaption) {
            SettingsToggleRow(
                icon: "server.rack",
                title: "settings.codex.desktop-daemon.title",
                help: "settings.codex.desktop-daemon.help",
                isOn: Binding(
                    get: { desktopLaunchSettings.isEnabled },
                    set: desktopLaunchSettings.setEnabled
                )
            ) {
                if desktopLaunchSettings.isUpdating {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
        } caption: { settingsStatusCaptionRow($0, isCurrent: $1) }
            .allowsHitTesting(!desktopLaunchSettings.isUpdating)
    }

    var desktopDaemonCaption: SettingsStatusCaption? {
        let restoreAction = SettingsStatusCaption.Action.restoreDesktopDaemon(enabled: desktopLaunchSettings.isEnabled)
        if desktopLaunchSettings.updateFailed {
            return SettingsStatusCaption(
                message: String(localized: "settings.codex.desktop-daemon.error"),
                isError: true,
                action: desktopLaunchSettings.canRestore ? restoreAction : nil
            )
        }
        guard desktopLaunchSettings.hasMismatch else { return nil }
        return SettingsStatusCaption(message: String(localized: "settings.codex.desktop-daemon.mismatch"), action: restoreAction)
    }

    var aboutSettingsPage: some View {
        VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
            VStack(alignment: .leading, spacing: Metrics.rowSpacing) {
                codexVersionSection
                LiquidGlassDivider()
                PowerHelperInstallationStatusRow(status: keepAliveController.powerHelperInstallationStatus)
                LiquidGlassDivider()
                versionRow
                LiquidGlassDivider()
                releaseNotesRow
                LiquidGlassDivider()
                githubProjectRow
                LiquidGlassDivider()
                openSourceLicensesRow
            }
            .padding(Metrics.panelPadding)
            .liquidGlassSurface(cornerRadius: Metrics.panelCornerRadius)

            HStack(alignment: .center, spacing: 12) {
                quitButton
                Spacer()
                checkUpdateButton
            }
            .padding(Metrics.panelPadding)
            .liquidGlassSurface(cornerRadius: Metrics.panelCornerRadius)
        }
    }

    // MARK: - 通用设置

    var themeRow: some View {
        HStack(spacing: SettingsRowMetrics.spacing) {
            Image(systemName: "circle.lefthalf.filled")
                .frame(width: SettingsRowMetrics.iconWidth)
                .foregroundStyle(.tint)
            SettingsHelpLabel(title: "settings.appearance.theme.title", help: "settings.appearance.theme.title.help")
            Spacer()
            SettingsOptionsPicker(
                title: "settings.appearance.theme.title",
                selection: Binding(
                    get: { appearanceSettings.theme },
                    set: { theme in
                        let origin = themeAnchorProvider.currentScreenFrame().map {
                            AppearanceSettings.TransitionOrigin(
                                screenPoint: CGPoint(x: $0.midX, y: $0.midY),
                                window: themeAnchorProvider.window
                            )
                        }
                        appearanceSettings.setTheme(theme, from: origin)
                    }
                ),
                options: AppearanceSettings.Theme.allCases,
                label: { $0.title }
            )
            .background {
                ScreenFrameReader(provider: themeAnchorProvider)
            }
        }
    }

    var launchAtLoginRow: some View {
        SettingsRowWithCaption(launchAtLoginCaption) {
            SettingsToggleRow(
                icon: "power",
                title: "settings.general.launch-at-login",
                help: "settings.general.launch-at-login.help",
                isOn: Binding(
                    get: { loginItemSettings.isEnabled },
                    set: { loginItemSettings.setEnabled($0) }
                )
            )
        } caption: { settingsStatusCaptionRow($0, isCurrent: $1) }
    }

    var launchAtLoginCaption: SettingsStatusCaption? {
        if loginItemSettings.requiresApproval {
            return SettingsStatusCaption(
                message: String(localized: "settings.general.launch-at-login-authorization-required"),
                action: .openSystemSettings
            )
        }
        return loginItemSettings.errorMessage.map { SettingsStatusCaption(message: $0, isError: true) }
    }

    var automaticUpdateCheckRow: some View {
        SettingsToggleRow(
            icon: "arrow.triangle.2.circlepath",
            title: "settings.general.automatic-update-checks",
            help: "settings.general.automatic-update-checks.help",
            isOn: Binding(
                get: { appUpdater.automaticallyChecksForUpdates },
                set: { appUpdater.setAutomaticallyChecksForUpdates($0) }
            ),
            isEnabled: appUpdater.canConfigureAutomaticChecks
        )
    }

    var hotKeyRow: some View {
        HotKeyRecorderRow(settings: globalHotKeySettings)
    }

    var menuBarIndicatorRow: some View {
        MenuBarIndicatorSettingsRow(settings: menuBarIndicatorSettings, onOptionsAction: onOptionsAction)
    }

    var mainPanelLayoutRow: some View {
        MainPanelLayoutSettingsRow(onOptionsAction: onOptionsAction)
    }

    // MARK: - 高级设置

    var refreshIntervalRow: some View {
        HStack(spacing: SettingsRowMetrics.spacing) {
            Image(systemName: "timer")
                .frame(width: SettingsRowMetrics.iconWidth)
                .foregroundStyle(.tint)
            SettingsHelpLabel(title: "settings.data-update.interval.title", help: "settings.data-update.interval.title.help")
            Spacer()
            SettingsOptionsPicker(
                title: "settings.data-update.interval.title",
                selection: Binding(
                    get: { statusViewModel.refreshIntervalOption },
                    set: { statusViewModel.setRefreshIntervalOption($0) }
                ),
                options: CodexStatusRefreshInterval.allCases,
                label: { $0.title }
            )
        }
        .frame(minHeight: SettingsRowMetrics.optionsButtonSize)
    }

    var autoResetRow: some View {
        let isEnabled = autoResetSettings.isEnabled
        let canShowOptions = isEnabled && keepAliveController.powerHelperRegistrationStatus == .enabled
        let caption = autoResetCaption
        let remainingQuotaThresholdText = CodexPercentageFormat.string(from: 80, locale: locale)

        return SettingsRowWithCaption(caption) {
            SettingsToggleRow(
                icon: "arrow.counterclockwise.circle",
                title: "settings.auto-reset.title",
                help: .init("settings.auto-reset.title.help", defaultValue: "\(remainingQuotaThresholdText)"),
                isOn: Binding(
                    get: { autoResetSettings.isEnabled },
                    set: { enabled in
                        if enabled {
                            requestPowerHelperConfirmation(
                                title: String(localized: "auto-reset.confirmation.title"),
                                details: String(localized: "auto-reset.confirmation.message")
                            ) {
                                autoResetSettings.setEnabled(true)
                            }
                        } else {
                            autoResetSettings.setEnabled(false)
                        }
                    }
                )
            ) {
                SettingsOptionsButton(
                    panel: .autoReset,
                    isAvailable: canShowOptions,
                    anchorProvider: autoResetAnchorProvider,
                    onOptionsAction: onOptionsAction
                )
            }
        } caption: { settingsStatusCaptionRow($0, isCurrent: $1) }
            .background {
                ScreenFrameReader(provider: autoResetAnchorProvider)
            }
            .animation(Metrics.statusAnimation, value: caption)
            .animation(Metrics.statusAnimation, value: isEnabled)
    }

    var autoResetCaption: SettingsStatusCaption? {
        guard autoResetSettings.isEnabled else {
            return nil
        }
        if let caption = powerHelperInstallationCaption {
            return caption
        }
        guard let errorMessage = keepAliveController.powerHelperRegistrationErrorMessage
            ?? keepAliveController.autoResetWakeScheduleErrorMessage else {
            return nil
        }
        return SettingsStatusCaption(message: errorMessage, isError: true)
    }

    var powerHelperInstallationCaption: SettingsStatusCaption? {
        switch keepAliveController.powerHelperInstallationStatus {
        case .requiresApproval:
            SettingsStatusCaption(
                message: String(localized: "power-helper.status.authorization-required"),
                action: .openSystemSettings
            )
        case .notInstalled:
            SettingsStatusCaption(
                message: String(localized: "power-helper.status.not-registered")
            )
        case let .unavailable(message):
            SettingsStatusCaption(message: message, isError: true)
        case .authorized:
            nil
        }
    }

    // MARK: - 防睡眠

    var keepAliveRow: some View {
        let caption = keepAliveCaption

        return SettingsRowWithCaption(caption) {
            SettingsToggleRow(
                icon: "moon.zzz",
                title: "settings.keep-alive.title",
                help: "settings.keep-alive.title.help",
                isOn: Binding(
                    get: { keepAliveController.isEnabled },
                    set: { enabled in
                        if enabled {
                            requestPowerHelperConfirmation(
                                title: String(localized: "keep-alive.confirmation.title"),
                                details: String(localized: "keep-alive.confirmation.message")
                            ) {
                                keepAliveController.setEnabled(true)
                            }
                        } else {
                            keepAliveController.setEnabled(false)
                        }
                    }
                )
            ) {
                SettingsOptionsButton(
                    panel: .keepAlive,
                    isAvailable: canShowKeepAliveOptions,
                    anchorProvider: keepAliveAnchorProvider,
                    onOptionsAction: onOptionsAction
                )
            }
        } caption: { settingsStatusCaptionRow($0, isCurrent: $1) }
            .background {
                ScreenFrameReader(provider: keepAliveAnchorProvider)
            }
            .animation(Metrics.statusAnimation, value: caption)
            .animation(Metrics.statusAnimation, value: keepAliveController.isEnabled)
    }

    func requestPowerHelperConfirmation(title: String, details: String, onConfirm: @escaping () -> Void) {
        let message = switch keepAliveController.powerHelperRegistrationStatus {
        case .notRegistered, .notFound:
            "\(String(localized: "power-helper.status.install-and-authorize"))\n\(details)"
        case .requiresApproval:
            "\(String(localized: "power-helper.status.installed-needs-authorization"))\n\(details)"
        case .enabled:
            details
        }
        confirmation.present(
            title: title,
            message: message,
            actionTitle: String(localized: "common.action.enable"),
            onConfirm: onConfirm
        )
    }

    func settingsStatusCaptionRow(_ caption: SettingsStatusCaption, isCurrent: Bool) -> some View {
        SettingsIndentedRow {
            Text(caption.message)
                .font(SettingsRowMetrics.captionFont)
                .foregroundStyle(caption.isError ? Color.red : Color.codexSecondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
                .numericTransition(value: caption.message)

            Spacer(minLength: 8)

            if let action = caption.action {
                Button(action.title) {
                    // 提示收起时按钮仍然可见, 此时按键不应触发旧操作
                    guard isCurrent else { return }
                    switch action {
                    case .openSystemSettings: SMAppService.openSystemSettingsLoginItems()
                    case .openNotificationSettings: notificationSettings.openSystemNotificationSettings()
                    case .restoreDesktopDaemon: desktopLaunchSettings.restore()
                    }
                }
                .controlSize(.small)
                .font(SettingsRowMetrics.controlFont)
                .fixedSize()
                .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
        }
    }

    /// 选项入口沿用控制器的判定, 避免两处对防睡眠条件的解释不一致
    var canShowKeepAliveOptions: Bool {
        keepAliveController.canShowOptions
    }

    /// 防睡眠正常生效时由主面板的太阳图标提示, 设置页无需再占一行
    var keepAliveCaption: SettingsStatusCaption? {
        guard keepAliveController.isEnabled else {
            return nil
        }
        if let caption = powerHelperInstallationCaption {
            return caption
        }
        if let errorMessage = keepAliveController.errorMessage {
            return SettingsStatusCaption(message: errorMessage, isError: true)
        }

        if keepAliveController.isActivelyPreventingSleep,
           keepAliveController.sleepPreventionSource == .external {
            return SettingsStatusCaption(
                message: String(localized: "keep-alive.status.disabled-by-other-source")
            )
        }

        // 只有低电量确实阻止了防睡眠才提示, 无任务时即使电量低也不显示
        // 电量回升到解除门槛前保护仍有效, 提示里不写触发时的电量
        if keepAliveController.isLowBatteryBlocking {
            return SettingsStatusCaption(message: String(localized: "keep-alive.status.low-battery"))
        }

        guard keepAliveController.hasReachedMaximumDuration else {
            return nil
        }
        let duration = keepAliveController.maximumDuration.title
        return SettingsStatusCaption(
            message: String(localized: "keep-alive.status.duration-limit-reached", defaultValue: "\(duration)")
        )
    }

    var syncRow: some View {
        SettingsRowWithCaption(syncCaption) {
            SettingsToggleRow(
                icon: "icloud",
                title: "settings.sync.title",
                help: "settings.sync.title.help",
                isOn: Binding(
                    get: { syncSettings.isEffectivelyActive },
                    set: { enabled in
                        guard syncSettings.setEnabled(enabled) else {
                            return
                        }
                        onSyncChanged(enabled)
                    }
                ),
                isEnabled: syncSettings.isSyncAvailable
            )
        } caption: { displayed, _ in
            switch displayed {
            case let .unavailable(message):
                SettingsCaptionMessageRow(message: message)
                    .frame(minHeight: Metrics.syncStatusRowHeight)
            case .syncing, .lastSync:
                SettingsIndentedRow {
                    Text("sync.status.last-sync")
                        .font(SettingsRowMetrics.captionFont)
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 8)

                    ZStack(alignment: .trailing) {
                        if case let .lastSync(lastSyncText) = displayed {
                            Text(lastSyncText)
                                .font(SettingsRowMetrics.captionFont.monospacedDigit())
                                .foregroundStyle(Color.codexSecondaryLabel)
                                .numericTransition(value: lastSyncText)
                                .lineLimit(1)
                                .transition(.opacity)
                        } else {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(
                                    width: Metrics.syncStatusRowHeight,
                                    height: Metrics.syncStatusRowHeight
                                )
                                .help("sync.status.syncing")
                                .transition(.opacity)
                        }
                    }
                    .frame(
                        width: Metrics.syncStatusValueWidth,
                        height: Metrics.syncStatusRowHeight,
                        alignment: .trailing
                    )
                    .animation(Metrics.statusAnimation, value: displayed == .syncing)
                }
                .frame(height: Metrics.syncStatusRowHeight)
            }
        }
    }

    var syncCaption: SyncCaption? {
        if let message = syncSettings.unavailableMessage {
            return .unavailable(message)
        }
        guard syncSettings.isEffectivelyActive else { return nil }
        if syncSettings.isSyncing {
            return .syncing
        }
        return syncSettings.lastUploadAtText.map(SyncCaption.lastSync)
    }

    // MARK: - 数据重建

    var rebuildHistoryDataRow: some View {
        HStack(spacing: SettingsRowMetrics.spacing) {
            Image(systemName: "arrow.clockwise.circle")
                .frame(width: SettingsRowMetrics.iconWidth)
                .foregroundStyle(.tint)

            SettingsHelpLabel(title: "history.rebuild.title", help: "history.rebuild.title.help")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 4)

            RebuildDatePicker(
                selection: $selectedRebuildRange,
                dataDateKeys: Set(rebuildableDates),
                isEnabled: !isRebuildingHistoryData
            )
            .frame(
                width: RebuildLayoutMetrics.pickerWidth,
                height: RebuildLayoutMetrics.controlHeight,
                alignment: .leading
            )

            if isRebuildingHistoryData {
                ProgressView()
                    .controlSize(.small)
                    .frame(minWidth: RebuildLayoutMetrics.actionMinimumWidth)
            } else {
                Button("history.rebuild.action", action: requestHistoryRebuild)
                    .controlSize(.small)
                    .font(SettingsRowMetrics.controlFont)
                    .frame(minWidth: RebuildLayoutMetrics.actionMinimumWidth)
                    .disabled(selectedRebuildDateKeys.isEmpty)
            }
        }
        .frame(height: RebuildLayoutMetrics.controlHeight)
    }

    var selectedRebuildDateKeys: [String] {
        guard let selectedRebuildRange, selectedRebuildRange.isComplete else {
            return []
        }
        return selectedRebuildRange.dateKeys
    }

    func refreshRebuildableDates() {
        Task {
            rebuildableDates = await HistoryStorage.rebuildableEventDateKeys()
        }
    }

    /// App 激活和设置窗口打开时已刷新防睡眠状态
    /// 这里再刷新会重复读取电源, 查询 Power Helper 注册状态并计算文件哈希
    func refreshStatusRows() {
        refreshCodexVersionSection()
        refreshRebuildableDates()
    }

    func requestHistoryRebuild() {
        let dateKeys = selectedRebuildDateKeys
        guard let range = selectedRebuildRange, !dateKeys.isEmpty else { return }
        confirmation.present(
            title: String(localized: "history.rebuild.confirmation.title", defaultValue: "\(dateKeys.count, specifier: "%lld")"),
            message: String(localized: "history.rebuild.confirmation.message", defaultValue: "\(range.displayText)"),
            actionTitle: String(localized: "history.rebuild.action")
        ) {
            rebuildHistoryData(for: dateKeys)
        }
    }

    func rebuildHistoryData(for dateKeys: [String]) {
        guard !dateKeys.isEmpty, !isRebuildingHistoryData else {
            return
        }

        isRebuildingHistoryData = true
        rebuildResult = nil
        onRebuildHistoryData(dateKeys) { result in
            isRebuildingHistoryData = false
            refreshRebuildableDates()

            switch result {
            case let .success(summary):
                rebuildResult = RebuildResult(
                    message: Self.rebuildSuccessMessage(for: summary),
                    isError: false
                )
            case let .failure(error):
                // 后来的重建请求取代了本次请求, 无需报告失败
                guard !(error is CancellationError) else {
                    rebuildResult = nil
                    return
                }

                rebuildResult = RebuildResult(
                    message: error.localizedDescription,
                    isError: true
                )
            }
        }
    }

    static let rebuildFailedDateListLimit = 3

    /// 未完成的日期只列前几个, 避免长范围重建时结果过长
    static func rebuildSuccessMessage(
        for summary: HistoryDataRebuildSummary
    ) -> String {
        var message = String(
            localized: "history.rebuild.summary.completed",
            defaultValue: "\(summary.rebuiltDateCount, specifier: "%lld")\(summary.eventCount, specifier: "%lld")"
        )
        message += String(localized: "history.rebuild.summary.token-usage-record-count", defaultValue: "\(summary.tokenUsageEventCount, specifier: "%lld")")
        if summary.didFailTokenUsageRebuild {
            message += String(localized: "history.rebuild.summary.token-usage-history-incomplete")
        }

        let retryDates = summary.failedDateKeys
        if !retryDates.isEmpty {
            let listed = retryDates.prefix(rebuildFailedDateListLimit)
            var dates = listed.joined(separator: ", ")
            if retryDates.count > listed.count {
                dates += String(localized: "history.rebuild.summary.additional-dates")
            }
            message += String(localized: "history.rebuild.summary.incomplete-dates", defaultValue: "\(retryDates.count, specifier: "%lld")\(dates)")
            message += String(localized: "history.rebuild.summary.retry-later")
        }

        if summary.isSyncPending {
            message += String(localized: "history.rebuild.summary.cloud-replacement-pending")
        }

        return message
    }

    // MARK: - 通知

    /// 主开关行保留在设置窗口内, 子选项在右侧子面板中展开
    var notificationRow: some View {
        let caption = notificationSettings.authorizationMessage.map {
            SettingsStatusCaption(message: $0, action: notificationSettings.needsAuthorization ? .openNotificationSettings : nil)
        }
        return SettingsRowWithCaption(caption) {
            SettingsToggleRow(
                icon: "bell.badge",
                title: "settings.notifications.system.title",
                help: "settings.notifications.system.title.help",
                isOn: Binding(
                    get: { notificationSettings.isEnabled },
                    set: { notificationSettings.setEnabled($0) }
                )
            ) {
                SettingsOptionsButton(
                    panel: .notification,
                    isAvailable: notificationSettings.canShowOptions,
                    anchorProvider: notificationAnchorProvider,
                    onOptionsAction: onOptionsAction
                )
            }
        } caption: { settingsStatusCaptionRow($0, isCurrent: $1) }
            .background {
                ScreenFrameReader(provider: notificationAnchorProvider)
            }
    }

    // MARK: - 关于页

    var versionRow: some View {
        let status = versionStatus

        return HStack(spacing: SettingsRowMetrics.spacing) {
            Image(systemName: "info.circle")
                .frame(width: SettingsRowMetrics.iconWidth)
                .foregroundStyle(.tint)

            Text("settings.about.version")

            Spacer()

            Text(status.text)
                .font(status.isVersionLabel ? SettingsRowMetrics.bodyFont.monospacedDigit() : SettingsRowMetrics.bodyFont)
                .foregroundStyle(Color.codexSecondaryLabel)
                .lineLimit(1)
                .numericTransition(value: status.text)

            if appUpdater.availableUpdateMessage != nil {
                Button {
                    appUpdater.startUpdate()
                } label: {
                    Image(systemName: appUpdater.isUpdateReadyToInstall ? "square.and.arrow.down" : "arrow.down.circle.fill")
                        .imageScale(.large)
                }
                .controlSize(.small)
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .help("updater.action.install")
                .transition(.opacity)
            }
        }
        .animation(Metrics.statusAnimation, value: appUpdater.availableUpdateMessage != nil)
    }

    /// 版本行优先显示更新状态, 没有动态消息时回退到当前版本号
    var versionStatus: (text: String, isVersionLabel: Bool) {
        if let message = appUpdater.settingsStatusMessage ?? appUpdater.availableUpdateMessage {
            return (message, false)
        }
        return (Bundle.main.displayVersionLabel, true)
    }

    var codexVersionSection: some View {
        CodexVersionSection(
            snapshot: codexVersions.snapshot,
            connectionInfo: statusViewModel.codexConnectionInfo,
            connectionAction: statusViewModel.connectionAction,
            isRefreshing: statusViewModel.isRefreshing || codexVersions.isRefreshing,
            restartFailure: restartFailure,
            onReconnect: { performConnectionAction(statusViewModel.reconnectCodex) },
            onRestart: requestDaemonRestart
        )
    }

    func requestDaemonRestart() {
        confirmation.present(
            title: String(localized: "settings.codex.restart.confirmation.title"),
            message: String(localized: "settings.codex.restart.confirmation.message"),
            actionTitle: String(localized: "settings.codex.restart.action")
        ) {
            performConnectionAction(statusViewModel.restartDaemon)
        }
    }

    func performConnectionAction(_ action: @escaping @MainActor () async throws -> Void) {
        restartFailure = nil
        Task {
            do {
                try await action()
            } catch {
                restartFailure = error.localizedDescription
            }
            codexVersions.refresh(force: true)
        }
    }

    var releaseNotesRow: some View {
        externalLinkRow(title: "settings.about.release-notes", icon: Image(systemName: "text.document"), destination: Self.releaseNotesURL)
    }

    var githubProjectRow: some View {
        externalLinkRow(
            title: "settings.about.github-project",
            icon: Image("GitHub")
                .resizable()
                .scaledToFit()
                .frame(width: Metrics.githubIconSize, height: Metrics.githubIconSize),
            destination: Self.githubProjectURL
        )
    }

    var openSourceLicensesRow: some View {
        Button(action: onOpenSourceLicenses) {
            HStack(spacing: SettingsRowMetrics.spacing) {
                Image(systemName: "scroll")
                    .frame(width: SettingsRowMetrics.iconWidth)
                    .foregroundStyle(.tint)

                Text("settings.about.open-source-licenses")
                    .foregroundStyle(.primary)

                Spacer()

                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func externalLinkRow(title: LocalizedStringKey, icon: some View, destination: URL) -> some View {
        Link(destination: destination) {
            HStack(spacing: SettingsRowMetrics.spacing) {
                icon
                    .frame(width: SettingsRowMetrics.iconWidth)
                    .foregroundStyle(.tint)

                Text(title)
                    .foregroundStyle(.primary)

                Spacer()

                Image(systemName: "arrow.up.right")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func refreshCodexVersionSection() {
        // 安装版本查询会节流并跳过重复刷新, 连接信息直接读取缓存
        codexVersions.refresh()
        statusViewModel.refreshCodexConnectionInfo()
    }

    var checkUpdateButton: some View {
        Button {
            appUpdater.checkForUpdates()
        } label: {
            Label("updater.action.check", systemImage: "arrow.down.circle")
        }
    }

    var quitButton: some View {
        Button(role: .destructive) {
            NSApplication.shared.terminate(nil)
        } label: {
            Label("app.action.quit", systemImage: "power.circle")
        }
        .foregroundStyle(Color.red)
        .keyboardShortcut("q")
    }
}

private struct RebuildResult {
    let message: String
    let isError: Bool

    var title: LocalizedStringResource {
        isError ? "history.rebuild.result.failed" : "history.rebuild.result.completed"
    }
}

private struct SettingsStatusCaption: Equatable {
    let message: String
    var isError = false
    var action: Action?

    enum Action: Equatable {
        case openSystemSettings, openNotificationSettings
        case restoreDesktopDaemon(enabled: Bool)

        var title: LocalizedStringResource {
            switch self {
            case .openSystemSettings, .openNotificationSettings: "common.action.open-system-settings"
            case .restoreDesktopDaemon(enabled: true): "settings.codex.desktop-daemon.restore-on"
            case .restoreDesktopDaemon(enabled: false): "settings.codex.desktop-daemon.restore-off"
            }
        }
    }
}

private enum SettingsTab: CaseIterable, Identifiable {
    case general
    case advanced
    case about

    var id: Self {
        self
    }

    var title: LocalizedStringResource {
        switch self {
        case .general:
            "settings.tab.general"
        case .advanced:
            "settings.tab.advanced"
        case .about:
            "settings.tab.about"
        }
    }

    var icon: String {
        switch self {
        case .general:
            "gearshape"
        case .advanced:
            "gearshape.2"
        case .about:
            "info.circle"
        }
    }
}

private struct SettingsPageHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private enum SyncCaption: Equatable {
    case unavailable(String)
    case syncing
    case lastSync(String)
}
