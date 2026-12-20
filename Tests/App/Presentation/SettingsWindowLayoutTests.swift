import AppKit
import SwiftUI
import Testing

@MainActor
struct SettingsWindowLayoutTests {
    @Test func connectionHelpUsesOneLinePerDistinctCause() {
        let timeout = String(localized: "settings.codex.connection.error.timeout")
        let denied = String(localized: "settings.codex.connection.error.permission")
        #expect(CodexConnectionFailure.reason(for: AppServerError.serverTimeout) == timeout)
        #expect(CodexConnectionFailure.reason(for: AppServerConnectionError(code: EACCES)) == denied)
        #expect(CodexConnectionFailure.restart(timeout, reconnect: timeout).message == timeout)
        #expect(CodexConnectionFailure.restart(timeout, reconnect: denied).message == timeout + "\n" + denied)
        #expect(CodexConnectionFailure.reconnect(denied).message == denied)
    }

    @Test(arguments: [false, true])
    func versionRowPreservesTitlePositionAndCollapsedHeight(connected: Bool) {
        func row(expanded: Bool = false, failure: CodexConnectionFailure? = nil) -> NSHostingView<some View> {
            let host = NSHostingView(rootView: versionSection(connected: connected, expanded: expanded, failure: failure))
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            return host
        }

        let collapsed = row()
        let expanded = row(expanded: true)
        let adjacentRow = NSHostingView(
            rootView: PowerHelperInstallationStatusRow(status: .notInstalled)
                .font(SettingsRowMetrics.bodyFont)
                .fixedSize()
        )
        #expect(collapsed.frame.height == adjacentRow.fittingSize.height)
        #expect(collapsed.firstBaselineOffsetFromTop > 0)
        #expect(expanded.frame.height > collapsed.frame.height)
        #expect(expanded.firstBaselineOffsetFromTop == collapsed.firstBaselineOffsetFromTop)
        let reason = String(repeating: "Connection failed ", count: 20)
        for failure in [CodexConnectionFailure.reconnect(reason), .restart("Restart failed", reconnect: reason)] {
            #expect(row(failure: failure).frame.height == collapsed.frame.height)
            #expect(row(expanded: true, failure: failure).frame.height == expanded.frame.height)
        }
    }

    @Test(arguments: [false, true])
    func daemonPathResizesWithConnectionChanges(animations: Bool) {
        func content(connected: Bool) -> some View {
            versionSection(connected: connected, expanded: true)
                .environment(\.contentAnimationsEnabled, animations)
        }
        let host = NSHostingView(rootView: content(connected: true))
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        host._renderForTest(interval: 1)
        let connectedHeight = host.fittingSize.height

        for connected in [false, true] {
            let start = host.fittingSize.height
            host.rootView = content(connected: connected)
            let heights = (0 ..< 18).map { frame in
                host._renderForTest(interval: frame == 0 ? 0 : 1.0 / 60)
                return host.fittingSize.height
            }
            host._renderForTest(interval: 1)
            let end = host.fittingSize.height
            #expect(connected ? end == connectedHeight : end < connectedHeight)
            if animations {
                #expect(heights.contains { $0 != start && $0 != end })
                #expect(heights.allSatisfy { (min(start, end) ... max(start, end)).contains($0) })
            } else {
                #expect(heights.allSatisfy { $0 == end })
            }
        }
    }

    private func versionSection(connected: Bool, expanded: Bool, failure: CodexConnectionFailure? = nil) -> some View {
        CodexVersionSection(
            snapshot: .empty,
            connectionInfo: connected ? CodexServerConnectionInfo(socketPath: "/tmp/demo.sock", version: "0.179.0") : nil,
            connectionAction: nil, isRefreshing: false, connectionFailure: failure,
            onReconnect: {}, onRestart: {}, isExpanded: expanded
        )
        // 测试宿主可能显示本地化键, 用自然宽度避免长键换行掩盖标题位移
        .fixedSize()
    }

    @Test func changingPagesPreservesWindowSizeAndMinimumContentSize() {
        let controller = NSHostingController(rootView: page(height: 397))
        let window = SettingsWindowController.makeWindow(hosting: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let minimum = window.contentMinSize
        #expect(minimum.height > 0)
        for height: CGFloat in [397, 427, 451, 427, 397] {
            controller.rootView = page(height: height)
            let size = NSSize(width: 470, height: height + 74)
            window.setContentSize(size)
            window.updateConstraintsIfNeeded()
            window.layoutIfNeeded()

            #expect(!window.isVisible)
            #expect(window.contentMinSize == minimum)
            #expect(window.contentLayoutRect.size == size)
            #expect(controller.view.frame.size == size)
        }
    }

    private func page(height: CGFloat) -> some View {
        ScrollView {
            Color.clear.frame(height: height)
        }
        .id(height)
    }
}
