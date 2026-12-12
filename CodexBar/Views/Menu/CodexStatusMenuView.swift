import Combine
import SwiftUI

extension EnvironmentValues {
    @Entry var mainPanelEntranceAnimationsEnabled: Bool = true
    @Entry var isMenuHostPresented: Bool = false
}

/// 任务卡片在宿主测量前重建, 额度和热力图在显示后开始入场动画
@MainActor
final class MenuSurfaceVisibilityState: ObservableObject {
    @Published private(set) var isPresentationActive = false
    @Published private(set) var preparedGeneration: UInt = 0
    @Published private(set) var presentedGeneration: UInt = 0

    var isPresented: Bool {
        isPresentationActive && preparedGeneration == presentedGeneration
    }

    func prepareForPresentation() {
        isPresentationActive = true
        preparedGeneration &+= 1
    }

    func didPresent() {
        presentedGeneration = preparedGeneration
    }

    func endPresentation() {
        isPresentationActive = false
    }
}

/// 每个宿主独立控制动画, 淡出完成前仍保留可见内容的过渡
@MainActor
final class MenuSurfaceAnimationState: ObservableObject {
    @Published var allowsAnimations = false
}

/// 菜单栏弹出面板根视图, 汇总账号, 实时活动, 额度, Token 用量, 同步状态和更新时间
struct CodexStatusMenuView: View {
    static let menuWidth: CGFloat = Metrics.padding * 2 + MenuMetrics.panelPadding * 2 + UsageHeatmap.Metrics.totalWidth

    @ObservedObject var viewModel: CodexStatusViewModel
    @ObservedObject var historyViewModel: HistoryViewModel
    @ObservedObject var mainPanelSettings: MainPanelSettings
    let serviceStatusMonitor: CodexServiceStatusMonitor
    // 活动状态与时间变化由卡片自行观察, 避免刷新整个菜单树
    let activityMonitor: ActivityMonitor
    @ObservedObject var syncSettings: SyncSettings
    // 同 activityMonitor, 交给活动卡片自行观察, 不让 Power Helper 状态变化重算整个菜单树
    let keepAliveController: KeepAliveController
    @ObservedObject var menuSurfaceVisibility: MenuSurfaceVisibilityState
    @ObservedObject var animationState: MenuSurfaceAnimationState
    let activityCenterPresentationState: ActivityCenterPresentationState
    let activityCardPresentationState: ActivityCardPresentationState
    let onUsageHeatmapHoverChange: (UsageHeatmapHoverContext?) -> Void
    let onResetCreditsTap: (ScreenFrameProvider) -> Void
    let onActivityCenterTap: (ActivityCenterPanelAnchor) -> Void
    @EnvironmentObject private var appUpdater: AppUpdater
    @State private var activitySectionVisibility: Bool?

    private var showsActivitySection: Bool {
        // 订阅建立前直接读取当前状态, 避免首次打开时先显示空卡片再收回
        activitySectionVisibility
            ?? Self.showsActivitySection(
                loadState: viewModel.loadState,
                hasActivityCenterContent: activityMonitor.snapshot.hasActivityCenterContent,
                isSourceHealthy: activityMonitor.isActivitySourceHealthy
            )
    }

    static func showsActivitySection(loadState: CodexLoadState, hasActivityCenterContent: Bool, isSourceHealthy: Bool) -> Bool {
        isSourceHealthy ? hasActivityCenterContent : loadState != .notInstalled
    }

    var body: some View {
        let loadState = viewModel.loadState
        MenuSectionLayout(spacing: Metrics.verticalSpacing) {
            content
        }
        .environment(\.mainPanelEntranceAnimationsEnabled, mainPanelSettings.areAnimationsEnabled)
        .environment(\.isMenuHostPresented, animationState.allowsAnimations && menuSurfaceVisibility.isPresented)
        .animation(Metrics.statusAnimation, value: loadState)
        .animation(Metrics.statusAnimation, value: mainPanelSettings.layout)
        .animation(Metrics.statusAnimation, value: syncSettings.isEnabled)
        .animation(Metrics.statusAnimation, value: syncSettings.isSyncing)
        .animation(Metrics.statusAnimation, value: syncSettings.hasSyncFailure)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(MenuContentSizing(loadState: loadState))
        .padding(Metrics.padding)
        .clipped()
        // 外层表面直接跟随当前高度, 不参与内容事务中的独立尺寸和位置插值
        .liquidGlassSurface(cornerRadius: Metrics.surfaceCornerRadius, isOuterSurface: true)
        .onReceive(
            activityMonitor.$snapshot
                .combineLatest(activityMonitor.$isActivitySourceHealthy)
                .combineLatest(viewModel.$loadState)
                .map { activity, loadState in
                    Self.showsActivitySection(loadState: loadState, hasActivityCenterContent: activity.0.hasActivityCenterContent, isSourceHealthy: activity.1)
                }
                .removeDuplicates()
        ) { activitySectionVisibility = $0 }
        .contentAnimations(settings: mainPanelSettings, isVisible: animationState.allowsAnimations)
    }
}

private extension CodexStatusMenuView {
    enum Metrics {
        static let padding: CGFloat = 12
        static let surfaceCornerRadius: CGFloat = 14
        static let verticalSpacing: CGFloat = 10
        static let statusAnimation = Animation.codexStatus
    }

    @ViewBuilder
    var content: some View {
        if viewModel.loadState == .loading, viewModel.snapshot == nil {
            // 本地历史可能先于账户快照就绪, 首次加载仍统一占位, 避免展开不完整的数据区域
            accountSection
            LoadingDataPanel()
        } else {
            configuredContent
        }
    }

