import AppKit
import SwiftUI
import Testing

@MainActor
struct SettingsWindowLayoutTests {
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
