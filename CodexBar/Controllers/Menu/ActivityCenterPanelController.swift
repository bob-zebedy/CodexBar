import AppKit
import Combine

/// 任务中心沿用菜单侧边面板的定位和抽屉动画
@MainActor
final class ActivityCenterPanelController {
    private let activityMonitor: ActivityMonitor
    private let presentationState: ActivityCenterPresentationState
    private let mainPanelSettings: MainPanelSettings
    private let contentHost = SidePanelContentHost<ActivityCenterPanelView>(
        initialSize: ActivityCenterPanelView.initialPanelSize,
        ignoresMouseEvents: false,
        sizingOptions: [],
        cornerRadius: ActivityCenterPanelView.panelCornerRadius
    )
    private var currentAnchor: ActivityCenterPanelAnchor?
    private weak var menuSurfaceWindow: NSWindow?
    private var panelSubscriptions = Set<AnyCancellable>()
    private var presentationTask: Task<Void, Never>?
    private var panelUpdateTask: Task<Void, Never>?
    private lazy var presenter = SidePanelDrawerPresenter(
        animationKey: Metrics.drawerTransformAnimationKey,
        areAnimationsEnabled: { [weak self] in self?.mainPanelSettings.areAnimationsEnabled ?? false },
        contentViewProvider: { [weak self] in
            self?.contentHost.contentView
        }
    )

    init(
        activityMonitor: ActivityMonitor,
        presentationState: ActivityCenterPresentationState,
        mainPanelSettings: MainPanelSettings
    ) {
        self.activityMonitor = activityMonitor
        self.presentationState = presentationState
        self.mainPanelSettings = mainPanelSettings
    }

    var isVisible: Bool {
        presenter.isVisible
    }

    func containsScreenPoint(_ screenPoint: NSPoint) -> Bool {
        contentHost.containsScreenPoint(screenPoint)
    }

    func toggle(
        anchor: ActivityCenterPanelAnchor,
        relativeTo menuSurfaceWindow: NSWindow?,
        contentView: NSView?
    ) {
        if isVisible || presentationTask != nil {
            hide()
            return
        }

        schedulePresentation(
            anchor: anchor,
            relativeTo: menuSurfaceWindow,
            contentView: contentView
        )
    }

    func hide(immediate: Bool = false) {
        cancelScheduledPresentation()
        panelSubscriptions.removeAll()
        cancelScheduledPanelUpdate()
        currentAnchor = nil
        menuSurfaceWindow = nil
        // 重复隐藏请求不再写入展示状态, 避免触发无效的视图更新
        if presentationState.isPresented || presenter.isVisible {
            presentationState.isPresented = false
        } else if !immediate {
            return
        }
        presenter.hide(immediate: immediate)
    }

    // MARK: - 延迟展开与取消

