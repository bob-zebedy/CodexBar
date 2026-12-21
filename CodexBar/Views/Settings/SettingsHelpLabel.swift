import SwiftUI

struct SettingsHelpLabel: View {
    let title: LocalizedStringResource
    let help: LocalizedStringResource

    var body: some View {
        HStack(spacing: 4) {
            Text(title)

            Image(systemName: "questionmark.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
                .fixedSize()
                .modifier(SettingsHoverHelp(text: Text(help)))
        }
    }
}

struct SettingsHoverHelp: ViewModifier {
    let text: Text
    @State private var helpPresenter = SettingsHelpPresenter()

    func body(content: Content) -> some View {
        content
            .background {
                ScreenFrameReader(provider: helpPresenter.anchorProvider, onChange: helpPresenter.updateAnchorFrame)
            }
            .onHover { isHovered in
                if isHovered {
                    helpPresenter.show(text)
                } else {
                    helpPresenter.hide()
                }
            }
            .onChange(of: text) { _, newText in
                helpPresenter.updateIfVisible(newText)
            }
            // 切换设置页时鼠标可能还停在原处, 视图消失前未必会收到移出事件
            .onDisappear {
                helpPresenter.hide()
            }
    }
}
