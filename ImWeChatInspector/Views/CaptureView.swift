import SwiftUI
import AppKit

struct CaptureView: View {
    @ObservedObject var model: WorkspaceModel
    /// 嵌入概览页下半部分时为 true（日志框固定高度，避免与外层滚动冲突）。
    var embedded = false
    @ObservedObject private var capture = CaptureService.shared

    @State private var showDetails = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            targetRow
            controlRow
            statusRow
            logConsole
        }
        .padding(embedded ? 0 : 20)
        .frame(maxWidth: .infinity, maxHeight: embedded ? nil : .infinity, alignment: .topLeading)
    }

    private var header: some View {
        Text("退出WeChat → 启动脚本注入WeChat副本 → 在Wechat副本里登录 → 自动解密。")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
    }

    private var targetRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text("工作目录")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 60, alignment: .leading)
                Text(model.outRoot?.path ?? "未设置")
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
                Spacer()
                Button {
                    if let outRoot = model.outRoot {
                        NSWorkspace.shared.open(outRoot)
                    }
                } label: {
                    Label("打开", systemImage: "folder")
                }
                .controlSize(.small)
                .disabled(model.outRoot == nil)
            }
            HStack(spacing: 10) {
                Text("当前账号")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 60, alignment: .leading)
                Text(model.selectedAccount ?? "尚未抓取")
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
            }
        }
    }

    private var controlRow: some View {
        HStack(spacing: 12) {
            Stepper(value: $capture.waitSeconds, in: 60...3600, step: 60) {
                Text("最长等待 \(capture.waitSeconds)s")
                    .font(.system(size: 11))
                    .monospacedDigit()
            }
            .disabled(capture.running)

            Spacer()

            if capture.running {
                ProgressView()
                    .controlSize(.small)
                Text("已运行 \(capture.elapsedSeconds)s")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Button("终止") {
                    capture.cancel()
                }
                .keyboardShortcut(.cancelAction)
            } else {
                Button {
                    startCapture()
                } label: {
                    Label("开始抓取", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.repoRoot == nil || model.outRoot == nil || capture.syncing)
            }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        if let error = capture.lastError {
            banner(error, systemImage: "exclamationmark.triangle.fill", tint: .red)
        } else if capture.installingDependency {
            banner("未检测到 sqlcipher，正在通过 Homebrew 自动安装，完成后会自动开始抓取…", systemImage: "shippingbox", tint: .blue)
        } else if capture.syncing {
            banner("\(capture.syncTitle ?? "正在刷新数据")…日志实时输出在下方", systemImage: "arrow.triangle.2.circlepath", tint: .blue)
        } else if capture.running {
            banner("等待WeChat登录并打开会话…日志实时输出在下方", systemImage: "hourglass", tint: .blue)
        } else if let code = capture.exitCode {
            if code == 0 {
                banner("抓取与解密完成，目录已刷新", systemImage: "checkmark.circle.fill", tint: .green)
            } else {
                banner("抓取未完成（exit \(code)），请查看日志；密钥和镜像可能已部分保存", systemImage: "exclamationmark.triangle.fill", tint: .orange)
            }
        } else if capture.weChatRunning {
            banner("检测到WeChat正在运行，开始抓取前需要/最好先退出WeChat", systemImage: "exclamationmark.circle", tint: .orange)
        }
    }

    private func banner(_ text: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11))
            Spacer()
        }
        .padding(10)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private var logConsole: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("日志")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("共 \(capture.lines.count) 行")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("清空") {
                    capture.clearLog()
                }
                .controlSize(.small)
                .disabled(capture.lines.isEmpty || capture.running)
                .help("清空日志面板")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if capture.lines.isEmpty {
                            Text("尚无日志。点击“开始抓取”或顶栏的刷新按钮后，脚本输出会实时显示在这里。")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .padding(.vertical, 6)
                        }
                        ForEach(capture.lines) { line in
                            Text(line.text)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(color(for: line.level))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: capture.lines.count) { _, _ in
                    if let last = capture.lines.last {
                        withAnimation(.linear(duration: 0.12)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .background(.quaternary.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.quaternary, lineWidth: 1)
        )
        .frame(height: embedded ? 320 : nil)
        .frame(maxHeight: embedded ? nil : .infinity)
    }

    private func color(for level: CaptureLogLine.Level) -> Color {
        switch level {
        case .info: return .primary
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func startCapture() {
        capture.beginCapture(model: model)
    }
}
