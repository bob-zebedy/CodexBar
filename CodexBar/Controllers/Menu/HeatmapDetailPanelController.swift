import AppKit
import QuartzCore
import SwiftUI

/// 热力图详情随悬停日期更新, 空间不足时切换到主面板另一侧
@MainActor
final class HeatmapDetailPanelController {
    private let mainPanelSettings: MainPanelSettings
    private let contentHost = SidePanelContentHost<HeatmapDetailPanelView>(
        initialSize: HeatmapDetailPanelView.panelSize,
        ignoresMouseEvents: true,
        sizingOptions: [.preferredContentSize],
        cornerRadius: HeatmapDetailPanelView.panelCornerRadius
    )
    private lazy var drawerAnimator = SidePanelDrawerAnimator(
        contentViewProvider: { [weak self] in
            self?.contentHost.contentView
        },
        animationKey: Metrics.drawerTransformAnimationKey,
        overscan: SidePanelSupport.Metrics.drawerOverscan,
        areAnimationsEnabled: { [weak self] in self?.mainPanelSettings.areAnimationsEnabled ?? false }
    )
    private var hideTask: Task<Void, Never>?
    private var currentSide = SidePanelSide.left
    private var visibilityGeneration = 0
    private var drawerTransition = DrawerTransition.idle
    private var pendingSideSwitchRequest: PanelRequest?
    private weak var menuSurfaceWindow: NSWindow?

    init(mainPanelSettings: MainPanelSettings) {
        self.mainPanelSettings = mainPanelSettings
    }

    func containsScreenPoint(_ screenPoint: NSPoint) -> Bool {
        contentHost.containsScreenPoint(screenPoint)
    }

    func update(
        context: UsageHeatmapHoverContext?,
        relativeTo menuSurfaceWindow: NSWindow?,
        contentView: NSView?
    ) {
        guard let context else {
            hide()
            return
        }

        guard let menuSurfaceWindow else {
            hide(immediate: true)
            return
        }

        show(context: context, relativeTo: menuSurfaceWindow, contentView: contentView)
    }