    private func schedulePresentation(
        anchor: ActivityCenterPanelAnchor,
        relativeTo menuSurfaceWindow: NSWindow?,
        contentView: NSView?
    ) {
        presentationTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            contentView?.layoutSubtreeIfNeeded()
            if let menuSurfaceWindow,
               anchor.screenFrame(in: menuSurfaceWindow) == nil {
                await Task.yield()
            }

            guard !Task.isCancelled else {
                return
            }
            presentationTask = nil
            show(
                anchor: anchor,
                relativeTo: menuSurfaceWindow,
                contentView: contentView
            )
        }
    }

    private func cancelScheduledPresentation() {
        presentationTask?.cancel()
        presentationTask = nil
    }

    private func show(
        anchor: ActivityCenterPanelAnchor,
        relativeTo menuSurfaceWindow: NSWindow?,
        contentView: NSView?
    ) {
        cancelScheduledPanelUpdate()
        // 尺寸订阅会跳过初始值, 先订阅再读快照才不会漏掉展开期间的变化
        panelSubscriptions = [observePanelSize()]
        let snapshot = activityMonitor.snapshot
        guard snapshot.hasActivityCenterContent,
              let menuSurfaceWindow else {
            hide(immediate: true)
            return
        }

        let panel = contentHost.ensurePanel()
        currentAnchor = anchor
        self.menuSurfaceWindow = menuSurfaceWindow
        contentView?.layoutSubtreeIfNeeded()
        guard let layout = panelLayout(
            anchor: anchor,
            menuSurfaceWindow: menuSurfaceWindow,
            snapshot: snapshot
        ) else {
            hide(immediate: true)
            return
        }

        updateContent(panelSize: layout.size)
        panel.level = menuSurfaceWindow.level
        presentationState.isPresented = true
        defer {
            SidePanelSupport.restoreMenuSurfaceKeyWindow(menuSurfaceWindow)
        }
        presenter.present(panel, at: layout.position, relativeTo: menuSurfaceWindow)
        anchor.layoutChanges(in: menuSurfaceWindow)
            .sink { [weak self] in
                guard let self, activityMonitor.snapshot.hasActivityCenterContent else { return }
                if !updateVisibleLayout(for: activityMonitor.snapshot) {
                    // 主窗口缩放时锚点可能暂时越界, 稍后再试一次, 仍无法定位才收起面板
                    schedulePanelUpdate(hasContent: true)
                }
            }
            .store(in: &panelSubscriptions)
    }

    // MARK: - 尺寸变化与锚点定位

    private func observePanelSize() -> AnyCancellable {
        activityMonitor.$snapshot
            .map { snapshot -> CGSize? in
                guard snapshot.hasActivityCenterContent else { return nil }
                return ActivityCenterPanelView.panelSize(maximumHeight: .greatestFiniteMagnitude, snapshot: snapshot)
            }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] size in
                self?.schedulePanelUpdate(hasContent: size != nil)
            }
    }

    private func panelLayout(
        anchor: ActivityCenterPanelAnchor,
        menuSurfaceWindow: NSWindow,
        snapshot: ActivitySnapshot
    ) -> (size: CGSize, position: SidePanelPosition)? {
        let menuSurfaceFrame = menuSurfaceWindow.contentRect(forFrameRect: menuSurfaceWindow.frame)
        let screen = menuSurfaceWindow.screen ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? menuSurfaceFrame
        guard let alignmentScreenFrame = SidePanelSupport.validatedAlignmentScreenFrame(
            anchor.screenFrame(in: menuSurfaceWindow),
            menuSurfaceFrame: menuSurfaceFrame
        ) else { return nil }
        let screenMaximumHeight = visibleFrame.height - SidePanelSupport.Metrics.screenPadding * 2
        let menuMaximumHeight = alignmentScreenFrame.maxY - menuSurfaceFrame.minY
        guard min(screenMaximumHeight, menuMaximumHeight) > 0 else { return nil }
        let panelSize = ActivityCenterPanelView.panelSize(
            maximumHeight: min(screenMaximumHeight, menuMaximumHeight),
            snapshot: snapshot
        )
        let position = SidePanelSupport.anchoredPosition(
            panelSize: panelSize,
            menuSurfaceFrame: menuSurfaceFrame,
            visibleFrame: visibleFrame,
            screenFrame: screen?.frame,
            alignmentScreenFrame: alignmentScreenFrame,
            preferredSide: .right
        )

        return (panelSize, position)
    }

    private func updateVisibleLayout(for snapshot: ActivitySnapshot) -> Bool {
        guard let panel = contentHost.panel,
              panel.isVisible,
              let currentAnchor,
              let menuSurfaceWindow,
              let layout = panelLayout(anchor: currentAnchor, menuSurfaceWindow: menuSurfaceWindow, snapshot: snapshot) else { return false }
        if panel.frame != layout.position.frame {
            panel.setFrame(layout.position.frame, display: true)
        }
        return true
    }

    private func schedulePanelUpdate(hasContent: Bool) {
        cancelScheduledPanelUpdate()
        panelUpdateTask = Task { @MainActor [weak self] in
            if hasContent {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .seconds(Metrics.contentUpdateDuration))
            }

            guard let self, !Task.isCancelled else {
                return
            }
            let snapshot = activityMonitor.snapshot
            guard snapshot.hasActivityCenterContent == hasContent else {
                return
            }

            panelUpdateTask = nil
            if !hasContent || !updateVisibleLayout(for: snapshot) {
                hide()
            }
        }
    }

    private func cancelScheduledPanelUpdate() {
        panelUpdateTask?.cancel()
        panelUpdateTask = nil
    }

    private func updateContent(panelSize: CGSize) {
        contentHost.updateContent(
            ActivityCenterPanelView(
                activityMonitor: activityMonitor,
                presentationState: presentationState,
                mainPanelSettings: mainPanelSettings
            ),
            size: panelSize
        )
    }

    private enum Metrics {
        static let drawerTransformAnimationKey = "CodexBar.activityCenterDrawerTransform"
        static let contentUpdateDuration: TimeInterval = 0.20
    }
}
