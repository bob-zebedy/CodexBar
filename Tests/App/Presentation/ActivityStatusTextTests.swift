import AppKit
import Combine
import SwiftUI
import Testing

@MainActor
struct ActivityStatusTextTests {
    @Test(arguments: [90.0, 260.0], [true, false])
    func removingSupplementAnimatesBeforeItDisappears(width: CGFloat, animations: Bool) throws {
        let state = Status()
        let host = NSHostingView(
            rootView: Label(state: state)
                .frame(width: width, height: 64, alignment: .topLeading)
                .background(.black)
                .environment(\.contentAnimationsEnabled, animations)
        )
        host.frame = CGRect(x: 0, y: 0, width: width, height: 64)
        func textBrightness(after interval: TimeInterval) throws -> CGFloat {
            host._renderForTest(interval: interval)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var brightness: CGFloat = 0
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                    brightness += bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.redComponent ?? 0
                }
            }
            return brightness
        }

        let full = try textBrightness(after: 1)
        state.supplement = nil
        let frames = try (0 ..< 16).map { try textBrightness(after: $0 == 0 ? 0 : 1.0 / 60) }
        let empty = try textBrightness(after: 1)
        try #require(full > empty && empty > 0)
        let visibleFractions = frames.map { ($0 - empty) / (full - empty) }
        #expect(visibleFractions.contains { (0.1 ... 0.9).contains($0) } == animations)
        if !animations {
            #expect(visibleFractions.allSatisfy { abs($0) < 0.01 })
        }
    }

    private final class Status: ObservableObject {
        @Published var supplement: String? = "3 个子 Agent 运行中"
    }

    private struct Label: View {
        @ObservedObject var state: Status

        var body: some View {
            ActivityStatusText(text: "正在处理", tint: .white, effect: .none, layout: .wrapping(supplement: state.supplement))
                .font(.system(size: 12))
                .numericTransition(value: state.supplement)
                .fixedSize(horizontal: false, vertical: true)
                .clipped()
        }
    }
}