    func hide(immediate: Bool = false) {
        cancelHideTask()
        visibilityGeneration += 1
        drawerTransition = .idle
        pendingSideSwitchRequest = nil

        guard let panel = contentHost.panel else {
            return
        }

        // AppKit 隐藏父窗口后仍保留子窗口关系, 必须移除才能避免重开时恢复旧详情
        guard !immediate, panel.isVisible else {
            drawerAnimator.resetVisualState(for: panel)
            orderOut(panel)
            return
        }

        let generation = visibilityGeneration
        let side = currentSide
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Metrics.hideDelayMilliseconds))

            guard let self,
                  !Task.isCancelled,
                  generation == visibilityGeneration,
                  let panel = contentHost.panel,
                  panel.isVisible else {
                return
            }

            guard mainPanelSettings.areAnimationsEnabled else {
                drawerAnimator.resetVisualState(for: panel)
                orderOut(panel)
                hideTask = nil
                return
            }
            drawerTransition = .exiting
            let hidden = drawerAnimator.hiddenTranslation(for: side, panelWidth: panel.frame.width)
            drawerAnimator.animateTranslation(
                to: hidden,
                duration: SidePanelSupport.Metrics.drawerExitDuration,
                timing: .easeIn
            ) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          generation == visibilityGeneration else {
                        return
                    }

                    orderOut(panel)
                    drawerAnimator.setTranslation(0)
                    drawerTransition = .idle
                    hideTask = nil
                }
            }
        }
    }

    // MARK: - 悬停详情与入场动画

    private func show(
        context: UsageHeatmapHoverContext,
        relativeTo menuSurfaceWindow: NSWindow,
        contentView: NSView?
    ) {
        cancelHideTask()

        let panel = contentHost.ensurePanel()
        let wasVisible = panel.isVisible
        if wasVisible {
            attach(panel, to: menuSurfaceWindow)
        }

        let panelSize = HeatmapDetailPanelView.panelSize
        let position = panelPosition(
            for: panelSize,
            relativeTo: menuSurfaceWindow,
            contentView: contentView,
            alignmentScreenFrame: context.alignmentScreenFrame,
            preferredSide: context.preferredSide
        )
        let request = PanelRequest(context: context, position: position)

        panel.level = menuSurfaceWindow.level
        defer {
            SidePanelSupport.restoreMenuSurfaceKeyWindow(menuSurfaceWindow)
        }

        if wasVisible {
            updateVisiblePanel(request, on: panel)
            return
        }

        visibilityGeneration += 1
        apply(request, to: panel)
        showPanelWithDrawerAnimation(panel, relativeTo: menuSurfaceWindow)
    }

    private func updateVisiblePanel(_ request: PanelRequest, on panel: NSPanel) {
        guard mainPanelSettings.areAnimationsEnabled else {
            visibilityGeneration += 1
            pendingSideSwitchRequest = nil
            drawerTransition = .idle
            apply(request, to: panel)
            drawerAnimator.resetVisualState(for: panel)
            return
        }
        if drawerTransition == .switchingSide {
            // 换边期间只保留最后一次悬停请求, 以免指针移开后又切回旧日期
            pendingSideSwitchRequest = request
            return
        }

        if currentSide != request.position.side {
            beginSideSwitch(on: panel, from: currentSide, to: request)
            return
        }

        let activeTransition = drawerTransition
        if activeTransition != .entering {
            visibilityGeneration += 1
        }
        apply(request, to: panel)

        switch activeTransition {
        case .entering:
            return
        case .exiting:
            drawerTransition = .idle
            drawerAnimator.animateTranslation(to: 0, duration: SidePanelSupport.Metrics.drawerEnterDuration, timing: .easeOut)
        case .idle, .switchingSide:
            drawerTransition = .idle
            drawerAnimator.resetVisualState(for: panel)
        }
    }

    private func showPanelWithDrawerAnimation(_ panel: NSPanel, relativeTo menuSurfaceWindow: NSWindow) {
        let generation = visibilityGeneration
        let hidden = drawerAnimator.hiddenTranslation(for: currentSide, panelWidth: panel.frame.width)
        let animates = mainPanelSettings.areAnimationsEnabled
        drawerAnimator.setTranslation(animates ? hidden : 0)
        panel.alphaValue = animates ? 0 : 1
        attach(panel, to: menuSurfaceWindow)
        panel.order(.above, relativeTo: menuSurfaceWindow.windowNumber)
        drawerTransition = .entering
        drawerAnimator.animateEntryAfterInitialLayout(
            from: hidden,
            panel: panel,
            duration: SidePanelSupport.Metrics.drawerEnterDuration,
            isCurrent: { [weak self] in
                self?.visibilityGeneration == generation
            },
            completion: { [weak self] in
                guard let self else {
                    return
                }

                drawerTransition = .idle
                drawerAnimator.setTranslation(0)
            }
        )
    }

    // MARK: - 换边与待处理的悬停请求

    private func beginSideSwitch(
        on panel: NSPanel,
        from sourceSide: SidePanelSide,
        to request: PanelRequest
    ) {
        visibilityGeneration += 1
        let generation = visibilityGeneration
        drawerTransition = .switchingSide
        pendingSideSwitchRequest = nil

        let hidden = drawerAnimator.hiddenTranslation(for: sourceSide, panelWidth: panel.frame.width)
        drawerAnimator.animateTranslation(
            to: hidden,
            duration: SidePanelSupport.Metrics.drawerExitDuration,
            timing: .easeIn
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      generation == visibilityGeneration,
                      drawerTransition == .switchingSide,
                      panel.isVisible else {
                    return
                }

                showHiddenSideSwitchRequest(
                    nextSideSwitchRequest(fallback: request),
                    on: panel,
                    generation: generation
                )
            }
        }
    }

    private func showHiddenSideSwitchRequest(_ request: PanelRequest, on panel: NSPanel, generation: Int) {
        let side = request.position.side
        let hidden = drawerAnimator.hiddenTranslation(for: side, panelWidth: request.position.frame.width)
        drawerAnimator.setTranslation(hidden)
        apply(request, to: panel)
        drawerAnimator.setTranslation(hidden)

        drawerAnimator.animateTranslation(
            from: hidden,
            to: 0,
            duration: SidePanelSupport.Metrics.drawerEnterDuration,
            timing: .easeOut
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      generation == visibilityGeneration,
                      panel.isVisible else {
                    return
                }

                drawerTransition = .idle
                drawerAnimator.setTranslation(0)
                handlePendingSideSwitchRequest(on: panel)
            }
        }
    }

    private func nextSideSwitchRequest(fallback request: PanelRequest) -> PanelRequest {
        guard let pendingSideSwitchRequest,
              pendingSideSwitchRequest.position.side == request.position.side else {
            return request
        }

        self.pendingSideSwitchRequest = nil
        return pendingSideSwitchRequest
    }

    private func handlePendingSideSwitchRequest(on panel: NSPanel) {
        guard let pendingSideSwitchRequest else {
            return
        }

        self.pendingSideSwitchRequest = nil

        if pendingSideSwitchRequest.position.side != currentSide {
            beginSideSwitch(on: panel, from: currentSide, to: pendingSideSwitchRequest)
        } else {
            apply(pendingSideSwitchRequest, to: panel)
            drawerAnimator.resetVisualState(for: panel)
        }
    }

    private func attach(_ panel: NSPanel, to parentWindow: NSWindow) {
        menuSurfaceWindow = parentWindow
        SidePanelSupport.attach(panel, to: parentWindow)
    }

    private func orderOut(_ panel: NSPanel) {
        SidePanelSupport.orderOut(panel, menuSurfaceWindow: menuSurfaceWindow)
    }

    private func updateContent(_ context: UsageHeatmapHoverContext) {
        contentHost.updateContent(
            HeatmapDetailPanelView(context: context, mainPanelSettings: mainPanelSettings),
            size: HeatmapDetailPanelView.panelSize
        )
    }

    private func apply(_ request: PanelRequest, to panel: NSPanel) {
        updateContent(request.context)
        panel.setFrame(request.position.frame, display: true)
        panel.alphaValue = 1
        currentSide = request.position.side
    }

    private func panelPosition(
        for panelSize: CGSize,
        relativeTo menuSurfaceWindow: NSWindow,
        contentView: NSView?,
        alignmentScreenFrame: CGRect?,
        preferredSide: SidePanelSide
    ) -> SidePanelPosition {
        let menuSurfaceFrame = SidePanelSupport.contentScreenFrame(for: contentView, in: menuSurfaceWindow) ?? menuSurfaceWindow.frame
        let screen = menuSurfaceWindow.screen ?? NSScreen.main
        let validatedAlignmentScreenFrame = SidePanelSupport.validatedAlignmentScreenFrame(
            alignmentScreenFrame,
            menuSurfaceFrame: menuSurfaceFrame
        )

        return SidePanelSupport.anchoredPosition(
            panelSize: panelSize,
            menuSurfaceFrame: menuSurfaceFrame,
            visibleFrame: screen?.visibleFrame ?? menuSurfaceFrame,
            screenFrame: screen?.frame,
            alignmentScreenFrame: validatedAlignmentScreenFrame,
            preferredSide: preferredSide
        )
    }

    private func cancelHideTask() {
        hideTask?.cancel()
        hideTask = nil
    }

    private enum Metrics {
        static let hideDelayMilliseconds: UInt64 = 220
        static let drawerTransformAnimationKey = "CodexBar.heatmapDetailDrawerTransform"
    }

    private enum DrawerTransition {
        case idle
        case entering
        case exiting
        case switchingSide
    }

    private struct PanelRequest {
        let context: UsageHeatmapHoverContext
        let position: SidePanelPosition
    }
}
