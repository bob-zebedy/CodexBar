import AppKit
import QuartzCore

/// 所有屏幕共享同一运动周期, 新窗口直接加入当前进度
final class TaskGlowMotionClock {
    private static let standardCycleDuration = TaskGlowAnimationTiming.cycleDuration
    private(set) var cycleDuration = standardCycleDuration
    private var isRunning = false
    private var startedAt: CFTimeInterval?

    func setAnimationSpeed(_ speed: TaskGlowAnimationSpeed) {
        let duration = Self.standardCycleDuration * speed.durationMultiplier
        guard duration != cycleDuration else { return }
        // 改速时保留当前周期进度, 各屏幕仍共享同一出发时间
        if let startedAt {
            let now = CACurrentMediaTime()
            self.startedAt = now - (now - startedAt) / cycleDuration * duration
        }
        cycleDuration = duration
    }

    func setRunning(_ running: Bool) {
        guard isRunning != running else { return }
        isRunning = running
        startedAt = nil
    }

    func restart(at time: CFTimeInterval) {
        isRunning = true
        startedAt = time
    }

    func startTime() -> CFTimeInterval {
        if let startedAt {
            return startedAt
        }
        let time = CACurrentMediaTime()
        startedAt = time
        return time
    }
}

final class TaskGlowPanel: NSPanel {
    let indicatorView: TaskGlowView
    private let screenFrame: NSRect

    override var canBecomeKey: Bool {
        false
    }

    override var canBecomeMain: Bool {
        false
    }

    init(screen: NSScreen, position: TaskGlowPosition, motionClock: TaskGlowMotionClock) {
        screenFrame = screen.frame
        let geometry = TaskGlowGeometry(screenFrame: screenFrame, position: position)
        indicatorView = TaskGlowView(geometry: geometry, scale: screen.backingScaleFactor, motionClock: motionClock)
        super.init(contentRect: geometry.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = NSColor.clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isFloatingPanel = true
        // iTerm2 等 App 的顶部窗口使用 statusBar + 1, 光带必须在其上方才能露出菜单栏顶边
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        // 非激活面板跨 Space 和全屏显示, 不加入窗口循环或抢走当前 App 的焦点
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        animationBehavior = .none
        contentView = indicatorView
    }

    func setPosition(_ position: TaskGlowPosition) {
        let geometry = TaskGlowGeometry(screenFrame: screenFrame, position: position)
        indicatorView.setPath(geometry.path)
        setFrameOrigin(geometry.frame.origin)
    }
}

/// 光带按屏幕全宽绘制, 顶部的刘海会遮住经过它的那一段
struct TaskGlowGeometry {
    static let lineWidth: CGFloat = 3
    let frame: NSRect
    let path: CGPath

    init(screenFrame: NSRect, position: TaskGlowPosition) {
        frame = screenFrame.divided(atDistance: 12, from: position == .top ? .maxYEdge : .minYEdge).slice
        let inset = Self.lineWidth / 2
        let y = position == .top ? frame.height - inset : inset
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: y))
        path.addLine(to: CGPoint(x: frame.width, y: y))
        self.path = path
    }
}

final class TaskGlowView: NSView {
    private let trackLayer = CAShapeLayer()
    private let lightLayer = CALayer()
    private var lightSegments: [CAShapeLayer] = []
    static let visibilityDuration = 0.24
    private static let segmentsPerSide = 32
    private static let stationaryColorAlpha: CGFloat = 0.9
    private let convergencePoint = 0.5
    private let motionClock: TaskGlowMotionClock
    private var presentationState: TaskGlowState?
    private var terminalPresentation: TaskGlowTerminalPresentation?
    private var contentState: TaskGlowState?
    private var transitionTask: Task<Void, Never>?
    private var repeatsMotion = true
    private var playback: TaskGlowPlayback?
    private var glowAppearance = TaskGlowAppearance()

