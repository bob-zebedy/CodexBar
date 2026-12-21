import AppKit

/// 快速开合菜单时取消上一次动画的收尾任务, 避免旧的淡出回调关掉刚打开的面板
@MainActor
final class MenuSurfaceFadeCoordinator {
    private let contentViewProvider: () -> NSView?
    private let closeActiveMenuSurface: () -> Void
    private var completionTask: Task<Void, Never>?

    init(
        contentViewProvider: @escaping () -> NSView?,
        closeActiveMenuSurface: @escaping () -> Void
    ) {
        self.contentViewProvider = contentViewProvider
        self.closeActiveMenuSurface = closeActiveMenuSurface
    }

    func cancel() {
        completionTask?.cancel()
        completionTask = nil
    }

    func prepareForFadeIn() {
        contentView?.alphaValue = 0
        contentView?.window?.alphaValue = 0
        WindowAppearanceTransition.setSnapshotAlpha(in: contentView?.window, to: 0)
    }

    func resetAlpha() {
        contentView?.alphaValue = 1
        contentView?.window?.alphaValue = 1
        WindowAppearanceTransition.setSnapshotAlpha(in: contentView?.window, to: 1)
    }

    func fadeIn(duration: TimeInterval, completion: @escaping () -> Void) {
        cancel()
        guard duration > 0 else {
            resetAlpha()
            completion()
            return
        }
        fade(to: 1, duration: duration)

        completionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000)))
            guard let self, !Task.isCancelled else {
                return
            }

            resetAlpha()
            completionTask = nil
            completion()
        }
    }

    func fadeOut(duration: TimeInterval, completion: @escaping () -> Void) -> Bool {
        cancel()
        guard let contentView else {
            return false
        }
        let activeMenuSurfaceWindow = contentView.window
        fade(to: 0, duration: duration)

        completionTask = Task { @MainActor [weak self, weak contentView, weak activeMenuSurfaceWindow] in
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000)))
            guard let self, !Task.isCancelled else {
                return
            }

            closeActiveMenuSurface()
            contentView?.alphaValue = 1
            activeMenuSurfaceWindow?.alphaValue = 1
            completionTask = nil
            completion()
        }

        return true
    }

    private var contentView: NSView? {
        contentViewProvider()
    }

    private func fade(to alpha: CGFloat, duration: TimeInterval) {
        guard let contentView else {
            return
        }

        let activeMenuSurfaceWindow = contentView.window
        if alpha == 1 {
            activeMenuSurfaceWindow?.alphaValue = 0
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            activeMenuSurfaceWindow?.animator().alphaValue = alpha
            contentView.animator().alphaValue = alpha
            WindowAppearanceTransition.fadeSnapshots(in: activeMenuSurfaceWindow, to: alpha)
        }
    }
}
