import AppKit
import Combine
import SwiftUI
import Testing

@MainActor
struct SettingsOptionsPanelLayoutTests {
    @Test func disablingTaskGlowClosesOnlyItsOptionsPanel() throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let settings = TaskGlowSettings(defaults: preferences.defaults)
        var closedPanels: [SettingsOptionsPanel] = []
        let host = NSHostingView(rootView: TaskGlowSettingsRow(settings: settings) { action in
            guard case let .close(panel) = action else {
                Issue.record("设置开关变化时只应触发对应面板的关闭动作")
                return
            }
            closedPanels.append(panel)
        })
        host.frame = CGRect(x: 0, y: 0, width: 300, height: 32)
        host.layoutSubtreeIfNeeded()
        #expect(closedPanels.isEmpty)

        settings.setEnabled(true)
        host.layoutSubtreeIfNeeded()
        #expect(closedPanels.isEmpty)

        settings.setEnabled(false)
        host.layoutSubtreeIfNeeded()
        #expect(closedPanels == [.taskGlow])
    }

    @Test(arguments: [(67.25, 68), (93.75, 94), (67.25, 94), (93.75, 67)] as [(CGFloat, CGFloat)])
    func resizingKeepsFirstRowAtTopWithRoundedOrPreviousHeight(height: CGFloat, hostHeight: CGFloat) {
        var reportedSize = CGSize.zero
        var contentTop: CGFloat = -1
        let view = Color.blue
            .frame(width: 300, height: 22)
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.frame(in: .global).minY
            } action: { contentTop = $0 }
            .frame(height: height, alignment: .top)
            .settingsOptionsPanel(height: height)
            .environment(\.settingsOptionsPanelSizeObserver, SettingsOptionsPanelSizeObserver {
                reportedSize = $0
            })
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 300, height: hostHeight)
        host.layoutSubtreeIfNeeded()

        #expect(reportedSize == CGSize(width: 300, height: height.rounded(.up)))
        #expect(host.fittingSize.height == height.rounded(.up))
        #expect(contentTop == 0)
    }

    @Test func animatedExpansionAndCollapseKeepFirstRowStable() throws {
        let state = ExpansionState()
        let measurements = Measurements()
        let host = NSHostingView(rootView: AnimatedPanel(state: state, measurements: measurements))
        host.frame = CGRect(x: 0, y: 0, width: 300, height: 67)
        host.layoutSubtreeIfNeeded()
        let initialBitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: initialBitmap)
        host._renderForTest(interval: 1)

        for expanded in [true, false] {
            state.isExpanded = expanded
            let target: CGFloat = expanded ? 94 : 67
            var heights: [CGFloat] = []
            var settledFrames = 0
            for frame in 0 ..< 24 {
                host._renderForTest(interval: frame == 0 ? 0 : 1.0 / 60)
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                #expect(measurements.contentTop == 10)
                let height = measurements.size.height
                heights.append(height)
                // 窗口高度取整后可能提前达到目标值, 连续几帧不变才算动画结束
                settledFrames = height == target ? settledFrames + 1 : 0
                if settledFrames == 3 { break }
            }
            #expect(settledFrames == 3)
            #expect(heights.contains { $0 > 67 && $0 < 94 })
            #expect(heights.allSatisfy { $0 >= 67 && $0 <= 94 })
        }
    }

    private final class ExpansionState: ObservableObject {
        @Published var isExpanded = false
    }

    private final class Measurements {
        var size = CGSize(width: 300, height: 67)
        var contentTop: CGFloat = -1
    }

    private struct AnimatedPanel: View {
        @ObservedObject var state: ExpansionState
        let measurements: Measurements

        var body: some View {
            VStack(spacing: 0) {
                Color.blue
                    .frame(height: 22)
                    .onGeometryChange(for: CGFloat.self) { geometry in
                        geometry.frame(in: .global).minY
                    } action: { measurements.contentTop = $0 }
                Color.clear
                    .settingsOptionsReveal(isExpanded: true, height: 22, spacing: 5)
                Color.clear
                    .settingsOptionsReveal(isExpanded: state.isExpanded, height: 22, spacing: 5)
            }
            .padding(.vertical, 10)
            .frame(width: 300)
            .fixedSize(horizontal: true, vertical: true)
            .settingsOptionsPanel(height: state.isExpanded ? 94 : 67)
            .animation(SettingsOptionsPanelMetrics.contentAnimation, value: state.isExpanded)
            .environment(\.settingsOptionsPanelSizeObserver, SettingsOptionsPanelSizeObserver {
                measurements.size = $0
            })
        }
    }
}
