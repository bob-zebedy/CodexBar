import SwiftUI

struct BridgeConfigurationList: View {
    private static let actionsWidth: CGFloat = 72
    let configurations: [BridgeConfiguration]
    let showDetails: (BridgeConfiguration) -> Void
    let editConfiguration: (BridgeConfiguration) -> Void
    let requestDeletion: (BridgeConfiguration) -> Void

    var body: some View {
        if configurations.isEmpty {
            ContentUnavailableView {
                Text("bridge.configuration.list.empty")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geometry in
                let compact = geometry.size.width < 580
                ScrollView {
                    VStack(spacing: 0) {
                        if !compact {
                            columns(compact: compact) {
                                columnTitle("bridge.configuration.name")
                                columnTitle("bridge.permissions.sandbox.title")
                                columnTitle("bridge.permissions.network.title")
                                columnTitle("bridge.permissions.approval.title")
                                columnTitle("bridge.permissions.reviewer.title")
                                columnTitle("bridge.configuration.usage-count")
                            }
                            .foregroundStyle(.secondary)
                            .padding(.leading, 14)
                            .padding(.trailing, Self.actionsWidth)
                            .padding(.vertical, 8)
                            .background(.background.secondary)
                            Divider()
                        }
                        ForEach(configurations.reversed()) { configuration in
                            row(configuration, compact: compact)
                            if configuration.id != configurations.first?.id {
                                Divider()
                            }
                        }
                    }
                    .multilineTextAlignment(.center)
                    .bridgeSettingsGroup()
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    private func row(_ configuration: BridgeConfiguration, compact: Bool) -> some View {
        Button { showDetails(configuration) } label: {
            columns(compact: compact) {
                cell("bridge.configuration.name", compact: compact) {
                    Text(verbatim: configuration.name)
                        .lineLimit(2)
                }
                cell("bridge.permissions.sandbox.title", compact: compact) {
                    Text(configuration.permissions.sandbox.title)
                }
                cell("bridge.permissions.network.title", compact: compact) {
                    Text(configuration.permissions.effectiveNetwork.title)
                }
                cell("bridge.permissions.approval.title", compact: compact) {
                    Text(configuration.permissions.approval.title)
                }
                cell("bridge.permissions.reviewer.title", compact: compact) {
                    if configuration.permissions.approval == .ask {
                        Text(configuration.permissions.approvalsReviewer.title)
                    } else {
                        Text(verbatim: "—")
                            .foregroundStyle(.secondary)
                    }
                }
                cell("bridge.configuration.usage-count", compact: compact) {
                    TokenCountText(tokens: Int(configuration.usageCount), font: .subheadline.monospacedDigit())
                        .minimumScaleFactor(0.8)
                        .help(Text(configuration.usageCount, format: .number))
                }
            }
            .font(.subheadline)
            .padding(.leading, 14)
            .padding(.trailing, compact ? 40 : Self.actionsWidth)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 整行按钮负责打开详情, 编辑和删除放在外层, 让各自的点击区域互不嵌套
        .overlay(alignment: .trailing) {
            let layout = compact ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 4))
            layout {
                rowAction("square.and.pencil") { editConfiguration(configuration) }
                rowAction("trash", role: .destructive) { requestDeletion(configuration) }
            }
            .frame(width: compact ? 40 : Self.actionsWidth)
        }
    }

    private func rowAction(_ symbol: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Image(systemName: symbol)
                .resizable()
                .scaledToFit()
                .frame(width: 14, height: 14)
                .foregroundStyle(role == .destructive ? Color.red : Color.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func columns(compact: Bool, @ViewBuilder content: () -> some View) -> some View {
        var columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: compact ? 3 : 5)
        if !compact {
            columns.append(GridItem(.fixed(56)))
        }
        return LazyVGrid(columns: columns, spacing: compact ? 8 : 0, content: content)
            .frame(maxWidth: .infinity)
    }

    private func cell(_ title: LocalizedStringResource, compact: Bool, @ViewBuilder value: () -> some View) -> some View {
        VStack(spacing: 2) {
            if compact {
                columnTitle(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .foregroundStyle(.secondary)
            }
            value()
        }
    }

    private func columnTitle(_ title: LocalizedStringResource) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
    }
}
