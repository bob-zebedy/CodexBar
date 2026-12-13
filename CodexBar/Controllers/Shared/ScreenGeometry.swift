import AppKit

@MainActor
extension NSScreen {
    static func containingMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { screen in
            screen.frame.contains(mouseLocation)
        }
    }
}

nonisolated extension CGRect {
    /// 屏幕坐标和尺寸必须有限, 宽高必须为正
    var isValidScreenRect: Bool {
        minX.isFinite
            && minY.isFinite
            && width.isFinite
            && height.isFinite
            && width > 0
            && height > 0
    }
}

@MainActor
extension NSView {
    /// SwiftUI 宿主可能返回非有限或非正的 fittingSize, 这种尺寸不能用于窗口布局
    var validFittingSize: NSSize? {
        layoutSubtreeIfNeeded()
        let size = fittingSize
        guard size.width.isFinite,
              size.height.isFinite,
              size.width > 0,
              size.height > 0 else {
            return nil
        }

        return size
    }
}
