import AppKit
import SwiftUI

/// 分别展示安装版本和 Codex 后台服务运行版本
struct CodexVersionSection: View {
    @Environment(\.contentAnimationsEnabled) private var allowsAnimations
    @Environment(\.colorScheme) private var colorScheme
    let snapshot: CodexVersionSnapshot
    let connectionInfo: CodexServerConnectionInfo?
    let connectionAction: CodexStatusViewModel.ConnectionAction?
    let isRefreshing: Bool
    let connectionFailure: CodexConnectionFailure?
    let onReconnect: () -> Void
    let onRestart: () -> Void
    @State private(set) var isExpanded = false
    @State private var copiedPathResetTasks: [String: Task<Void, Never>] = [:]

    private var isConnected: Bool {
        connectionInfo != nil
    }

    var body: some View {
        let connectionAnimation = allowsAnimations ? Metrics.statusAnimation : nil
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "number.circle")
                        .frame(width: Metrics.iconWidth)
                        .foregroundStyle(.tint)

                    Text("settings.codex.version.title")
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: toggleDetails)

                connectionButton(
                    icon: "cable.coaxial",
                    label: connectionAction == .reconnect ? "settings.codex.connection.status.reconnecting" : "settings.codex.connection.action.reconnect",
                    action: onReconnect
                )

                connectionButton(
                    icon: "power",
                    label: connectionAction == .restart ? "settings.codex.connection.status.restarting" : "settings.codex.connection.action.restart",
                    action: onRestart
                )

                Button(action: toggleDetails) {
                    HStack(spacing: Metrics.controlSpacing) {
                        Spacer(minLength: 0)

                        if !isExpanded {
                            if isConnected {
                                Text("settings.codex.daemon.title")
                            }
                            if let connectionFailure {
                                failureBadge(connectionFailure, verticalPadding: 1.5)
                            } else if let connectionInfo {
                                Text(connectionInfo.version)
                                    .monospacedDigit()
                            } else {
                                Text("settings.codex.daemon.disconnected")
                            }
                        }

                        Image(systemName: "chevron.right")
                            .imageScale(.small)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .animation(connectionAnimation, value: isConnected)
            }

            SettingsDrawerLayout(progress: isExpanded ? 1 : 0) {
                VStack(alignment: .leading, spacing: Metrics.rowSpacing) {
                    daemonRow
                        .animation(connectionAnimation, value: isConnected)

                    ForEach(snapshot.installedItems) { item in
                        codexVersionRow(icon: item.source == .standalone ? "terminal" : "app.badge", item: item)
                    }
                }
                .padding(.leading, Metrics.childIndent)
                .padding(.top, Metrics.rowSpacing)
            }
            .clipped()
            .allowsHitTesting(isExpanded)
        }
        .font(SettingsRowMetrics.bodyFont)
        .onDisappear {
            copiedPathResetTasks.values.forEach { $0.cancel() }
        }
    }

    private func toggleDetails() {
        withAnimation(allowsAnimations ? SettingsOptionsPanelMetrics.contentAnimation : nil) {
            isExpanded.toggle()
        }
    }

    private func connectionButton(icon name: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        let isWorking = isRefreshing || connectionAction != nil
        return Button(action: action) {
            let icon = Image(systemName: name)
            Group {
                if !allowsAnimations || !isWorking {
                    // 关闭动画或隐藏窗口时移除动画分支, 同时停止 phaseAnimator 和持续符号效果
                    icon
                } else if #available(macOS 26.0, *) {
                    // DrawOn 保持激活会停在隐藏状态, 交替阶段才能持续重复绘制
                    icon.phaseAnimator([true, false]) { content, isHidden in
                        content.symbolEffect(.drawOn.byLayer, options: .repeat(.continuous), isActive: isHidden)
                    } animation: { _ in
                        .linear(duration: 0.5)
                    }
                } else {
                    icon.symbolEffect(.wiggle.clockwise.byLayer, options: .repeat(.continuous))
                }
            }
            .imageScale(.small)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .controlSize(.small)
        .foregroundStyle(isWorking ? Color.secondary : Color.accentColor)
        .disabled(isWorking)
        .help(label)
    }

    private var daemonRow: some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack(alignment: .top, spacing: Metrics.controlSpacing) {
                Image(systemName: "cpu")
                    .frame(width: Metrics.iconWidth, height: Metrics.iconWidth)
                    .foregroundStyle(.tint)
                Text("settings.codex.daemon.title")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 28)

                HStack(spacing: 12) {
                    if let connectionFailure {
                        failureBadge(connectionFailure, verticalPadding: 2)
                    } else if isConnected {
                        daemonBadge("settings.codex.daemon.in-use", tint: .green, verticalPadding: 2)
                    }

                    if let info = connectionInfo {
                        Text(info.version)
                            .monospacedDigit()
                            .foregroundStyle(Color.codexSecondaryLabel)
                            .numericTransition(value: info.version)
                    } else {
                        Text("settings.codex.daemon.disconnected")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            SettingsDrawerLayout(progress: isConnected ? 1 : 0) {
                copyablePath(connectionInfo?.socketPath, key: "shared")
                    .padding(.top, 3)
            }
            .clipped()
            .allowsHitTesting(isConnected)
        }
    }

    private func failureBadge(_ failure: CodexConnectionFailure, verticalPadding: CGFloat) -> some View {
        let title: LocalizedStringKey = switch failure {
        case .restart: "settings.codex.connection.status.restart-failed"
        case .reconnect: "settings.codex.connection.status.reconnect-failed"
        }
        let tint = colorScheme == .dark ? Color.orange : Color.red.mix(with: .black, by: 0.25)
        return daemonBadge(title, tint: tint, verticalPadding: verticalPadding)
            .contentShape(Rectangle())
            .modifier(SettingsHoverHelp(text: Text(verbatim: failure.message)))
    }

    private func daemonBadge(_ title: LocalizedStringKey, tint: Color, verticalPadding: CGFloat) -> some View {
        Text(title)
            .font(SettingsRowMetrics.badgeFont)
            .lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, verticalPadding)
            .liquidGlassCapsule(tint: tint)
    }

    private func codexVersionRow(icon: String, item: CodexVersionItem) -> some View {
        let (text, hasVersion) = switch item.result {
        case let .success(version): (version, true)
        case let .failure(error): (error.message, false)
        }

        return VStack(alignment: .trailing, spacing: 3) {
            HStack(alignment: .top, spacing: Metrics.controlSpacing) {
                Image(systemName: icon)
                    .frame(width: Metrics.iconWidth)
                    .foregroundStyle(.tint)

                Text(item.source.displayName)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 28)

                Text(text)
                    .font(hasVersion ? SettingsRowMetrics.bodyFont.monospacedDigit() : SettingsRowMetrics.bodyFont)
                    .foregroundStyle(Color(nsColor: hasVersion ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor))
                    .lineLimit(1)
                    .numericTransition(value: text)
            }

            copyablePath(item.path, key: item.source.rawValue)
        }
        .animation(Metrics.statusAnimation, value: item.path)
    }

    private func copyablePath(_ path: String?, key: String) -> some View {
        CopyablePathText(path: path, isCopied: copiedPathResetTasks[key] != nil)
            .padding(.leading, Metrics.iconWidth + Metrics.controlSpacing)
            .onTapGesture {
                if let path { copyPathToPasteboard(path, key: key) }
            }
    }

    private func copyPathToPasteboard(_ path: String, key: String) {
        PasteboardWriter.copy(path)

        copiedPathResetTasks[key]?.cancel()
        copiedPathResetTasks[key] = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }

            copiedPathResetTasks[key] = nil
        }
    }

    private enum Metrics {
        static let rowSpacing: CGFloat = 14
        static let iconWidth = SettingsRowMetrics.iconWidth
        static let controlSpacing: CGFloat = 10
        static let childIndent: CGFloat = 28
        static let statusAnimation = Animation.codexStatus
    }
}

/// 路径复制后保持同一布局宽度, 避免 `已复制` 状态造成跳动
private struct CopyablePathText: View {
    let path: String?
    let isCopied: Bool

    var body: some View {
        ZStack(alignment: .trailing) {
            if let path {
                Text(path)
                    .font(SettingsRowMetrics.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .opacity(isCopied ? 0 : 1)
            }

            // 断开连接后保留隐藏的文字, 让抽屉收起时仍可测量单行高度
            Text("common.status.copied")
                .font(SettingsRowMetrics.captionFont)
                .foregroundStyle(Color.green)
                .lineLimit(1)
                .opacity(path != nil && isCopied ? 1 : 0)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .animation(.codexStatus, value: isCopied)
    }
}
