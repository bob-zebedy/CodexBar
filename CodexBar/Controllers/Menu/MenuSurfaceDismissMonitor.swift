import AppKit

/// 根据键盘, 鼠标和应用激活事件判断是否收起菜单
@MainActor
final class MenuSurfaceDismissMonitor {
    private let isPresented: () -> Bool
    private let windowProvider: () -> NSWindow?
    private let statusButtonProvider: () -> NSStatusBarButton?
    private let isPointInExtraSurface: (NSPoint) -> Bool
    private var localEventMonitor: Any?
    private var globalMouseEventMonitor: Any?
    private var appResignActiveObserver: NSObjectProtocol?
    private var workspaceActivateObserver: NSObjectProtocol?
    private var activeMenuSurfaceWindowResignKeyObserver: NSObjectProtocol?
    private var deferredWindowFocusTask: Task<Void, Never>?
    private var suppressActivationDismissTask: Task<Void, Never>?
    private var onDismiss: (() -> Void)?
    private var onLogShortcut: (() -> Void)?

    private var suppressesActivationDismiss: Bool {
        suppressActivationDismissTask != nil
    }

    init(
        isPresented: @escaping () -> Bool,
        windowProvider: @escaping () -> NSWindow?,
        statusButtonProvider: @escaping () -> NSStatusBarButton?,
        isPointInExtraSurface: @escaping (NSPoint) -> Bool = { _ in false }
    ) {
        self.isPresented = isPresented
        self.windowProvider = windowProvider
        self.statusButtonProvider = statusButtonProvider
        self.isPointInExtraSurface = isPointInExtraSurface
    }

    func install(
        onDismiss: @escaping () -> Void,
        onLogShortcut: (() -> Void)? = nil
    ) {
        remove()
        self.onDismiss = onDismiss
        self.onLogShortcut = onLogShortcut

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: Metrics.dismissEventMask) { [weak self] event in
            guard let self else {
                return event
            }

            if handleKeyEvent(event) {
                return nil
            }

            dismissIfNeeded(for: event)
            restabilizeActiveMenuSurfaceChromeAfterEvent()
            return event
        }

        globalMouseEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: Metrics.mouseDismissEventMask) { [weak self] _ in
            let screenPoint = NSEvent.mouseLocation
            Task { @MainActor [weak self, screenPoint] in
                self?.dismissIfNeeded(at: screenPoint)
            }
        }

        appResignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willResignActiveNotification,
            object: NSApplication.shared,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleDismissForActivationChange()
            }
        }

        workspaceActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // 激活通知可能早于状态按钮事件送达, 必须在进入 Task 前保存此次按下位置
            let mouseDownLocation = NSEvent.pressedMouseButtons & 0b11 != 0 ? NSEvent.mouseLocation : nil
            let activatedProcessIdentifier = (
                notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            )?.processIdentifier

            Task { @MainActor [weak self, activatedProcessIdentifier] in
                self?.dismissIfDifferentApplication(
                    processIdentifier: activatedProcessIdentifier,
                    mouseDownLocation: mouseDownLocation
                )
            }
        }

        installActiveMenuSurfaceWindowObserverAndFocus()
        deferredWindowFocusTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, isPresented() else {
                return
            }

            installActiveMenuSurfaceWindowObserverAndFocus()
        }
    }

    func remove() {
        onDismiss = nil
        onLogShortcut = nil
        deferredWindowFocusTask?.cancel()
        deferredWindowFocusTask = nil
        suppressActivationDismissTask?.cancel()
        suppressActivationDismissTask = nil
        removeEventMonitor(&localEventMonitor)
        removeEventMonitor(&globalMouseEventMonitor)
        removeObserver(&appResignActiveObserver)
        removeObserver(&workspaceActivateObserver, center: NSWorkspace.shared.notificationCenter)
        removeObserver(&activeMenuSurfaceWindowResignKeyObserver)
    }

    private func installActiveMenuSurfaceWindowObserverAndFocus() {
        installActiveMenuSurfaceWindowObserver()
        focusActiveMenuSurfaceWindow()
    }

    private func installActiveMenuSurfaceWindowObserver() {
        removeObserver(&activeMenuSurfaceWindowResignKeyObserver)
        guard let activeMenuSurfaceWindow = windowProvider() else {
            return
        }

        activeMenuSurfaceWindowResignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: activeMenuSurfaceWindow,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleDismissForActivationChange()
            }
        }
    }

    // MARK: - 应用切换与键盘焦点

    private nonisolated func scheduleDismiss() {
        Task { @MainActor [weak self] in
            self?.dismiss()
        }
    }

    private func scheduleDismissForActivationChange() {
        guard !suppressesActivationDismiss else {
            return
        }

        scheduleDismiss()
    }

    private func dismiss() {
        guard isPresented() else {
            return
        }

        onDismiss?()
    }

    private func dismissIfDifferentApplication(processIdentifier: pid_t?, mouseDownLocation: NSPoint?) {
        guard !suppressesActivationDismiss else {
            return
        }

        if let processIdentifier, processIdentifier == NSRunningApplication.current.processIdentifier {
            return
        }

        // 状态按钮的同一次点击由 mouseUp 切换, 不能被应用激活通知提前关闭
        if let mouseDownLocation, isPointInStatusButton(mouseDownLocation) {
            return
        }

        dismiss()
    }

    private func focusActiveMenuSurfaceWindow() {
        guard isPresented(),
              let activeMenuSurfaceWindow = windowProvider() else {
            return
        }

        // 原生 popover 借用键盘焦点, 强制激活 App 会触发全屏空间的失活关闭
        activeMenuSurfaceWindow.orderFrontRegardless()
        activeMenuSurfaceWindow.makeKey()
    }

    private func removeEventMonitor(_ monitor: inout Any?) {
        if let currentMonitor = monitor {
            NSEvent.removeMonitor(currentMonitor)
            monitor = nil
        }
    }

    private func removeObserver(
        _ observer: inout NSObjectProtocol?,
        center: NotificationCenter = .default
    ) {
        if let currentObserver = observer {
            center.removeObserver(currentObserver)
            observer = nil
        }
    }

    // MARK: - 快捷键与鼠标事件

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard isPresented(), event.type == .keyDown else {
            return false
        }

        if event.keyCode == Metrics.escapeKeyCode {
            dismiss()
            return true
        }

        if isExactCommandShortcut(event, keyCode: Metrics.logKeyCode) {
            onLogShortcut?()
            return true
        }

        if isCommandShortcut(event, keyCode: Metrics.tabKeyCode) {
            dismiss()
        } else if isCommandShortcut(event, keyCode: Metrics.spaceKeyCode) {
            suppressNextActivationDismiss()
        }

        return false
    }

    private func isCommandShortcut(_ event: NSEvent, keyCode: UInt16) -> Bool {
        let modifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return modifierFlags.contains(.command) && event.keyCode == keyCode
    }

    private func isExactCommandShortcut(_ event: NSEvent, keyCode: UInt16) -> Bool {
        let shortcutModifiers = event.modifierFlags.intersection(Metrics.shortcutModifierMask)
        return shortcutModifiers == .command && event.keyCode == keyCode
    }

    private func suppressNextActivationDismiss() {
        // Command-Space 会把焦点交给系统搜索, 短暂忽略这次焦点变化以免误关面板
        suppressActivationDismissTask?.cancel()
        suppressActivationDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Metrics.activationDismissSuppressionMilliseconds))
            guard let self, !Task.isCancelled else {
                return
            }

            suppressActivationDismissTask = nil
        }
    }

    private func dismissIfNeeded(for event: NSEvent) {
        guard isPresented(), isMouseDismissEvent(event) else {
            return
        }

        // 原生状态按钮收到的点击由 mouseUp 统一切换, 避免 mouseDown 先关闭后又重新打开
        if let buttonWindow = statusButtonProvider()?.window, event.window === buttonWindow {
            return
        }

        dismissIfNeeded(at: screenPoint(for: event))
    }

    private func dismissIfNeeded(at screenPoint: NSPoint) {
        guard isPresented() else {
            return
        }

        if isPointAllowed(screenPoint) {
            return
        }

        // 侧边面板有独立窗口, 点击其中的内容也算在菜单内
        dismiss()
    }

    private func isPointAllowed(_ screenPoint: NSPoint) -> Bool {
        isPointInMenuSurface(screenPoint)
            || isPointInStatusButton(screenPoint)
            || isPointInExtraSurface(screenPoint)
    }

    private func isMouseDismissEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            true
        default:
            false
        }
    }

    // MARK: - 面板外观与点击范围

    private func restabilizeActiveMenuSurfaceChromeAfterEvent() {
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, isPresented() else {
                return
            }

            stabilizeActiveMenuSurfaceChromeAppearance()
        }
    }

    private func stabilizeActiveMenuSurfaceChromeAppearance() {
        guard let rootView = windowProvider()?.contentView else {
            return
        }

        // AppKit 处理点击后可能重新激活背景的 NSVisualEffectView
        // 保持 inactive 状态, 避免背景忽明忽暗
        stabilizeVisualEffectViews(in: rootView)
    }

    private func stabilizeVisualEffectViews(in view: NSView) {
        if let visualEffectView = view as? NSVisualEffectView {
            visualEffectView.state = .inactive
            visualEffectView.isEmphasized = false
        }

        for subview in view.subviews {
            stabilizeVisualEffectViews(in: subview)
        }
    }

    private func screenPoint(for event: NSEvent) -> NSPoint {
        event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    private func isPointInMenuSurface(_ screenPoint: NSPoint) -> Bool {
        guard let activeMenuSurfaceWindow = windowProvider() else {
            return false
        }

        return activeMenuSurfaceWindow.frame.contains(screenPoint)
    }

    private func isPointInStatusButton(_ screenPoint: NSPoint) -> Bool {
        guard let button = statusButtonProvider(),
              let buttonWindow = button.window else {
            return false
        }

        // 系统会把状态栏窗口上下留白内的点击交给按钮, 点击区域不能只取 button.bounds
        let hitRect = buttonWindow.frame
        // 屏幕顶边也属于菜单栏入口, 保持左右边界不重叠相邻状态项
        return screenPoint.x >= hitRect.minX && screenPoint.x < hitRect.maxX
            && screenPoint.y >= hitRect.minY && screenPoint.y <= hitRect.maxY
    }

    private enum Metrics {
        static let mouseDismissEventMask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown
        ]
        static let dismissEventMask: NSEvent.EventTypeMask = mouseDismissEventMask.union(.keyDown)
        static let escapeKeyCode: UInt16 = 53
        static let tabKeyCode: UInt16 = 48
        static let spaceKeyCode: UInt16 = 49
        static let logKeyCode: UInt16 = 37
        static let shortcutModifierMask: NSEvent.ModifierFlags = [
            .command,
            .control,
            .option,
            .shift
        ]
        static let activationDismissSuppressionMilliseconds: UInt64 = 600
    }
}
