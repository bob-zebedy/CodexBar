import AppKit
import SwiftUI

nonisolated enum OpenSourceLicense: String, CaseIterable, Sendable {
    case codexBar = "LICENSE"
    case thirdParty = "ThirdPartyLicenses.txt"

    @concurrent func load(bundle: Bundle = .main) async throws -> String {
        guard let url = bundle.url(forResource: rawValue, withExtension: nil) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try String(contentsOf: url, encoding: .utf8)
    }
}

struct OpenSourceLicensesView: View {
    let bundle: Bundle
    @State private var selectedLicense = OpenSourceLicense.codexBar

    init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    var body: some View {
        VStack(spacing: 12) {
            Picker("licenses.category.title", selection: $selectedLicense) {
                Text(verbatim: "CodexBar")
                    .tag(OpenSourceLicense.codexBar)
                Text("licenses.tab.third-party")
                    .tag(OpenSourceLicense.thirdParty)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            LicenseDocumentView(license: selectedLicense, bundle: bundle)
                .id(selectedLicense)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                }
        }
        .padding(16)
    }
}

private struct LicenseDocumentView: View {
    let license: OpenSourceLicense
    let bundle: Bundle
    @State private var loadResult: Result<String, any Error>?

    var body: some View {
        Group {
            switch loadResult {
            case let .success(text)?:
                LicenseTextView(text: text, license: license)
            case .failure?:
                Text("licenses.load-failed")
                    .foregroundStyle(.secondary)
            case nil:
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            if case .success? = loadResult {
                return
            }
            do {
                let loaded = try await license.load(bundle: bundle)
                try Task.checkCancellation()
                loadResult = .success(loaded)
            } catch is CancellationError {
            } catch {
                loadResult = .failure(error)
            }
        }
    }
}

final class LicenseTextScrollView: NSScrollView {
    init(text: String, license: OpenSourceLicense = .codexBar) {
        super.init(frame: .zero)
        hasVerticalScroller = true
        autohidesScrollers = true
        drawsBackground = true
        backgroundColor = .textBackgroundColor

        let textView = LicenseDocumentTextView(frame: NSRect(origin: .zero, size: contentSize))
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.displaysLinkToolTips = true
        textView.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        textView.allowsUndo = false
        textView.font = LicenseDocumentTextView.bodyFont
        textView.textColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 16, height: 16)
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(width: contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.configure(text: text, license: license)
        documentView = textView
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func layout() {
        super.layout()
        guard let textView = documentView as? NSTextView else { return }
        // NSTextView 会向下取整文字原点, 内边距同步取整以保持两侧对称
        let inset = NSSize(width: max(16, floor((contentSize.width - 600) / 2)), height: 16)
        if textView.textContainerInset != inset {
            textView.textContainerInset = inset
            textView.needsDisplay = true
        }
    }
}

private final class LicenseDocumentTextView: NSTextView {
    static let bodyFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let characterWidth = (" " as NSString).size(withAttributes: [.font: bodyFont]).width
    private var separatorRanges: [NSRange] = []
    private var originalText: String?