    init(
        geometry: TaskGlowGeometry,
        scale: CGFloat,
        motionClock: TaskGlowMotionClock
    ) {
        self.motionClock = motionClock
        super.init(frame: NSRect(origin: .zero, size: geometry.frame.size))
        wantsLayer = true
        layer?.opacity = 0
        trackLayer.frame = bounds
        trackLayer.fillColor = nil
        trackLayer.lineWidth = TaskGlowGeometry.lineWidth
        trackLayer.contentsScale = scale
        trackLayer.shadowRadius = 4
        trackLayer.shadowOffset = .zero
        lightLayer.frame = bounds
        lightLayer.shadowOpacity = 0.8
        lightLayer.shadowRadius = 4
        lightLayer.shadowOffset = .zero
        layer?.addSublayer(trackLayer)
        layer?.addSublayer(lightLayer)
        // 嵌套描边让渐变沿弧长移动, 重叠区域避免相邻短线的抗锯齿接缝
        for _ in 0 ..< Self.segmentsPerSide * 2 {
            let segment = CAShapeLayer()
            segment.frame = bounds
            segment.fillColor = nil
            segment.lineWidth = TaskGlowGeometry.lineWidth
            segment.contentsScale = scale
            lightLayer.addSublayer(segment)
            lightSegments.append(segment)
        }
        setPath(geometry.path)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setPath(_ path: CGPath) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.path = path
        for segment in lightSegments {
            segment.path = path
        }
        CATransaction.commit()
    }

    private var hasArtwork: Bool {
        contentState != nil && (layer?.presentation()?.opacity ?? layer?.opacity ?? 0) > 0.001
    }

    var interruptionDelay: TimeInterval {
        guard hasArtwork else { return 0 }
        let distance: CGFloat = if !trackLayer.isHidden {
            0.5
        } else {
            lightSegments.map { segment in
                let current = segment.presentation() ?? segment
                return max(abs(current.strokeStart - convergencePoint), abs(current.strokeEnd - convergencePoint))
            }.max() ?? 0
        }
        return max(0.001, Double(distance) * TaskGlowAnimationTiming.edgeTraversalDuration) + TaskGlowAnimationTiming.transitionGap
    }

    // MARK: - 任务状态与预览切换

