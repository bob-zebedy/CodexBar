import AppKit
import SwiftUI

@MainActor
final class HoldToConfirmButtonOverlay: NSView {
    private static let clock = SuspendingClock()
    private static let frameInterval = Duration.milliseconds(16)
    private static let crossfadeDuration = Duration.milliseconds(130)
    private static let completedCheckmarkDuration = Duration.milliseconds(80)
    private static let checkmarkSize: CGFloat = 18

    private let onConfirm: () -> Void
    private weak var button: NSButton?
    private let filledButton: NSButton
    private let filledTitle: NSAttributedString
    private let clipView = NSView()
    private let checkmarkState: ConfirmationCheckmarkState
    private let confirmationMark: NSHostingView<ConfirmationCheckmark>
    private var press = HoldToConfirmPress()
    private var progressTask: Task<Void, Never>?

    init(button: NSButton, onConfirm: @escaping () -> Void) {
        self.button = button
        self.onConfirm = onConfirm
        let checkmarkState = ConfirmationCheckmarkState()
        self.checkmarkState = checkmarkState
        confirmationMark = NSHostingView(rootView: ConfirmationCheckmark(state: checkmarkState))
        filledButton = NSButton(title: button.title, target: nil, action: nil)
        filledTitle = NSAttributedString(string: button.title, attributes: [
            .font: button.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize(for: button.controlSize)),
            .foregroundColor: NSColor.white
        ])
        super.init(frame: button.bounds)

        autoresizingMask = [.width, .height]
        filledButton.bezelStyle = button.bezelStyle
        filledButton.controlSize = button.controlSize
        filledButton.isBordered = button.isBordered
        filledButton.frame = bounds
        filledButton.bezelColor = NSColor.systemRed.blended(withFraction: 0.2, of: .black) ?? .systemRed
        filledButton.attributedTitle = filledTitle

        confirmationMark.sizingOptions = []
        confirmationMark.frame = CGRect(
            x: (bounds.width - Self.checkmarkSize) / 2,
            y: (bounds.height - Self.checkmarkSize) / 2,
            width: Self.checkmarkSize,
            height: Self.checkmarkSize
        )
        confirmationMark.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        filledButton.addSubview(confirmationMark)

        clipView.wantsLayer = true
        clipView.layer?.masksToBounds = true
        clipView.isHidden = true
        clipView.addSubview(filledButton)
        addSubview(clipView)

        let gesture = NSPressGestureRecognizer(target: self, action: #selector(handlePress))
        gesture.minimumPressDuration = 0
        gesture.allowableMovement = .greatestFiniteMagnitude
        button.gestureRecognizers = [gesture]
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func hitTest(_: NSPoint) -> NSView? {
        // 覆盖层只负责绘制进度, 鼠标事件仍交给原按钮
        nil
    }

    override func layout() {
        super.layout()
        filledButton.frame = bounds
        updateClip()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            resetHoldProgress()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    // MARK: - 长按与确认反馈

    @objc private func handlePress(_ gesture: NSPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            beginHold()
        case .changed:
            if !bounds.contains(gesture.location(in: self)) {
                releaseHold()
            }
        case .ended, .cancelled, .failed:
            releaseHold()
        default:
            break
        }
    }

    private func beginHold() {
        guard press.begin(at: Self.clock.now) else { return }
        updateClip()
        guard progressTask == nil else { return }
        progressTask = Task { @MainActor [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.progressTask = nil
                }
            }
            do {
                while !Task.isCancelled, self?.advancePress() == true {
                    try await Self.clock.sleep(for: Self.frameInterval)
                }
                guard !Task.isCancelled, self?.press.hasCompletedHold == true,
                      let checkmarkAnimation = self?.showConfirmationFeedback() else { return }

                let feedbackStartedAt = Self.clock.now
                while !Task.isCancelled, self?.advanceCrossfade(startedAt: feedbackStartedAt) == true {
                    try await Self.clock.sleep(for: Self.frameInterval)
                }
                var completion = checkmarkAnimation.makeAsyncIterator()
                guard await completion.next() != nil else { return }
                try await Self.clock.sleep(for: Self.completedCheckmarkDuration)
                guard !Task.isCancelled, let self else { return }
                onConfirm()
            } catch {
                return
            }
        }
    }

    private func advancePress() -> Bool {
        let time = Self.clock.now
        // 按住期间窗口可能失焦或错过松手事件, 每帧核对实际按键和指针位置
        if press.isHolding, !isPointerHoldingButton {
            press.release(at: time)
        }

        let needsMoreFrames = press.advance(at: time)
        updateClip()
        return needsMoreFrames
    }

