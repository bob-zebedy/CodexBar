import AppKit
import SwiftUI
import Testing

@MainActor
struct MenuLoadingTests {
    @Test func sharedHostKeepsContentAtTopWhenWindowHeightLags() {
        var measuredHeight: CGFloat = 0
        var contentTop: CGFloat = -1
        let view = MenuPanelLayout(
            onHeightChange: { measuredHeight = $0 },
            content: {
                Color.blue
                    .frame(width: 200, height: 80.5)
                    .onGeometryChange(for: CGFloat.self) { geometry in
                        geometry.frame(in: .global).minY
                    } action: { contentTop = $0 }
            }
        )
        let host = NSHostingView(rootView: view)
        // 模拟内容已经收起, 宿主仍保留上一帧高度
        host.frame = CGRect(x: 0, y: 0, width: 200, height: 240)
        host.layoutSubtreeIfNeeded()

        #expect(host.fittingSize.height == 81)
        #expect(measuredHeight == 81)
        #expect(contentTop == 0)
    }

    @Test(arguments: [false, true])
    func staleContentFadesOnlyWhenVisibleAndAnimationsEnabled(initiallyStale: Bool) async throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let settings = MainPanelSettings(defaults: preferences.defaults)
        let start: CGFloat = initiallyStale ? 0.55 : 1
        let target: CGFloat = initiallyStale ? 1 : 0.55

