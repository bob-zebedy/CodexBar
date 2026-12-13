import SwiftUI

/// 活动卡片沿用主面板的时钟, 自行观察任务和防睡眠状态
/// 任务变化时只需刷新卡片
struct ActivityCard: View {
    @ObservedObject var activityMonitor: ActivityMonitor
    @ObservedObject var centerPresentation: ActivityCenterPresentationState
    @ObservedObject var cardPresentation: ActivityCardPresentationState
    @ObservedObject var keepAliveController: KeepAliveController
    let onActivityCenterTap: (ActivityCenterPanelAnchor) -> Void
    @Environment(\.contentAnimationsEnabled) private var allowsAnimations
    @State private var frameProvider = ActivityCenterPanelAnchor()
    @State private var isHovered = false
    @State private var wrappedHeaderKeys: Set<HeaderWrappingKey> = []
    @State private var retainedContent: ActivityCardContent?
    @State private var outgoingContent: ActivityCardContent?
    @State private var cardWidth: CGFloat = 0
    // 高度只在手势开始前校验, 避免卡片因逐帧高度变化反复计算宽度
    @State private var cardHeight: CGFloat = 0
    @State private var swipe = ActivityCardSwipe()
    @State private var swipeContent: ActivityCardSwipeContent?
    @State private var gestureOwner = UUID()
    @State private var transitionProgress = 1.0
    @State private var transitionDistance: CGFloat = 0
    @State private var animationGeneration = 0

    private var selection: ActivityCardSelection {
        cardPresentation.selection
    }

    private var snapshot: ActivitySnapshot {
        activityMonitor.snapshot
    }

    private var showsUnavailableState: Bool {
        !activityMonitor.isActivitySourceHealthy
    }

    private var timelineDate: Date {
        centerPresentation.timelineDate
    }

    private var isActivityCenterPresented: Bool {
        centerPresentation.isPresented
    }

    /// 活动源不可用时隐藏防睡眠徽标
    private var showsKeepAliveBadge: Bool {
        keepAliveController.isActivelyPreventingSleep && !showsUnavailableState
    }

    private var currentContent: ActivityCardContent? {
        guard selection.current != nil || showsUnavailableState else { return nil }
        return displayContent(for: showsUnavailableState ? .idle : (selection.current ?? .idle))
    }

    private func displayContent(for activity: ActivityCardItem) -> ActivityCardContent {
        var value = content(for: activity, at: timelineDate)
        value.selectionID = activity.cardSelectionID
        value.showsKeepAliveBadge = showsKeepAliveBadge
        value.positionText = selection.positionText(for: value.selectionID)
        value.hasPin = selection.pinnedID != nil && selection.current != nil
        value.isPinned = selection.pinnedID != nil && selection.pinnedID == value.selectionID
        return value
    }

    // MARK: - 卡片布局