    @ViewBuilder
    var configuredContent: some View {
        let visibleSections = mainPanelSettings.layout.visibleSections.filter { section in
            section != .activity || showsActivitySection
        }
        let dataPlaceholderSection = dataPlaceholderSection(in: visibleSections)

        ForEach(mainPanelSettings.layout.visibleSections) { section in
            if section == .activity {
                ActivitySection(isVisible: showsActivitySection) {
                    activitySection
                }
            } else {
                sectionView(section, dataPlaceholderSection: dataPlaceholderSection)
                    .transition(.opacity)
            }
        }

        if !hasRenderableContent(
            in: visibleSections,
            dataPlaceholderSection: dataPlaceholderSection
        ) {
            EmptyDataPanel()
        }
    }

    @ViewBuilder
    func sectionView(
        _ section: MainPanelSection,
        dataPlaceholderSection: MainPanelSection?
    ) -> some View {
        switch section {
        case .account:
            accountSection
        case .activity:
            activitySection
        case .quota:
            quotaSection(dataPlaceholderSection: dataPlaceholderSection)
        case .usage:
            usageSection(dataPlaceholderSection: dataPlaceholderSection)
        case .status:
            statusSection
        case .serviceStatus:
            CodexServiceStatusRow(monitor: serviceStatusMonitor)
        }
    }

    @ViewBuilder
    var accountSection: some View {
        if let snapshot = viewModel.snapshot {
            AccountCard(
                title: snapshot.accountLabel,
                isEmail: snapshot.account.hasEmail,
                plan: snapshot.planLabel,
                isRefreshing: viewModel.isRefreshing,
                onRefresh: { viewModel.refresh(trigger: .manual) }
            )
        } else {
            // 展示用户可处理的账户主链路状态, 其余错误只进日志
            StatusAccountCard(
                loadState: viewModel.loadState,
                isRefreshing: viewModel.isRefreshing,
                onRefresh: { viewModel.refresh(trigger: .manual) }
            )
        }
    }

    var activitySection: some View {
        ActivityCard(
            activityMonitor: activityMonitor,
            centerPresentation: activityCenterPresentationState,
            cardPresentation: activityCardPresentationState,
            keepAliveController: keepAliveController,
            onActivityCenterTap: onActivityCenterTap
        )
        .id(menuSurfaceVisibility.preparedGeneration)
    }

    @ViewBuilder
    func quotaSection(dataPlaceholderSection: MainPanelSection?) -> some View {
        if let snapshot = viewModel.snapshot, !snapshot.limits.isEmpty {
            QuotaLimitsSection(
                limits: snapshot.limits,
                credits: snapshot.credits,
                resetCreditsAvailableCount: snapshot.resetCreditsAvailableCount,
                isStale: snapshot.isRateLimitsStale,
                onResetCreditsTap: onResetCreditsTap
            )
            .id(menuSurfaceVisibility.presentedGeneration)
        } else if dataPlaceholderSection == .quota {
            EmptyDataPanel()
        }
    }

    @ViewBuilder
    func usageSection(dataPlaceholderSection: MainPanelSection?) -> some View {
        if hasData(for: .usage) {
            UsageSummaryView(
                usage: viewModel.snapshot?.usage,
                history: historyViewModel.snapshot,
                mode: Binding(
                    get: { mainPanelSettings.usageHeatmapMode },
                    set: { mainPanelSettings.setUsageHeatmapMode($0) }
                ),
                isStale: viewModel.snapshot?.isUsageStale ?? false,
                onHoverContextChange: onUsageHeatmapHoverChange
            )
            .id(menuSurfaceVisibility.presentedGeneration)
        } else if dataPlaceholderSection == .usage {
            EmptyDataPanel()
        }
    }

    @ViewBuilder
    var statusSection: some View {
        if let snapshot = viewModel.snapshot {
            updatedAtRow(for: snapshot)
                .padding(.horizontal, MenuMetrics.panelPadding)
                .padding(.vertical, 7)
                .liquidGlassSurface(cornerRadius: MenuMetrics.panelCornerRadius)
        }
    }

    func dataPlaceholderSection(in visibleSections: [MainPanelSection]) -> MainPanelSection? {
        let visibleDataSections = visibleSections.filter { section in
            section == .quota || section == .usage
        }
        guard !visibleDataSections.isEmpty,
              !visibleDataSections.contains(where: hasData(for:)) else {
            return nil
        }

        return visibleDataSections.first
    }

    func hasData(for section: MainPanelSection) -> Bool {
        switch section {
        case .quota:
            viewModel.snapshot?.limits.isEmpty == false
        case .usage:
            viewModel.snapshot != nil || !historyViewModel.snapshot.activityDataByDate.isEmpty
                || !historyViewModel.snapshot.tokenUsageByDate.isEmpty
        case .account, .activity, .status, .serviceStatus:
            false
        }
    }

    func hasRenderableContent(
        in visibleSections: [MainPanelSection],
        dataPlaceholderSection: MainPanelSection?
    ) -> Bool {
        visibleSections.contains { section in
            switch section {
            case .account:
                true
            case .activity:
                true
            case .quota, .usage:
                hasData(for: section) || dataPlaceholderSection == section
            case .status:
                viewModel.snapshot != nil
            case .serviceStatus:
                true
            }
        }
    }

    func updatedAtRow(for snapshot: CodexQuotaSnapshot) -> some View {
        UpdatedAtRow(
            updatedAt: viewModel.autoRefreshCountdownStartedAt ?? snapshot.generatedAt,
            countdownInterval: viewModel.autoRefreshIntervalSeconds,
            isCountdownActive: menuSurfaceVisibility.isPresentationActive,
            syncDisplayState: SyncDisplayState(
                settings: syncSettings
            ),
            updateMessage: appUpdater.availableUpdateMessage
        )
    }
}
