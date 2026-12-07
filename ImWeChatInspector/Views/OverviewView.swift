import SwiftUI
import AppKit

struct OverviewView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var capture = CaptureService.shared
    @State private var showAccountMenu = false
    @State private var hoveredAccount: String?
    @State private var toast: String?
    @State private var toastToken = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                statsGrid
                if let status = model.statusMessage {
                    banner(status, systemImage: "exclamationmark.triangle", tint: .orange)
                }
                pathsCard
                requirementsCard
                captureSection
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay(alignment: .topTrailing) { toastView }
    }

    private var accountLabel: String {
        guard let account = model.selectedAccount, !account.isEmpty else { return "—" }
        return account
    }

    private var statsGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 140), spacing: 12), count: 4), spacing: 12) {
            statCard(
                title: "账号",
                value: accountLabel,
                detail: model.accounts.isEmpty ? "尚未抓取" : "共 \(model.accounts.count) 个账号"
            )
            statCard(title: "密钥", value: model.keysInfo.map { "\($0.keyCount)" } ?? "—", detail: "wechat_db_keys.json")
            statCard(title: "解密库", value: "\(model.databases.count)", detail: "所选账号下 *_decrypted.db")
            statCard(title: "密钥映射", value: model.keysInfo.map { "\($0.dbMapCount)" } ?? "—", detail: "salt → 库路径")
        }
    }

    private var captureSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("一键抓取")
                .font(.system(size: 13, weight: .semibold))
            CaptureView(model: model, embedded: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
    }

    private func statCard(title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private var pathsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("路径与账号")
                .font(.system(size: 13, weight: .semibold))

            accountRow
            pathRow(
                title: "数据目录",
                value: model.dataRoot?.path ?? "尚未抓取",
                buttonTitle: "打开",
                action: openDataRoot
            )
        }
        .padding(16)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
    }

    private var selectedSummary: AccountSummary? {
        model.accounts.first { $0.name == model.selectedAccount }
    }

    private var accountRow: some View {
        HStack(spacing: 10) {
            Text("账号")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .leading)

            if model.accounts.isEmpty {
                Text("尚未抓取")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                Button {
                    showAccountMenu.toggle()
                } label: {
                    HStack(spacing: 6) {
                        AccountAvatarView(
                            imageData: selectedSummary?.avatarImage,
                            urlString: selectedSummary?.avatarURL,
                            size: 20
                        )
                        Text(model.selectedAccount ?? "选择账号")
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("切换WeChat账号，数据目录随之切换")
                .popover(isPresented: $showAccountMenu, arrowEdge: .bottom) {
                    accountMenu
                }

                if let summary = selectedSummary {
                    Text("\(summary.keyCount) 密钥 · \(summary.databaseCount) 个库")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                if let command = model.savedSyncCommand {
                    Button {
                        copySavedSyncCommand(command)
                    } label: {
                        Label("复制", systemImage: "square.on.square")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("复制上次同步失败时提示的终端命令")
                }

                if model.localRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        model.refreshLocalData()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .disabled(model.sandboxSyncing || capture.running)
                    .help("重新解密并扫描本地已同步的数据，不读取WeChat沙盒")
                }

                Spacer()
            }
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            Text(toast)
                .font(.system(size: 11))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .padding(12)
                .transition(.opacity)
        }
    }

    private func copySavedSyncCommand(_ command: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(command, forType: .string) {
            showToast("同步命令已复制")
        } else {
            showToast("复制失败，请手动复制")
        }
    }

    private func showToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toast = message }
        toastToken &+= 1
        let token = toastToken
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard token == toastToken else { return }
            withAnimation(.easeInOut(duration: 0.2)) { toast = nil }
        }
    }

    private var accountMenu: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(model.accounts) { account in
                HStack(spacing: 8) {
                    AccountAvatarView(
                        imageData: account.avatarImage,
                        urlString: account.avatarURL,
                        size: 24
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(account.name)
                            .font(.system(size: 12, design: .monospaced))
                        Text("\(account.keyCount) 密钥 · \(account.databaseCount) 个库")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 16)
                    if account.name == model.selectedAccount {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    hoveredAccount == account.name ? Color.primary.opacity(0.07) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5)
                )
                .contentShape(Rectangle())
                .onHover { hovering in
                    hoveredAccount = hovering ? account.name : (hoveredAccount == account.name ? nil : hoveredAccount)
                }
                .onTapGesture {
                    model.selectAccount(account.name)
                    showAccountMenu = false
                }
                .accessibilityAddTraits(.isButton)
            }
        }
        .padding(6)
        .frame(minWidth: 300)
    }

    private func pathRow(
        title: String,
        value: String,
        buttonTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.head)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let buttonTitle, let action {
                Button(buttonTitle, action: action)
                    .controlSize(.small)
            }
        }
    }

    private var requirementsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("运行要求")
                .font(.system(size: 13, weight: .semibold))

            requirementRow(
                icon: "app.badge",
                title: "WeChat",
                detail: "安装于 /Applications/WeChat.app（可用 WECHAT_APP 覆盖）"
            )
            requirementRow(
                icon: "hammer",
                title: "命令行工具",
                detail: "Xcode Command Line Tools，提供 clang 与 codesign"
            )
            requirementRow(
                icon: "lock.shield",
                title: "解密工具",
                detail: "sqlcipher 会在首次抓取时通过 Homebrew 自动安装；若没有 Homebrew 或安装失败，请手动执行 brew install sqlcipher"
            )
            requirementRow(
                icon: "signature",
                title: "首次打开",
                detail: "App 为 ad-hoc 签名；跨机首次需右键“打开”，或执行 xattr -dr com.apple.quarantine <App 路径>"
            )
            requirementRow(
                icon: "face.smiling",
                title: "聊天表情",
                detail: "[可选] 需要zstd从消息库里解压，编译时会查找libzstd.dylib来内置；若无请手动执行 brew install zstd"
            )

            Divider()

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.seal")
                    .foregroundStyle(.green)
                Text("无需“完全磁盘访问权限”：一键抓取会同时镜像数据库、表情缓存和 kvcomm。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
    }

    private func requirementRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 70, alignment: .leading)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func banner(_ text: String, systemImage: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11))
                .textSelection(.enabled)
            Spacer()
        }
        .padding(12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private func openDataRoot() {
        if let dataRoot = model.dataRoot {
            NSWorkspace.shared.open(dataRoot)
        }
    }
}
