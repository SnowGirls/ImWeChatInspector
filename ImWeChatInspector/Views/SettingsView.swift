import SwiftUI

struct SettingsView: View {
    @AppStorage(WorkspaceModel.autoCopyChatEmojiKey) private var autoCopyLatestChatEmoji = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                card(title: "刷新") {
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("刷新后自动复制最新聊天表情")
                                .font(.system(size: 12, weight: .medium))
                            Text("点击顶栏刷新（同步沙盒）或「路径与账号」里的刷新按钮后，在同步与解密完成后自动把时间最新的聊天表情复制到剪贴板，可直接粘贴到聊天窗口。没有聊天表情时不会复制。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Toggle("", isOn: $autoCopyLatestChatEmoji)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func card(title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
    }
}