    func update(
        state: TaskGlowState,
        appearance glowAppearance: TaskGlowAppearance,
        terminalPresentation: TaskGlowTerminalPresentation? = nil,
        repeatsMotion: Bool = true,
        playback: TaskGlowPlayback? = nil
    ) {
        let previousAppearance = applyAppearance(glowAppearance, state: state)
        let changesPlayback = self.playback?.id != playback?.id
        self.playback = playback
        if !changesPlayback, presentationState == state, self.terminalPresentation == terminalPresentation, self.repeatsMotion == repeatsMotion {
            refreshStableAppearance(state, previous: previousAppearance)
            return
        }
        let continuesRunning = !changesPlayback && presentationState == .running && state == .running
        let continuesTerminal = !changesPlayback && presentationState == state && self.terminalPresentation != nil && terminalPresentation != nil
        // 同色提示延长时保留尚未完成的展开, 收尾会读取最新的淡出期限
        if continuesTerminal, transitionTask != nil {
            self.terminalPresentation = terminalPresentation
            return
        }
        let terminalOpacity = continuesTerminal ? (trackLayer.presentation() ?? trackLayer).opacity : nil
        let hasArtwork = hasArtwork
        presentationState = state
        self.terminalPresentation = terminalPresentation
        self.repeatsMotion = repeatsMotion
        transitionTask?.cancel()
        transitionTask = nil
        freezeArtwork()
        if state != .hidden {
            contentState = state
            animateVisibility(to: Float(glowAppearance.brightness))
        }

        if continuesRunning {
            showStable(.running)
            return
        }

        if let terminalOpacity {
            showStable(state, initialTerminalOpacity: terminalOpacity)
            return
        }

        if let terminalPresentation,
           Date().timeIntervalSince(terminalPresentation.startedAt) >= terminalPresentation.entranceDuration {
            showStable(state)
            return
        }

        transitionTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await transition(to: state, hasArtwork: hasArtwork, playback: changesPlayback ? playback : nil)
                transitionTask = nil
            } catch {
                return
            }
        }
    }

    private func transition(to state: TaskGlowState, hasArtwork: Bool, playback: TaskGlowPlayback?) async throws {
        if hasArtwork {
            let duration = animateExtent(expanded: false)
            // 预览切换共享收回期限, 避免不同屏幕分别开始计时
            let wait = playback.map { max(0, $0.mediaStart - CACurrentMediaTime()) } ?? duration
            try await Task.sleep(for: .seconds(wait))
            try Task.checkCancellation()
        }
        if state == .hidden {
            contentState = nil
            animateVisibility(to: 0)
            try await Task.sleep(for: .seconds(Self.visibilityDuration))
            try Task.checkCancellation()
            return
        }
        let delay = playback.map { max(0, $0.mediaStart - CACurrentMediaTime()) }
            ?? (hasArtwork ? TaskGlowAnimationTiming.transitionGap : 0)
        try await Task.sleep(for: .seconds(delay))
        try Task.checkCancellation()
        if state == .running {
            showStable(.running)
            fadeInMovingLight()
        } else {
            setCollapsedColor(state.color(in: glowAppearance))
            let duration = animateExtent(expanded: true)
            try await Task.sleep(for: .seconds(duration))
            try Task.checkCancellation()
            showStable(state)
        }
    }

    private func applyAppearance(_ appearance: TaskGlowAppearance, state: TaskGlowState) -> TaskGlowAppearance {
        let previous = glowAppearance
        glowAppearance = appearance
        if previous.brightness != appearance.brightness, state != .hidden {
            animateVisibility(to: Float(appearance.brightness))
        }
        return previous
    }

    private func refreshStableAppearance(_ state: TaskGlowState, previous: TaskGlowAppearance) {
        guard state != .hidden, transitionTask == nil,
              previous.colors != glowAppearance.colors || previous.animationSpeed != glowAppearance.animationSpeed else { return }
        showStable(state)
    }

    /// 面板等待实际收回和淡出结束, 不用独立计时器提前移除仍可见的光带
    func waitForDismissal() async -> Bool {
        await transitionTask?.value
        return !Task.isCancelled && presentationState == .hidden && transitionTask == nil
    }

    func stopAnimating() {
        transitionTask?.cancel()
        transitionTask = nil
        stopArtworkAnimations()
        layer?.removeAllAnimations()
    }

    // MARK: - 光带外观与动画衔接

    private struct SegmentAppearance {
        let start: CGFloat
        let end: CGFloat
        let color: CGColor?
    }

    /// 移除动画前先保留屏幕上实际显示的这一帧, 避免中途换目标时跳到旧动画的终点
    private func freezeArtwork() {
        let usesTrack = !trackLayer.isHidden
        let track = trackLayer.presentation() ?? trackLayer
        let light = lightLayer.presentation() ?? lightLayer
        let opacity = usesTrack ? track.opacity : light.opacity
        let appearances = lightSegments.enumerated().map { index, segment -> SegmentAppearance in
            if usesTrack {
                return SegmentAppearance(
                    start: index < Self.segmentsPerSide ? 0 : convergencePoint,
                    end: index < Self.segmentsPerSide ? convergencePoint : 1,
                    color: distributedColor(track.strokeColor)
                )
            }
            let current = segment.presentation() ?? segment
            return SegmentAppearance(start: current.strokeStart, end: current.strokeEnd, color: current.strokeColor)
        }
        let shadowColor = usesTrack ? track.shadowColor : light.shadowColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stopArtworkAnimations()
        trackLayer.isHidden = true
        lightLayer.isHidden = false
        lightLayer.opacity = opacity
        lightLayer.shadowColor = shadowColor
        for (segment, appearance) in zip(lightSegments, appearances) {
            segment.strokeStart = appearance.start
            segment.strokeEnd = appearance.end
            segment.strokeColor = appearance.color
        }
        CATransaction.commit()
    }

    private func showStable(_ state: TaskGlowState, initialTerminalOpacity: Float? = nil) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stopArtworkAnimations()
        trackLayer.strokeStart = 0
        trackLayer.strokeEnd = 1
        trackLayer.strokeColor = state.color(in: glowAppearance).withAlphaComponent(Self.stationaryColorAlpha).cgColor
        trackLayer.shadowColor = state.color(in: glowAppearance).cgColor
        trackLayer.shadowOpacity = 0.8
        trackLayer.opacity = 1
        trackLayer.isHidden = state == .running
        lightLayer.isHidden = state != .running
        lightLayer.opacity = 1
        lightLayer.shadowColor = state.color(in: glowAppearance).cgColor
        if state == .running {
            configureMovingLight()
        } else if state == .waiting {
            let animation = CAKeyframeAnimation(keyPath: "opacity")
            animation.values = [1, 0, 0, 1]
            animation.keyTimes = [0, 0.45, 0.55, 1]
            animation.duration = 1.5 * glowAppearance.animationSpeed.durationMultiplier
            if !repeatsMotion, let playback {
                animation.beginTime = trackLayer.convertTime(playback.mediaStart + TaskGlowAnimationTiming.expansionDuration, from: nil)
            }
            animation.repeatCount = repeatsMotion ? .infinity : 2
            animation.timingFunctions = [
                CAMediaTimingFunction(name: .easeInEaseOut),
                CAMediaTimingFunction(name: .linear),
                CAMediaTimingFunction(name: .easeInEaseOut)
            ]
            trackLayer.add(animation, forKey: "breathe")
        } else if let terminalPresentation {
            animateTerminalFade(terminalPresentation, initialOpacity: initialTerminalOpacity)
        }
        CATransaction.commit()
    }

    private func animateTerminalFade(_ presentation: TaskGlowTerminalPresentation, initialOpacity: Float?) {
        trackLayer.opacity = 0
        let elapsed = max(0, Date().timeIntervalSince(presentation.startedAt))
        guard presentation.duration > elapsed else { return }
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        if presentation.holdDuration > 0 {
            var values: [Float] = [initialOpacity ?? 1]
            var times: [NSNumber] = [0]
            var timingFunctions: [CAMediaTimingFunction] = []
            if let initialOpacity, initialOpacity < 1 {
                let recovery = min(Self.visibilityDuration, presentation.holdDuration / 2)
                values.append(1)
                times.append(NSNumber(value: recovery / presentation.duration))
                timingFunctions.append(CAMediaTimingFunction(name: .easeInEaseOut))
            }
            animation.values = values + [1, 0]
            animation.keyTimes = times + [NSNumber(value: presentation.holdDuration / presentation.duration), 1]
            animation.timingFunctions = timingFunctions + [
                CAMediaTimingFunction(name: .linear),
                CAMediaTimingFunction(name: .easeInEaseOut)
            ]
        } else {
            animation.values = [initialOpacity ?? 1, 0]
            animation.keyTimes = [0, 1]
            animation.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut)]
        }
        animation.duration = presentation.duration
        animation.beginTime = trackLayer.convertTime(CACurrentMediaTime(), from: nil) - elapsed
        trackLayer.add(animation, forKey: "terminalFade")
    }

    private func configureMovingLight() {
        let span = min(0.336, max(0.096, 300 / bounds.width))
        let startTime = motionClock.startTime()
        var previousIntensity = 0.0
        for (index, segment) in lightSegments.enumerated() {
            let depth = index % Self.segmentsPerSide
            if depth == 0 {
                previousIntensity = 0
            }
            let position = (Double(depth) + 0.5) / Double(Self.segmentsPerSide)
            let intensity = pow(sin(position * .pi / 2), 2)
            let color = glowAppearance.color(for: .running)
            let tint = color.blended(withFraction: pow(intensity, 8) * 0.8, of: NSColor.white) ?? color
            segment.strokeColor = tint.withAlphaComponent((intensity - previousIntensity) / (1 - previousIntensity)).cgColor
            previousIntensity = intensity
            let tailLength = span * (1 - Double(depth) / Double(Self.segmentsPerSide))
            let isLeft = index < Self.segmentsPerSide
            segment.strokeStart = convergencePoint
            segment.strokeEnd = convergencePoint
            animateEmission(segment, tailLength: tailLength, span: span, isLeft: isLeft, startTime: startTime)
        }
    }

    private func animateExtent(expanded: Bool) -> TimeInterval {
        let targets = lightSegments.indices.map { index in
            (
                start: expanded && index < Self.segmentsPerSide ? 0.0 : convergencePoint,
                end: expanded && index >= Self.segmentsPerSide ? 1.0 : convergencePoint
            )
        }
        let distance = zip(lightSegments, targets).map { segment, target in
            max(abs(segment.strokeStart - target.start), abs(segment.strokeEnd - target.end))
        }.max() ?? 0
        let duration = max(0.001, Double(distance) * TaskGlowAnimationTiming.edgeTraversalDuration)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (segment, target) in zip(lightSegments, targets) {
            animateValue(segment, keyPath: "strokeStart", from: segment.strokeStart, to: target.start, duration: duration)
            animateValue(segment, keyPath: "strokeEnd", from: segment.strokeEnd, to: target.end, duration: duration)
            segment.strokeStart = target.start
            segment.strokeEnd = target.end
        }
        CATransaction.commit()
        return duration
    }

    private func setCollapsedColor(_ color: NSColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stopArtworkAnimations()
        lightLayer.opacity = 1
        lightLayer.shadowColor = color.cgColor
        for segment in lightSegments {
            segment.strokeStart = convergencePoint
            segment.strokeEnd = convergencePoint
            segment.strokeColor = distributedColor(color.withAlphaComponent(Self.stationaryColorAlpha).cgColor)
        }
        CATransaction.commit()
    }

    private func distributedColor(_ color: CGColor?) -> CGColor? {
        guard let color, let base = NSColor(cgColor: color) else { return color }
        let alpha = 1 - pow(1 - base.alphaComponent, 1 / Double(Self.segmentsPerSide))
        return base.withAlphaComponent(alpha).cgColor
    }

    private func animateVisibility(to opacity: Float) {
        guard let layer else { return }
        let current = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "visibility")
        layer.opacity = opacity
        animateValue(layer, keyPath: "opacity", from: current, to: opacity, duration: Self.visibilityDuration, key: "visibility")
        CATransaction.commit()
    }

    private func fadeInMovingLight() {
        animateValue(lightLayer, keyPath: "opacity", from: Float(0), to: Float(1), duration: 0.18)
    }

    private func animateValue(_ layer: CALayer, keyPath: String, from: Any?, to: Any?, duration: TimeInterval, key: String? = nil) {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: key ?? keyPath)
    }

    private func stopArtworkAnimations() {
        trackLayer.removeAllAnimations()
        lightLayer.removeAllAnimations()
        for segment in lightSegments {
            segment.removeAllAnimations()
        }
    }

    // MARK: - 往返运动与拖尾

    /// 各屏幕共享出发和掉头时刻, 回程拖尾完全收进中心后才开始下一轮
    private func animateEmission(_ segment: CAShapeLayer, tailLength: Double, span: Double, isLeft: Bool, startTime: CFTimeInterval) {
        let multiplier = glowAppearance.animationSpeed.durationMultiplier
        let halfCrossing = TaskGlowAnimationTiming.travelDuration / 2 * multiplier
        let offscreen = TaskGlowAnimationTiming.offscreenDuration * multiplier
        let outwardDuration = halfCrossing + offscreen
        let inwardDuration = halfCrossing + offscreen + TaskGlowAnimationTiming.centerRetractionDuration * multiplier
        let outward = emissionAnimation(
            waypoints: [(0, convergencePoint), (halfCrossing, 1), (outwardDuration, 1 + span)],
            tailLength: tailLength, isLeft: isLeft
        )
        let inward = emissionAnimation(
            waypoints: [
                (0, 1 + span), (offscreen, 1),
                (offscreen + halfCrossing, convergencePoint), (inwardDuration, convergencePoint - span)
            ],
            tailLength: tailLength, isLeft: isLeft
        )
        inward.beginTime = outwardDuration
        // 每个单程独立缓入缓出, 保证两端掉头都平滑
        let travel = CAAnimationGroup()
        travel.animations = [outward, inward]
        travel.duration = motionClock.cycleDuration
        travel.beginTime = segment.convertTime(startTime, from: nil)
        travel.repeatCount = repeatsMotion ? .infinity : 0
        segment.add(travel, forKey: "emission")
    }

    /// 在描边进入和离开屏幕的拐点插入关键帧, 屏幕外掉头时同时翻转拖尾方向
    private func emissionAnimation(
        waypoints: [(time: Double, head: Double)],
        tailLength: Double,
        isLeft: Bool
    ) -> CAAnimationGroup {
        let duration = waypoints.last!.time
        var times: [Double] = []
        var starts: [Double] = []
        var ends: [Double] = []
        for (from, to) in zip(waypoints, waypoints.dropFirst()) {
            let distance = to.head - from.head
            let tailOffset = distance > 0 ? -tailLength : tailLength
            let crossings = [convergencePoint, 1].flatMap { boundary in
                [0, tailOffset].map { (boundary - from.head - $0) / distance }
            }
            let progress = Array(Set([0.0, 1.0] + crossings.filter { $0 > 0 && $0 < 1 })).sorted()
            for fraction in progress {
                let time = from.time + (to.time - from.time) * fraction
                if times.last == time {
                    continue
                }
                let head = from.head + distance * fraction
                let tail = head + tailOffset
                let start = min(1, max(convergencePoint, min(head, tail)))
                let end = min(1, max(convergencePoint, max(head, tail)))
                times.append(time)
                starts.append(isLeft ? 1 - end : start)
                ends.append(isLeft ? 1 - start : end)
            }
        }
        let startAnimation = CAKeyframeAnimation(keyPath: "strokeStart")
        startAnimation.keyTimes = times.map { NSNumber(value: $0 / duration) }
        startAnimation.values = starts
        let endAnimation = CAKeyframeAnimation(keyPath: "strokeEnd")
        endAnimation.keyTimes = startAnimation.keyTimes
        endAnimation.values = ends
        let animation = CAAnimationGroup()
        animation.animations = [startAnimation, endAnimation]
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return animation
    }
}