    var body: some View {
        let content = currentContent
        // 连接状态提示沿用卡片容器, 无任务记录时禁止打开任务中心
        Button {
            onActivityCenterTap(frameProvider)
        } label: {
            if let content = content ?? retainedContent {
                card(content)
            }
        }
        .buttonStyle(ActivityCardButtonStyle())
        .disabled(!snapshot.hasActivityCenterContent)
        .contentShape(Rectangle())
        .background {
            ActivityCenterPanelAnchorReader(anchor: frameProvider)
            ActivityCardInteractionView(
                isEnabled: selection.isVisible && selection.current != nil && !showsUnavailableState,
                onSwipe: handleSwipe,
                onTogglePin: {
                    cancelSwipe()
                    cardPresentation.togglePin()
                }
            )
        }
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.frame(in: .named(ActivityCenterPanelAnchor.coordinateSpace)).minY
        } action: { frameProvider.updateTopOffset($0) }
        .onHover { isHovered = $0 }
        .onChange(of: content.map(ActivityCardTransition.init), initial: true) { previous, next in
            guard let next else {
                // 区域收起时仍需绘制最后一帧, 包括刚更新的用量和文字
                retainedContent = previous?.content
                return
            }
            let retained = retainedContent.map(ActivityCardTransition.init)
            // 翻页已处理过目标卡片, 收尾后不再从旧页淡入一次
            guard swipeContent == nil, next != retained else { return }
            retainedContent = next.content
            if let source = previous ?? retained, source != next {
                animateTransition(from: source.content)
            }
        }
        .onChange(of: allowsAnimations) { _, enabled in
            if !enabled {
                completeSwipe()
                resetTransition()
                cardPresentation.setGestureActive(false, owner: gestureOwner)
                retainedContent = currentContent
            }
        }
        .onChange(of: selection.isVisible) { _, visible in
            if !visible {
                cancelSwipe()
            }
        }
        .onChange(of: selection.isGestureActive) { _, active in
            if !active {
                cancelSwipe()
            }
        }
        .onDisappear { cancelSwipe() }
        .task(id: swipe.settlement) {
            guard let settlement = swipe.settlement else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, settlement.duration - Date().timeIntervalSince(settlement.startedAt))))
            } catch { return }
            guard swipe.settlement == settlement else { return }
            completeSwipe()
        }
        .onChange(of: retainedHeaderTaskIDs) { _, retainedIDs in
            wrappedHeaderKeys = wrappedHeaderKeys.filter { retainedIDs.contains($0.taskID) }
        }
    }

    // MARK: - 交互翻页

    private func handleSwipe(_ event: ActivityCardInteractionView.SwipeEvent) {
        switch event {
        case .began:
            beginSwipe()
        case let .changed(delta):
            swipe.move(by: delta, width: cardWidth)
        case let .ended(velocity):
            swipe.end(velocity: velocity, width: cardWidth, cancelled: false, now: Date())
            if !allowsAnimations {
                completeSwipe()
            }
        case .cancelled:
            swipe.end(velocity: 0, width: cardWidth, cancelled: true, now: Date())
            if !allowsAnimations {
                completeSwipe()
            }
        case let .step(direction):
            completeSwipe()
            guard selection.carouselActivities.count > 1, let previous = currentContent else { return }
            cardPresentation.setGestureActive(true, owner: gestureOwner)
            cardPresentation.swipe(direction)
            retainedContent = currentContent
            animateTransition(from: previous, direction: direction) {
                cardPresentation.setGestureActive(false, owner: gestureOwner)
            }
        }
    }

    private func beginSwipe() {
        guard selection.isVisible, selection.carouselActivities.count > 1, cardWidth > 0, cardHeight > 0 else { return }
        cardPresentation.setGestureActive(true, owner: gestureOwner)
        let previous = swipeContent
        let step = swipe.begin(width: cardWidth, now: Date())
        if step != 0, let id = previous?.content(at: step).selectionID {
            cardPresentation.selectAfterSwipe(id, owner: gestureOwner)
        }
        let carousel = selection.carouselActivities
        guard let index = carousel.firstIndex(where: { $0.cardSelectionID == selection.selectedID }) else {
            cancelSwipe()
            return
        }
        func page(_ step: Int) -> ActivityCardContent {
            let activity = carousel[(index + step + carousel.count) % carousel.count]
            return previous?.matching(activity.cardSelectionID) ?? displayContent(for: activity)
        }
        swipeContent = ActivityCardSwipeContent(
            previous: page(-1), current: page(0), next: page(1)
        )
        resetTransition()
    }

    private func completeSwipe() {
        guard let pages = swipeContent else { return }
        let step = swipe.settlement?.step ?? 0
        if step != 0, let id = pages.content(at: step).selectionID {
            cardPresentation.selectAfterSwipe(id, owner: gestureOwner)
        }
        clearSwipe()
        cardPresentation.setGestureActive(false, owner: gestureOwner)
        retainedContent = currentContent
    }

    private func cancelSwipe() {
        guard swipe.isActive || swipeContent != nil || outgoingContent != nil || selection.isGestureActive else { return }
        clearSwipe()
        resetTransition()
        cardPresentation.setGestureActive(false, owner: gestureOwner)
    }

    private func clearSwipe() {
        swipe = ActivityCardSwipe()
        swipeContent = nil
    }

    private func resetTransition(from previous: ActivityCardContent? = nil, distance: CGFloat = 0) {
        animationGeneration += 1
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            outgoingContent = previous
            transitionProgress = previous == nil ? 1 : 0
            transitionDistance = distance
        }
    }

    private func animateTransition(from previous: ActivityCardContent, direction: Int = 0, completion: @escaping () -> Void = {}) {
        guard allowsAnimations, cardWidth > 0 else {
            resetTransition()
            completion()
            return
        }
        resetTransition(from: previous, distance: CGFloat(direction) * cardWidth)
        let generation = animationGeneration
        Task { @MainActor in
            await Task.yield()
            guard generation == animationGeneration else { return }
            let animation = direction != 0
                ? Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.3)
                : .easeInOut(duration: 0.2)
            withAnimation(animation, completionCriteria: .removed) {
                transitionProgress = 1
            } completion: {
                guard generation == animationGeneration else { return }
                outgoingContent = nil
                completion()
            }
        }
    }

    // MARK: - 分页容器与卡片高度

    private func card(_ content: ActivityCardContent) -> some View {
        cardPages(content)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: ActivityCardNaturalHeightKey.self,
                        value: .init(height: geometry.size.height, isInteractive: swipeContent != nil)
                    )
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                if cardWidth != size.width {
                    cancelSwipe()
                }
                cardWidth = size.width
                cardHeight = size.height
            }
            // 外层可以收起整个区域, 内部文字始终按自然高度排版
            .frame(minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            .clipped()
            .activityStatusParticles(cornerRadius: MenuMetrics.panelCornerRadius)
            .liquidGlassSurface(cornerRadius: MenuMetrics.panelCornerRadius)
            .overlay {
                RoundedRectangle(cornerRadius: MenuMetrics.panelCornerRadius, style: .continuous)
                    .strokeBorder(isActivityCenterPresented ? Color.accentColor : Color.primary, lineWidth: 1)
                    // 只对透明度做过渡, 避免悬停变化时描边尺寸落后于卡片高度
                    .animation(.codexStatus) { border in
                        border.opacity(isActivityCenterPresented ? 0.55 : (isHovered && snapshot.hasActivityCenterContent ? 0.14 : 0))
                    }
            }
            .overlay {
                ActivityCardWaitingEdges(
                    left: selection.waitingSides.left,
                    right: selection.waitingSides.right,
                    animates: allowsAnimations
                )
                .clipShape(RoundedRectangle(cornerRadius: MenuMetrics.panelCornerRadius))
                .allowsHitTesting(false)
            }
    }

    @ViewBuilder
    private func cardPages(_ content: ActivityCardContent) -> some View {
        if let pages = swipeContent {
            ActivityCardSwipePages(swipe: swipe, width: cardWidth) { step in
                cardContent(pages.content(at: step))
            }
        } else {
            cardContent(content)
                .offset(x: transitionDistance * (1 - transitionProgress))
                .opacity(transitionDistance == 0 ? transitionProgress : 1)
                .overlay(alignment: .topLeading) {
                    if let outgoingContent {
                        cardContent(outgoingContent)
                            .frame(width: cardWidth)
                            .offset(x: -transitionDistance * transitionProgress)
                            .opacity(transitionDistance == 0 ? 1 - transitionProgress : 1)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    private func cardContent(_ content: ActivityCardContent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            statusRow(content)
                // 切换任务时重建文本状态, 避免前一个任务的数字动画影响新布局
                .id(content.taskID)
                .transition(.identity)
            if let tokenUsage = content.tokenUsage {
                LiquidGlassDivider()
                tokenUsageMetrics(tokenUsage)
            }
        }
        .padding(.horizontal, MenuMetrics.panelPadding)
        // 外侧留白跟随自然内容, 区域伸缩时保持顶部锚定, 不重新分配空白
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        // 文字保持自然排版, 页间位移和可见高度由外层控制
        .transaction { $0.animation = nil }
        // 在内容动画之外处理整页位移, 防止文字过渡改变卡片进出时的动画
        .geometryGroup()
    }

    // MARK: - 状态行与用量排版

    private func statusRow(_ content: ActivityCardContent) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: content.symbolName)
                .font(.caption.weight(.semibold))
                .imageScale(.large)
                .foregroundStyle(content.tint)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 3) {
                statusHeader(content)

                if let detail = content.detail {
                    if let symbolName = content.detailSymbolName {
                        ActivityEventRow(symbolName: symbolName) {
                            eventDetail(detail, content: content)
                        }
                    } else {
                        eventDetail(detail, content: content)
                            .font(MenuMetrics.bodyFont)
                            .clipped()
                    }
                }
                if let recent = content.recent {
                    ActivityEventRow(symbolName: recent.symbolName) {
                        Text(recent.text)
                            .foregroundStyle(Color.codexSecondaryLabel)
                            .numericTransition(value: recent.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func eventDetail(_ detail: String, content: ActivityCardContent) -> some View {
        ActivityStatusText(
            text: detail, tint: content.tint, effect: allowsAnimations ? content.statusTextEffect : .none,
            layout: .wrapping(supplement: content.detailSupplement)
        )
        .numericTransition(value: [detail, content.detailSupplement])
        .fixedSize(horizontal: false, vertical: true)
    }

    private func statusHeader(_ content: ActivityCardContent) -> some View {
        ActivityCardHeader(
            components: content.headerLines,
            projectName: content.projectName,
            positionText: content.positionText,
            hasPin: content.hasPin,
            isPinned: content.isPinned,
            showsKeepAliveBadge: content.showsKeepAliveBadge,
            usesWrappedLayout: wrappedHeaderLayout(for: content)
        )
    }

    private var retainedHeaderTaskIDs: Set<UUID> {
        Set(
            snapshot.approvalWaitingTasks.map(\.id)
                + snapshot.runningTasks.map(\.id)
                + snapshot.recentCompletions.map { $0.taskID ?? $0.id }
                + snapshot.recentTerminations.map { $0.taskID ?? $0.id }
        )
        .union([retainedContent?.taskID].compactMap(\.self))
    }

    /// 徽标组合决定文字可用宽度, 组合相同时保留当前任务的换行状态
    private struct HeaderWrappingKey: Hashable {
        let taskID: UUID
        let hasPin: Bool
        let positionLength: Int
        let showsKeepAliveBadge: Bool
    }

    private func wrappedHeaderLayout(for content: ActivityCardContent) -> Binding<Bool>? {
        guard let taskID = content.taskID else { return nil }
        let key = HeaderWrappingKey(
            taskID: taskID,
            hasPin: content.hasPin,
            positionLength: content.positionText?.count ?? 0,
            showsKeepAliveBadge: content.showsKeepAliveBadge
        )
        return Binding(
            get: { wrappedHeaderKeys.contains(key) },
            set: { isWrapped in
                if isWrapped {
                    wrappedHeaderKeys.insert(key)
                }
            }
        )
    }

    private func tokenUsageMetrics(_ tokenUsage: TokenUsage) -> some View {
        ActivityTokenRowLayout {
            HStack(alignment: .top, spacing: 0) {
                tokenMetric("usage.token-usage.total", tokens: tokenUsage.totalTokens)
                tokenMetric("usage.token-usage.output", tokens: tokenUsage.outputTokens)
                tokenMetric("usage.token-usage.input", tokens: tokenUsage.inputTokens)
                tokenMetric("usage.token-usage.reasoning-output", tokens: tokenUsage.reasoningOutputTokens)
                tokenMetric("usage.token-usage.cache-write-input", tokens: tokenUsage.cacheWriteInputTokens)
                tokenMetric("usage.token-usage.cached-input", tokens: tokenUsage.cachedInputTokens)
                VStack(spacing: 3) {
                    Text("usage.token-usage.cache-hit-rate")
                        .font(MenuMetrics.bodyFont)
                        .foregroundStyle(Color.codexSecondaryLabel)
                        .minimumScaleFactor(0.65)
                    Text(tokenUsage.cacheHitRate.map { $0.formatted(.percent.precision(.fractionLength(0 ... 1))) } ?? "—")
                        .font(MenuMetrics.valueFont)
                        .foregroundStyle(Color.codexLabel)
                        .numericTransition(value: tokenUsage.cacheHitRate, comparison: tokenUsage.cacheHitRate ?? 0)
                }
                .frame(minWidth: 0, maxWidth: .infinity)
            }
        }
        .lineLimit(1)
        .animation(allowsAnimations ? .codexStatus : nil, value: tokenUsage)
    }

    private func tokenMetric(_ title: LocalizedStringKey, tokens: Int64) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(MenuMetrics.bodyFont)
                .foregroundStyle(Color.codexSecondaryLabel)
                .minimumScaleFactor(0.65)
            TokenCountText(tokens: Int(tokens), font: MenuMetrics.valueFont)
                .foregroundStyle(Color.codexLabel)
        }
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    // MARK: - 从任务快照生成卡片

    private func content(for activity: ActivityCardItem, at now: Date) -> ActivityCardContent {
        switch activity {
        case let .waiting(task):
            return activeContent(
                for: task,
                symbolName: "hand.raised.fill",
                tint: Color.orange,
                waiting: true
            )
        case let .running(task):
            return activeContent(
                for: task,
                symbolName: "bolt.fill",
                tint: Color.blue,
                waiting: false
            )
        case let .completed(completion):
            let details = ActivityDisplayFormat.historyDetailComponents(
                duration: completion.duration,
                relativeText: ActivityDisplayFormat.completionRelativeText(completion.completedAt, now: now)
            )
            return ActivityCardContent(
                taskID: completion.taskID ?? completion.id,
                projectName: completion.projectName,
                symbolName: "checkmark.circle.fill",
                tint: Color.green,
                detail: nil,
                tokenUsage: completion.tokenUsage,
                header: [
                    completion.projectName ?? String(localized: "common.codex"),
                    ActivityDisplayFormat.modelMetadata(modelName: completion.modelName, effort: completion.effort)
                ].compactMap(\.self) + details
            )
        case let .terminated(termination):
            let details = ActivityDisplayFormat.historyDetailComponents(
                duration: termination.duration,
                relativeText: ActivityDisplayFormat.terminationRelativeText(termination.terminatedAt, now: now)
            )
            return ActivityCardContent(
                taskID: termination.taskID ?? termination.id,
                projectName: termination.projectName,
                symbolName: "xmark.circle.fill",
                tint: Color.red,
                detail: ActivityLiveLabel(termination.isFailure ? "failed" : "interrupted").text,
                tokenUsage: termination.tokenUsage,
                header: [
                    termination.projectName ?? String(localized: "common.codex"),
                    ActivityDisplayFormat.modelMetadata(modelName: termination.modelName, effort: termination.effort)
                ].compactMap(\.self) + details
            )
        case .idle:
            return ActivityCardContent(
                symbolName: "bubble.left.and.exclamationmark.bubble.right",
                tint: Color.red,
                detail: activityMonitor.sourcePresentation?.text,
                header: [String(localized: "common.codex")]
            )
        }
    }

    private func activeContent(
        for task: ActivityTaskSnapshot,
        symbolName: String,
        tint: Color,
        waiting: Bool
    ) -> ActivityCardContent {
        let summary = ActivityDisplayFormat.liveSummaryComponents(for: task, now: timelineDate, waiting: waiting)
        let current = task.presentation?.current ?? ActivityLiveLabel(waiting ? "waiting-approval" : "processing")
        return ActivityCardContent(
            taskID: task.id,
            projectName: task.projectName,
            symbolName: symbolName,
            tint: tint,
            detail: current.text,
            tokenUsage: task.tokenUsage,
            header: [
                task.projectName ?? String(localized: "common.codex"),
                ActivityDisplayFormat.modelMetadata(modelName: task.modelName, effort: task.effort)
            ].compactMap(\.self) + summary.prefix(1),
            recent: task.presentation?.recent?.label,
            detailSupplement: summary.dropFirst().first,
            detailSymbolName: current.symbolName,
            statusTextEffect: allowsAnimations ? (waiting ? .ionizing(taskID: task.id) : .shimmer) : .none
        )
    }
}

// MARK: - 辅助视图与展示模型

/// 使用父容器给定的宽度, 防止等分列的浮点累加误差改变卡片的像素对齐
private struct ActivityTokenRowLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let size = content.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(
            at: bounds.origin, anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: nil)
        )
    }
}

