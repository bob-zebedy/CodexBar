import AppKit
import SwiftUI

/// 日志持续写入本地, 窗口打开后才开始读取
@MainActor
final class LogWindowController: HostingWindowController {
    private var closeObserver: (any NSObjectProtocol)?
    private let viewModel: AppServerLogViewModel
    private let mainPanelSettings: MainPanelSettings

    init(
        mainPanelSettings: MainPanelSettings,
        viewModel: AppServerLogViewModel = AppServerLogViewModel(storage: .shared),
        screenProvider: @escaping () -> NSScreen?
    ) {
        self.viewModel = viewModel
        self.mainPanelSettings = mainPanelSettings
        super.init(screenProvider: screenProvider)
    }

    override func open() {
        super.open()
        viewModel.start()
    }

    override func makeWindow() -> NSWindow {
        let hostingController = NSHostingController(rootView: LogView(viewModel: viewModel, mainPanelSettings: mainPanelSettings))

        let window = AuxiliaryHostingWindow(contentViewController: hostingController)
        window.title = String(localized: "log.window.title")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.contentMinSize = Metrics.minimumContentSize
        window.setContentSize(Metrics.defaultContentSize)
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.viewModel.stop() }
        }
        return window
    }

    private enum Metrics {
        static let minimumContentSize = NSSize(width: 640, height: 480)
        static let defaultContentSize = NSSize(width: 900, height: 680)
    }
}
