import AppKit
import SwiftUI

@MainActor
final class DestructiveConfirmationPresenter {
    private weak var anchor: NSView?
    private var alert: NSAlert?
    private var presentationTask: Task<Void, Never>?

    func present(title: String, message: String, actionTitle: String, onConfirm: @escaping () -> Void) {
        presentationTask?.cancel()
        // 等 SwiftUI 控件的事件回调返回后再打开 sheet, 让原生按钮参与入场动画
        presentationTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            presentationTask = nil
            presentSheet(title: title, message: message, actionTitle: actionTitle, onConfirm: onConfirm)
        }
    }

    func dismiss() {
        presentationTask?.cancel()
        presentationTask = nil
        guard let alert else { return }
        self.alert = nil
        alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
    }

    fileprivate func bind(to anchor: NSView) {
        dismiss()
        self.anchor = anchor
    }

    fileprivate func unbind(from anchor: NSView) {
        guard self.anchor === anchor else { return }
        self.anchor = nil
        dismiss()
    }

    private func presentSheet(title: String, message: String, actionTitle: String, onConfirm: @escaping () -> Void) {
        guard let window = anchor?.window, window.isVisible, window.attachedSheet == nil else {
            dismiss()
            return
        }

        let alert = Self.makeAlert(title: title, message: message, actionTitle: actionTitle)
        self.alert = alert
        alert.beginSheetModal(for: window) { [weak self, weak alert] response in
            guard let self, let alert, self.alert === alert else { return }
            self.alert = nil
            // NSAlert 的原生按钮返回各自的序号, .OK 仅由长按结束时发送
            if response == .OK {
                onConfirm()
            }
        }
    }

    private static func makeAlert(title: String, message: String, actionTitle: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message

        let confirm = alert.addButton(withTitle: String(localized: "common.action.hold-to-confirm \(actionTitle)"))
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        confirm.action = nil
        let cancel = alert.addButton(withTitle: String(localized: "common.action.cancel"))
        cancel.keyEquivalent = "\u{1B}"
        alert.layout()
        confirm.addSubview(HoldToConfirmButtonProgress(button: confirm) { [weak alert] in
            guard let sheet = alert?.window, let parent = sheet.sheetParent, parent.attachedSheet === sheet else { return }
            parent.endSheet(sheet, returnCode: .OK)
        })

        return alert
    }
}

extension View {
    func destructiveConfirmation(_ presenter: DestructiveConfirmationPresenter) -> some View {
        background { DestructiveConfirmationAnchor(presenter: presenter).allowsHitTesting(false) }
            .onDisappear { presenter.dismiss() }
    }
}

private struct DestructiveConfirmationAnchor: NSViewRepresentable {
    let presenter: DestructiveConfirmationPresenter

    func makeCoordinator() -> DestructiveConfirmationPresenter {
        presenter
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.bind(to: view)
        return view
    }

    func updateNSView(_: NSView, context _: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: DestructiveConfirmationPresenter) {
        coordinator.unbind(from: nsView)
    }
}