/// 悬停和选中效果由卡片绘制, 按钮样式保留原有颜色和透明度
private struct ActivityCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

private struct ActivityCardSwipeContent {
    let previous: ActivityCardContent
    let current: ActivityCardContent
    let next: ActivityCardContent

    func content(at step: Int) -> ActivityCardContent {
        step == 0 ? current : (step < 0 ? previous : next)
    }

    func matching(_ id: String?) -> ActivityCardContent? {
        [current, previous, next].first { $0.selectionID == id }
    }
}

/// 只观察需要换页或淡入淡出的变化, 同时保留转场前的实际画面
private struct ActivityCardTransition: Equatable {
    let content: ActivityCardContent

    static func == (lhs: Self, rhs: Self) -> Bool {
        let old = lhs.content, new = rhs.content
        return old.taskID == new.taskID && old.symbolName == new.symbolName
            && (old.tokenUsage == nil) == (new.tokenUsage == nil)
            && (old.detail == nil) == (new.detail == nil)
            && (old.recent == nil) == (new.recent == nil)
    }
}

private struct ActivityCardContent {
    var taskID: UUID?
    var selectionID: String?
    var projectName: String?
    let symbolName: String
    let tint: Color
    let detail: String?
    var tokenUsage: TokenUsage?
    let header: [String]
    var recent: ActivityLiveLabel?
    var detailSupplement: String?
    var detailSymbolName: String?
    var showsKeepAliveBadge = false
    var positionText: String?
    var hasPin = false
    var isPinned = false
    var statusTextEffect = ActivityStatusText.Effect.none

    var headerLines: [String] {
        [header.first ?? "", header.dropFirst().joined(separator: " • ")]
            .filter { !$0.isEmpty }
    }
}