    private static let gplHeading = try? NSRegularExpression(pattern: #"(?m)^( {12,})(\S[^\r\n]*)$"#)

    /// 只识别生成脚本添加的组件头, 上游正文中的标题和分隔符保持原样
    private static let componentHeader = try? NSRegularExpression(
        pattern: #"(?m)^(?<title>[^\r\n]+)\n={8,}\n\nVersion: (?<version>[^\r\n]+)\nSource: (?<source>https://\S+)\nLicense: (?<license>https://\S+)\n\n"#
    )

    func configure(text: String, license: OpenSourceLicense) {
        let document = NSMutableAttributedString(string: text, attributes: [
            .font: Self.bodyFont,
            .foregroundColor: NSColor.textColor
        ])
        let source = text as NSString
        if license == .codexBar {
            let headings = Self.gplHeading?.matches(in: text, range: NSRange(location: 0, length: source.length)) ?? []
            for heading in headings {
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                document.addAttribute(.paragraphStyle, value: paragraph, range: source.paragraphRange(for: heading.range))
                // 抵消标题前导空格的显示宽度, 原文和复制内容仍保留这些空格
                document.addAttribute(.kern, value: -Self.characterWidth, range: heading.range(at: 1))
            }
        } else {
            originalText = text
            let headers = Self.componentHeader?.matches(in: text, range: NSRange(location: 0, length: source.length)) ?? []
            for (index, match) in headers.enumerated() {
                guard let header = Self.componentHeading(match, in: source, isFirst: index == 0) else { continue }
                let range = match.adjustingRanges(offset: document.length - source.length).range
                document.replaceCharacters(in: range, with: header)
                // 在链接和正文之间的空行绘制分隔线
                separatorRanges.append(NSRange(location: range.location + header.length - 1, length: 1))
            }
        }
        textStorage?.setAttributedString(document)
        needsDisplay = true
    }

    private static func componentHeading(_ match: NSTextCheckingResult, in source: NSString, isFirst: Bool) -> NSAttributedString? {
        func field(_ name: String) -> String {
            source.substring(with: match.range(withName: name))
        }
        guard let repository = URL(string: field("source")), let license = URL(string: field("license")) else { return nil }
        let title = field("title")
        let version = field("version")
        let name: String
        let detail: String
        let bundledPrefix = "Bundled with "
        if version.hasPrefix(bundledPrefix), let parent = title.range(of: " (", options: .backwards) {
            name = String(title[..<parent.lowerBound])
            detail = "(\(version.dropFirst(bundledPrefix.count)))"
        } else {
            name = title
            detail = "v\(version)"
        }

        let heading = NSMutableAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold),
            .foregroundColor: NSColor.textColor
        ])
        heading.append(NSAttributedString(string: "\u{2002}\(detail)\n", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor
        ]))
        let titleStyle = NSMutableParagraphStyle()
        titleStyle.alignment = .center
        titleStyle.paragraphSpacingBefore = isFirst ? 0 : 24
        titleStyle.paragraphSpacing = 6
        heading.addAttribute(.paragraphStyle, value: titleStyle, range: NSRange(location: 0, length: heading.length))

        let linkStyle = NSMutableParagraphStyle()
        linkStyle.alignment = .center
        linkStyle.paragraphSpacing = 6
        let linkStart = heading.length
        heading.append(NSAttributedString(string: "Repository", attributes: [.link: repository]))
        heading.append(NSAttributedString(string: "\u{2003}\u{2003}"))
        heading.append(NSAttributedString(string: "License", attributes: [.link: license]))
        heading.append(NSAttributedString(string: "\n\n"))
        heading.addAttributes([
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .paragraphStyle: linkStyle
        ], range: NSRange(location: linkStart, length: heading.length - linkStart))
        return heading
    }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        // 纯文本 NSTextView 复制时仍会请求 NSStringPboardType
        if type == .string || type.rawValue == "NSStringPboardType",
           let originalText, let textStorage, selectedRange() == NSRange(location: 0, length: textStorage.length) {
            return pasteboard.setString(originalText, forType: type)
        }
        return super.writeSelection(to: pasteboard, type: type)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let scrollView = enclosingScrollView
        let keepsTopEdge = scrollView?.contentView.bounds.minY == 0
        super.setFrameSize(newSize)
        guard keepsTopEdge, let scrollView else { return }
        // 保持顶部边缘, 避免 NSTextView 在宽度变化后把视口移到首行文字处
        scrollView.contentView.scroll(to: NSPoint(x: scrollView.contentView.bounds.minX, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let layoutManager, let textContainer else { return }
        let origin = textContainerOrigin
        let padding = textContainer.lineFragmentPadding
        for range in separatorRanges {
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let line = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
                .offsetBy(dx: origin.x, dy: origin.y)
            let divider = NSBezierPath()
            divider.move(to: NSPoint(x: origin.x + padding, y: line.midY))
            divider.line(to: NSPoint(x: origin.x + textContainer.size.width - padding, y: line.midY))
            guard divider.bounds.insetBy(dx: 0, dy: -0.5).intersects(dirtyRect) else { continue }
            divider.lineWidth = 0.5
            NSColor.separatorColor.setStroke()
            divider.stroke()
        }
    }
}

private struct LicenseTextView: NSViewRepresentable {
    let text: String
    let license: OpenSourceLicense

    func makeNSView(context _: Context) -> LicenseTextScrollView {
        LicenseTextScrollView(text: text, license: license)
    }

    /// 切换许可证时外层会创建新视图, 同一视图里的文本始终不变
    func updateNSView(_: LicenseTextScrollView, context _: Context) {}
}
