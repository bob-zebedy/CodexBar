import SwiftUI

extension EnvironmentValues {
    @Entry var isBridgeListening = false
}

struct BridgeSettingsPage<Content: View, Actions: View>: View {
    @Environment(\.isBridgeListening) private var isListening
    @AppStorage(BridgeRuntime.enabledKey) private var isEnabled = false
    let errorMessage: String?
    let content: Content
    let actions: Actions

    init(errorMessage: String? = nil, @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.errorMessage = errorMessage
        self.content = content()
        self.actions = actions()
    }

    /// 启用设置会跨启动保留, 监听还没恢复时要把未运行和已关闭区分开
    private var statusTitle: LocalizedStringKey {
        if isListening {
            return "bridge.status.enabled"
        }
        return isEnabled ? "bridge.status.not-running" : "bridge.status.disabled"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                content
                if let errorMessage {
                    Text(verbatim: errorMessage)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()
            HStack(spacing: 8) {
                Circle()
                    .fill(isListening ? Color.green : Color.secondary)
                    .frame(width: 7, height: 7)
                Text(statusTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                actions
            }
            .frame(minHeight: 24)
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
        }
    }
}

extension View {
    func bridgeSettingsGroup() -> some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        return background(Color(nsColor: .controlBackgroundColor))
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5).allowsHitTesting(false) }
    }
}