    private var isPointerHoldingButton: Bool {
        guard let window, window.isKeyWindow, NSEvent.pressedMouseButtons & 1 != 0 else { return false }
        return bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    private func releaseHold() {
        press.release(at: Self.clock.now)
    }

    private func showConfirmationFeedback() -> AsyncStream<Void> {
        button?.imagePosition = .imageOnly
        filledButton.highlight(true)
        confirmationMark.alphaValue = 0

        let (completion, continuation) = AsyncStream<Void>.makeStream()
        withAnimation(.easeInOut(duration: 0.26), completionCriteria: .removed) {
            checkmarkState.isVisible = true
        } completion: {
            continuation.yield()
            continuation.finish()
        }
        return completion
    }

    private func advanceCrossfade(startedAt: SuspendingClock.Instant) -> Bool {
        let fraction = min(startedAt.duration(to: Self.clock.now) / Self.crossfadeDuration, 1)
        let opacity = fraction * fraction * (3 - 2 * fraction)
        let title = NSMutableAttributedString(attributedString: filledTitle)
        title.addAttribute(
            .foregroundColor,
            value: NSColor.white.withAlphaComponent(1 - opacity),
            range: NSRange(location: 0, length: title.length)
        )
        filledButton.attributedTitle = title
        confirmationMark.alphaValue = opacity
        return fraction < 1
    }

    private func resetHoldProgress() {
        progressTask?.cancel()
        progressTask = nil
        press = HoldToConfirmPress()
        checkmarkState.isVisible = false
        confirmationMark.alphaValue = 1
        button?.imagePosition = .noImage
        filledButton.attributedTitle = filledTitle
        filledButton.highlight(false)
        updateClip()
    }

    private func updateClip() {
        let progress = press.progress
        clipView.frame = CGRect(x: 0, y: 0, width: bounds.width * progress, height: bounds.height)
        clipView.isHidden = progress == 0
    }
}

@MainActor
@Observable
private final class ConfirmationCheckmarkState {
    var isVisible = false
}

private struct ConfirmationCheckmark: View {
    let state: ConfirmationCheckmarkState

    var body: some View {
        Group {
            if #available(macOS 26.0, *) {
                Image(systemName: "checkmark")
                    .font(.system(size: 16, weight: .bold))
                    .symbolEffect(.drawOn, options: .speed(2), isActive: !state.isVisible)
            } else {
                ConfirmationCheckmarkStroke()
                    .trim(from: 0, to: state.isVisible ? 1 : 0)
                    .stroke(style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }
        }
        .foregroundStyle(.white)
    }
}

private nonisolated struct ConfirmationCheckmarkStroke: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX + rect.width * 0.14, y: rect.minY + rect.height * 0.52))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.38, y: rect.minY + rect.height * 0.75))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.86, y: rect.minY + rect.height * 0.25))
        }
    }
}

// MARK: - 长按与回退进度

struct HoldToConfirmPress {
    private enum Phase {
        case ready
        case holding(SuspendingClock.Instant)
        case retracting(startedAt: SuspendingClock.Instant, initialProgress: Double)
        case holdCompleted
    }

    private static let holdDuration = Duration.seconds(1)
    private static let retractionDuration = Duration.milliseconds(140)
    private var phase = Phase.ready
    private(set) var progress = 0.0

    var isHolding: Bool {
        guard case .holding = phase else { return false }
        return true
    }

    var hasCompletedHold: Bool {
        guard case .holdCompleted = phase else { return false }
        return true
    }

    mutating func begin(at time: SuspendingClock.Instant) -> Bool {
        switch phase {
        case .ready:
            break
        case let .retracting(startedAt, initialProgress):
            progress = Self.retractionProgress(from: initialProgress, startedAt: startedAt, at: time)
        case .holding, .holdCompleted:
            return false
        }
        // 回退途中再次按下时从剩余进度继续, 反推起点以保持填充速度
        let retainedDuration = Self.holdDuration * progress
        phase = .holding(time.advanced(by: .zero - retainedDuration))
        return true
    }

    mutating func release(at time: SuspendingClock.Instant) {
        guard isHolding else { return }
        phase = progress > 0 ? .retracting(startedAt: time, initialProgress: progress) : .ready
    }

    /// 返回是否还需要更新进度
    mutating func advance(at time: SuspendingClock.Instant) -> Bool {
        switch phase {
        case let .holding(startedAt):
            let elapsed = startedAt.duration(to: time)
            if elapsed >= Self.holdDuration {
                phase = .holdCompleted
                progress = 1
                return false
            }
            progress = max(elapsed / Self.holdDuration, 0)
            return true
        case let .retracting(startedAt, initialProgress):
            progress = Self.retractionProgress(from: initialProgress, startedAt: startedAt, at: time)
            if progress == 0 {
                phase = .ready
                return false
            }
            return true
        case .ready, .holdCompleted:
            return false
        }
    }

    private static func retractionProgress(
        from initialProgress: Double,
        startedAt: SuspendingClock.Instant,
        at time: SuspendingClock.Instant
    ) -> Double {
        let elapsedFraction = startedAt.duration(to: time) / retractionDuration
        return initialProgress * (1 - min(max(elapsedFraction, 0), 1))
    }
}
