import SwiftUI

struct ActivityStatusText: View {
    enum Effect: Equatable {
        case none
        case shimmer
        case ionizing(taskID: UUID)
    }

    enum Layout {
        case singleLine
        case wrapping(supplement: String?)
    }

    let text: String
    let tint: Color
    let effect: Effect
    var layout: Layout = .singleLine

    var body: some View {
        label
            .foregroundStyle(tint)
            .overlay {
                if effect == .shimmer {
                    ActivityStatusShimmer()
                        .mask {
                            label
                                .foregroundStyle(Color.white)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        }
                        .allowsHitTesting(false)
                }
            }
            .truncationMode(.tail)
            .anchorPreference(key: ActivityIonizationSourceKey.self, value: .bounds) { bounds in
                if case let .ionizing(taskID) = effect {
                    return [ActivityIonizationSource(taskID: taskID, bounds: bounds)]
                }
                return []
            }
    }

    @ViewBuilder private var label: some View {
        switch layout {
        case .singleLine:
            Text(text)
                .lineLimit(1)
        case let .wrapping(supplement):
            ActivityStatusLabelLayout(hasSupplement: supplement != nil) {
                Text(text)
                    .lineLimit(nil)
                Text(verbatim: " • ")
                    .hidden()
                    .overlay { Text(verbatim: supplement == nil ? "" : " • ") }
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .clipped()
                Text(supplement ?? "")
                    .lineLimit(1)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// 保留两段文字的视图身份, 首次显示附加信息或换行时仍能执行文字过渡
private struct ActivityStatusLabelLayout: Layout {
    let hasSupplement: Bool
    var supplementVisibility: Double

    init(hasSupplement: Bool) {
        self.hasSupplement = hasSupplement
        supplementVisibility = hasSupplement ? 1 : 0
    }

    var animatableData: Double {
        get { supplementVisibility }
        set { supplementVisibility = newValue }
    }

    func makeCache(subviews: Subviews) -> CGSize {
        subviews[2].sizeThatFits(.unspecified)
    }

    func updateCache(_ cache: inout CGSize, subviews: Subviews) {
        // 退场文字已变为空串, 保留原尺寸供文字过渡和换行布局使用
        if hasSupplement {
            cache = subviews[2].sizeThatFits(.unspecified)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CGSize) -> CGSize {
        frames(for: subviews, proposal: proposal, supplementSize: cache).reduce(CGRect.zero) { $0.union($1) }.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CGSize) {
        for (subview, frame) in zip(subviews, frames(for: subviews, proposal: proposal, supplementSize: cache)) {
            let origin = CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY)
            subview.place(at: origin, anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(for subviews: Subviews, proposal: ProposedViewSize, supplementSize: CGSize) -> [CGRect] {
        // 入场首帧就需要完整空间, 退场结束后再收起
        guard hasSupplement || supplementVisibility > 0 else {
            let primary = CGRect(origin: .zero, size: subviews[0].sizeThatFits(proposal))
            let trailing = CGRect(origin: CGPoint(x: primary.maxX, y: 0), size: .zero)
            return [primary, trailing, trailing]
        }
        let primary = CGRect(origin: .zero, size: subviews[0].sizeThatFits(.unspecified))
        let separator = CGRect(origin: CGPoint(x: primary.maxX, y: 0), size: subviews[1].sizeThatFits(.unspecified))
        let supplement = CGRect(origin: CGPoint(x: separator.maxX, y: 0), size: supplementSize)
        guard let width = proposal.width, supplement.maxX > width else { return [primary, separator, supplement] }

        let row = ProposedViewSize(width: width, height: nil)
        let first = CGRect(origin: .zero, size: subviews[0].sizeThatFits(row))
        let second = CGRect(x: 0, y: first.maxY + 2, width: width, height: supplementSize.height)
        return [first, .zero, second]
    }
}

// MARK: - 状态文字特效

extension View {
    func activityStatusParticles(cornerRadius: CGFloat) -> some View {
        // 在玻璃背景之前应用, 让粒子位于背景之上和文字之下
        backgroundPreferenceValue(ActivityIonizationSourceKey.self) { sources in
            GeometryReader { geometry in
                let panelBounds = CGRect(origin: .zero, size: geometry.size)
                let emitters = sources.compactMap { source -> ActivityIonizationEmitter? in
                    let bounds = geometry[source.bounds]
                    let viewport = source.viewport.map { geometry[$0] } ?? panelBounds
                    guard bounds.intersects(viewport), bounds.intersects(panelBounds) else { return nil }
                    return ActivityIonizationEmitter(taskID: source.taskID, bounds: bounds)
                }
                if !emitters.isEmpty {
                    ActivityIonizationParticles(emitters: emitters)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .allowsHitTesting(false)
        }
    }

    func activityStatusParticleViewport() -> some View {
        transformAnchorPreference(key: ActivityIonizationSourceKey.self, value: .bounds) { sources, viewport in
            for index in sources.indices {
                sources[index].viewport = viewport
            }
        }
    }
}

private struct ActivityIonizationSource {
    let taskID: UUID
    let bounds: Anchor<CGRect>
    var viewport: Anchor<CGRect>?
}

private struct ActivityIonizationEmitter {
    let bounds: CGRect
    let seed: Int

    init(taskID: UUID, bounds: CGRect) {
        self.bounds = bounds
        // 每个任务用自己的标识生成随机序列, 滚动或增删其他任务不改变粒子相位
        seed = Int(UInt32(truncatingIfNeeded: taskID.hashValue)) * 12
    }
}

private struct ActivityIonizationSourceKey: PreferenceKey {
    static var defaultValue: [ActivityIonizationSource] {
        []
    }

    static func reduce(value: inout [ActivityIonizationSource], nextValue: () -> [ActivityIonizationSource]) {
        value.append(contentsOf: nextValue())
    }
}

private struct ActivityIonizationParticles: View {
    let emitters: [ActivityIonizationEmitter]
    @State private var startedAt = Date()

    var body: some View {
        // 粒子由面板统一绘制, 避免被任务行或滚动区域裁剪, 没有发射源时移除时间线
        TimelineView(.animation) { timeline in
            let elapsed = timeline.date.timeIntervalSince(startedAt)
            Canvas { context, _ in
                context.addFilter(.shadow(color: Color.orange.opacity(0.9), radius: 4.0 / 3))
                context.addFilter(.shadow(color: Color.orange.opacity(0.5), radius: 4))
                for emitter in emitters {
                    for index in 0 ..< 12 {
                        let seed = emitter.seed + index
                        let age = elapsed / 1.1 + ActivityIonizationNoise.value(seed, seed: 7331)
                        let life = age - floor(age)
                        let angle = ActivityIonizationNoise.value(seed, seed: Int(floor(age))) * 2 * .pi
                        let origin = (ActivityIonizationNoise.value(seed, seed: 3) - 0.5) * 140
                        let x = emitter.bounds.midX + origin + cos(angle) * 40 * life
                        let y = emitter.bounds.midY + sin(angle) * 30 * life
                        var particleContext = context
                        particleContext.opacity = 1 - life
                        particleContext.fill(
                            Path(ellipseIn: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3)),
                            with: .color(Color.orange)
                        )
                    }
                }
            }
        }
    }
}

private enum ActivityIonizationNoise {
    static func value(_ index: Int, seed: Int) -> Double {
        let value = sin(Double(index + 1) * 127.1 + Double(seed) * 311.7) * 43758.5453
        return value - floor(value)
    }
}

private struct ActivityStatusShimmer: View {
    @State private var startedAt = Date()

    var body: some View {
        // 动画只覆盖文字绘制区域, 不占布局空间, 隐藏时移除时间线
        GeometryReader { geometry in
            TimelineView(.animation) { timeline in
                let elapsed = timeline.date.timeIntervalSince(startedAt)
                let progress = elapsed.truncatingRemainder(dividingBy: 2.2) / 2.2
                let width = geometry.size.width * 0.4

                LinearGradient(
                    colors: [Color.clear, Color.white, Color.clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: width)
                .offset(x: (geometry.size.width + width) * progress - width)
            }
        }
    }
}

// MARK: - 摘要换行与截断

/// 附加信息放不下时整体换行, 避免分隔点单独留在行首或行尾
struct ActivitySummaryText: View {
    let components: [String]
    var primaryLineLimit: Int?
    var primaryTruncationMode: Text.TruncationMode = .tail
    var supplementaryLineLimit: Int?
    var singleLineWidthReserve: CGFloat = 0
    var usesWrappedLayout: Binding<Bool>?
    var primaryHelp: String?

    var body: some View {
        if usesWrappedLayout?.wrappedValue == true {
            wrappedContent
        } else {
            ViewThatFits(in: .horizontal) {
                singleLineContent
                    .fixedSize()
                    .padding(.trailing, singleLineWidthReserve)
                wrappedContent
                    // 只在换行布局被选中后锁定, 不让候选布局的预先测量改变状态
                    .onAppear {
                        usesWrappedLayout?.wrappedValue = true
                    }
            }
        }
    }

    @ViewBuilder private var singleLineContent: some View {
        if let primaryHelp, let primary = components.first {
            HStack(spacing: 0) {
                Text(primary).help(primaryHelp)
                if components.count > 1 {
                    Text(" • " + components.dropFirst().joined(separator: " • "))
                }
            }
        } else {
            Text(components.joined(separator: " • "))
        }
    }

    @ViewBuilder private func componentText(_ component: String, index: Int) -> some View {
        if index == 0, let primaryHelp {
            Text(component).help(primaryHelp)
        } else {
            Text(component)
        }
    }

    private var wrappedContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(components.enumerated()), id: \.offset) { index, component in
                componentText(component, index: index)
                    .lineLimit(index == 0 ? primaryLineLimit : supplementaryLineLimit)
                    .truncationMode(index == 0 ? primaryTruncationMode : .tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