        for (animations, visible) in [(true, true), (false, true), (true, false)] {
            settings.setAnimationsEnabled(animations)
            func content(stale: Bool) -> some View {
                Color.black
                    .frame(width: 20, height: 20)
                    .markStale(stale)
                    .contentAnimations(settings: settings, isVisible: visible)
            }
            let host = NSHostingView(rootView: content(stale: initiallyStale))
            func opacity() throws -> CGFloat {
                // 离屏宿主没有窗口驱动刷新, 采样前主动推进布局
                host.setFrameSize(host.fittingSize)
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                return try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)).alphaComponent
            }

            #expect(try abs(opacity() - start) < 0.01)
            host.rootView = content(stale: !initiallyStale)
            var current = try opacity()
            if animations, visible {
                var samples = [current]
                for _ in 0 ..< 30 {
                    try await Task.sleep(for: .milliseconds(15))
                    current = try opacity()
                    samples.append(current)
                    if abs(current - target) < 0.01 { break }
                }
                #expect(samples.contains { $0 > 0.56 && $0 < 0.99 })
            }
            #expect(abs(current - target) < 0.01)
        }
    }

    @Test func initialLoadingKeepsOneAccountAndPlaceholderAcrossLayouts() async throws {
        let fixture = try Fixture()
        defer { await fixture.cleanUp() }
        let initialSize = fixture.size()
        #expect(initialSize.width == CodexStatusMenuView.menuWidth)
        #expect(initialSize.height > 100 && initialSize.height < 180)

        for visible in [[MainPanelSection.account], [.usage], [.activity, .serviceStatus], MainPanelSection.allCases] {
            fixture.preferences.defaults.set(
                MainPanelSection.allCases.filter { !visible.contains($0) }.map(\.rawValue),
                forKey: "MainPanel.hiddenSections"
            )
            fixture.preferences.defaults.set(MainPanelSection.allCases.reversed().map(\.rawValue), forKey: "MainPanel.sectionOrder")
            fixture.settings.refresh()
            #expect(fixture.size() == initialSize)
            #expect(fixture.settings.layout.visibleSections == MainPanelSection.allCases.reversed().filter { visible.contains($0) })
        }
    }

    @Test(.tags(.integration)) func cachedHistoryDoesNotExpandTheInitialPlaceholder() async throws {
        let fixture = try Fixture()
        defer { await fixture.cleanUp() }
        let initialSize = fixture.size()
        try fixture.directory.seedTokenUsageAggregates([
            TestFixtures.tokenUsageAggregate(at: Date(), tokenUsage: TestFixtures.tokenUsage(100))
        ])
        fixture.history.refresh()
        try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(10)) {
            !fixture.history.snapshot.tokenUsageByDate.isEmpty
        })
        #expect(fixture.model.loadState == .loading)
        #expect(fixture.size() == initialSize)
    }

    // MARK: - 重开菜单与手势期间的卡片刷新

    @Test(.tags(.integration)) func reopeningRecreatesTaskCardBeforeMeasuringTheMenu() async throws {
        let server = try makeServer(signedIn: false)
        defer { server.close() }
        let fixture = try Fixture(socketURL: server.url)
        defer { await fixture.cleanUp() }
        let monitor = fixture.menu.activityMonitor
        monitor.isActivitySourceHealthy = true
        monitor.consume(.live([TestFixtures.event(at: Date())]))
        fixture.model.refresh(trigger: .manual)
        try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(10)) { fixture.model.loadState == .notLoggedIn })

        let visibility = fixture.menu.menuSurfaceVisibility
        visibility.prepareForPresentation()
        let host = fixture.host()
        func measureCard() throws -> ActivityCardInteractionView.EventRegion {
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            return try #require(eventRegion(in: host))
        }
        let previous = try measureCard()
        visibility.didPresent()
        visibility.endPresentation()
        monitor.consume(.live([TestFixtures.event(at: Date(), thread: "next")]))
        visibility.prepareForPresentation()
        let reopened = try measureCard()
        #expect(reopened !== previous)
        visibility.didPresent()
        #expect(try measureCard() === reopened)
        try server.finish()
    }

    @Test(.tags(.integration), arguments: [false, true])
    func cardRefreshDuringSwipeKeepsPreviewUntilRelease(animations: Bool) async throws {
        let fixture = try Fixture()
        defer { await fixture.cleanUp() }
        let monitor = fixture.menu.activityMonitor
        monitor.isActivitySourceHealthy = true
        let now = Date()
        monitor.consume(.live([
            TestFixtures.event(at: now.addingTimeInterval(-2), thread: "a"),
            TestFixtures.event(at: now.addingTimeInterval(-1), thread: "b")
        ]))
        let presentation = fixture.menu.activityCardPresentationState
        presentation.setVisible(true)
        defer { presentation.setVisible(false) }
        presentation.togglePin()
        let first = try #require(presentation.selection.selectedID)
        let second = try #require(presentation.selection.activities.compactMap(\.cardSelectionID).first { $0 != first })
        let card = ActivityCard(
            activityMonitor: monitor, centerPresentation: fixture.menu.activityCenterPresentationState,
            cardPresentation: presentation, keepAliveController: fixture.menu.keepAliveController, onActivityCenterTap: { _ in }
        )
        fixture.settings.setAnimationsEnabled(animations)
        let host = NSHostingView(
            rootView: card.contentAnimations(settings: fixture.settings)
                .frame(width: CodexStatusMenuView.menuWidth).fixedSize(horizontal: false, vertical: true)
        )
        func layout() {
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
        }
        layout()
        let region = try #require(eventRegion(in: host))
        func settle() async throws {
            try #require(try await waitForCondition(timeout: .seconds(2), pollInterval: .milliseconds(10)) {
                layout()
                return !presentation.selection.isGestureActive
            })
        }

        region.scroll(delta: -150, timestamp: 1, phase: .began)
        monitor.consume(.live([TestFixtures.event(.approvalRequested, at: now, thread: first)]))
        layout()
        #expect(presentation.selection.isGestureActive)
        #expect(presentation.selection.current?.isCardWaiting == false)
        region.scroll(delta: 0, timestamp: 1.1, phase: .cancelled)
        try await settle()
        #expect(presentation.selection.selectedID == first)
        #expect(presentation.selection.current?.isCardWaiting == true)

        region.scroll(delta: -220, timestamp: 2, phase: .began)
        monitor.consume(.live([TestFixtures.event(.turnCompleted, at: now, thread: second)]))
        layout()
        #expect(presentation.selection.isGestureActive)
        region.scroll(delta: 0, timestamp: 2.1, phase: .ended)
        try await settle()
        #expect(presentation.selection.selectedID == second)
        #expect(presentation.selection.current?.cardEndedAt != nil)

        region.scroll(delta: 1, timestamp: 3, phase: [], precise: false)
        try await settle()
        #expect(presentation.selection.selectedID == first)
        #expect(presentation.selection.returnDeadline != nil)

        guard animations else { return }
        region.scroll(delta: -1, timestamp: 4, phase: [], precise: false)
        #expect(presentation.selection.selectedID == second)
        layout()
        await Task.yield()
        region.scroll(delta: 1, timestamp: 4.1, phase: [], precise: false)
        #expect(presentation.selection.selectedID == first)
        layout()
        await Task.yield()
        region.scroll(delta: -220, timestamp: 4.2, phase: .began)
        // 拖动接管后, 即使旧的滚轮动画完成, 当前手势仍由卡片持有
        try await Task.sleep(for: .milliseconds(400))
        layout()
        #expect(presentation.selection.isGestureActive)
        region.scroll(delta: 0, timestamp: 4.7, phase: .ended)
        #expect(presentation.selection.isGestureActive)
        fixture.settings.setAnimationsEnabled(false)
        layout()
        #expect(!presentation.selection.isGestureActive)
        #expect(presentation.selection.selectedID == second)
        #expect(presentation.selection.returnDeadline != nil)
    }

    private func eventRegion(in view: NSView) -> ActivityCardInteractionView.EventRegion? {
        view as? ActivityCardInteractionView.EventRegion ?? view.subviews.lazy.compactMap { eventRegion(in: $0) }.first
    }

    // MARK: - 首次响应与面板定位

    @Test(.tags(.integration), arguments: [true, false])
    func firstResponseRestoresConfiguredLayoutAndStopsLoading(signedIn: Bool) async throws {
        let server = try makeServer(signedIn: signedIn)
        defer { server.close() }
        let fixture = try Fixture(socketURL: server.url)
        defer { await fixture.cleanUp() }
        fixture.preferences.defaults.set(
            MainPanelSection.allCases.filter { $0 != .account }.map(\.rawValue),
            forKey: "MainPanel.hiddenSections"
        )
        fixture.settings.refresh()
        let initialHeight = fixture.size().height
        fixture.model.refresh(trigger: .manual)
        try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(10)) {
            !fixture.model.isRefreshing && fixture.model.loadState != .loading
        })
        #expect(fixture.model.loadState == (signedIn ? .loaded : .notLoggedIn))
        #expect(fixture.settings.layout.visibleSections == [.account])
        #expect(fixture.size().height < initialHeight - 60)
        try server.finish()
    }

    @Test(.tags(.integration), arguments: [true, false])
    func firstResponseKeepsSurfaceAnchoredWhileResizing(signedIn: Bool) async throws {
        let server = try makeServer(signedIn: signedIn)
        defer { server.close() }
        let fixture = try Fixture(socketURL: server.url)
        defer { await fixture.cleanUp() }
        if !signedIn {
            fixture.preferences.defaults.set(
                MainPanelSection.allCases.filter { $0 != .account }.map(\.rawValue),
                forKey: "MainPanel.hiddenSections"
            )
            fixture.settings.refresh()
        }
        fixture.animationState.allowsAnimations = true
        let host = fixture.host()
        var heights: [CGFloat] = []

        for frame in 0 ..< 50 {
            if frame == 3 {
                fixture.model.refresh(trigger: .manual)
            }
            host.frame = CGRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let top = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 4))
            // 取顶部中央避开圆角, 外层玻璃居中插值时这里会出现透明缺口
            #expect(top.alphaComponent > 0.5)
            #expect(host.frame.width == CodexStatusMenuView.menuWidth)
            heights.append(host.frame.height)
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(fixture.model.loadState == (signedIn ? .loaded : .notLoggedIn))
        let first = try #require(heights.first)
        let last = try #require(heights.last)
        #expect(abs(first - last) > 10)
        #expect(heights.contains { $0 > min(first, last) + 1 && $0 < max(first, last) - 1 })
        #expect(heights.allSatisfy { $0 >= min(first, last) - 1 && $0 <= max(first, last) + 1 })
        try server.finish()
    }

    private func makeServer(signedIn: Bool) throws -> AppServerWebSocketFixture {
        try AppServerWebSocketFixture { peer in
            try peer.completeInitialization()
            let account = try peer.readMessage()
            if signedIn {
                try peer.reply(to: account, result: ["account": ["type": "chatgpt", "email": "a@example.test", "planType": "pro"]])
                let limits = try peer.readMessage()
                try peer.reply(to: limits, result: ["rateLimits": [:]])
                let usage = try peer.readMessage()
                try peer.reply(to: usage, result: ["summary": ["lifetimeTokens": 100]])
            } else {
                try peer.reply(to: account, result: ["account": NSNull()])
            }
        }
    }

    private final class Fixture {
        let directory: TestDirectory
        let preferences: TestPreferences
        let model: CodexStatusViewModel
        let history: HistoryViewModel
        let settings: MainPanelSettings
        let menu: CodexStatusMenuView
        let updater = AppUpdater(bundle: Bundle(for: NSView.self))
        let animationState = MenuSurfaceAnimationState()

        init(socketURL: URL? = nil) throws {
            try #require(NSImage.openAIBlossom.isValid)
            directory = try TestDirectory()
            preferences = try TestPreferences()
            settings = MainPanelSettings(defaults: preferences.defaults)
            model = CodexStatusViewModel(
                service: CodexStatusService(socketURL: socketURL ?? directory.url.appendingPathComponent("unused.sock"), logStorage: nil),
                defaults: preferences.defaults
            )
            history = HistoryViewModel(service: HistoryService(directoryURL: directory.url))
            let activity = ActivityMonitor(
                protectionSettings: ProtectionSettings(defaults: preferences.defaults),
                protectionStore: ProtectionStore(directoryURL: directory.url), activityDataDirectoryURL: directory.url
            )
            menu = CodexStatusMenuView(
                viewModel: model, historyViewModel: history, mainPanelSettings: settings,
                serviceStatusMonitor: CodexServiceStatusMonitor(fetch: { .operational }), activityMonitor: activity,
                syncSettings: SyncSettings(defaults: preferences.defaults, queryAvailability: { .available }, loadLastUpload: { nil }),
                keepAliveController: KeepAliveController(activityMonitor: activity, defaults: preferences.defaults),
                menuSurfaceVisibility: MenuSurfaceVisibilityState(), animationState: animationState,
                activityCenterPresentationState: ActivityCenterPresentationState(),
                activityCardPresentationState: ActivityCardPresentationState(activityMonitor: activity),
                onUsageHeatmapHoverChange: { _ in }, onResetCreditsTap: { _ in }, onActivityCenterTap: { _ in }
            )
        }

        func size() -> CGSize {
            host().fittingSize
        }

        func host() -> NSHostingView<AnyView> {
            let view = menu.environmentObject(updater)
                .frame(width: CodexStatusMenuView.menuWidth)
                .fixedSize(horizontal: false, vertical: true)
                .preferredColorScheme(.light)
            return NSHostingView(rootView: AnyView(MenuPanelLayout { view }))
        }

        func cleanUp() async {
            preferences.remove()
            await #expect(throws: Never.self) { try await directory.removeAfterClosingHistory() }
        }
    }
}
