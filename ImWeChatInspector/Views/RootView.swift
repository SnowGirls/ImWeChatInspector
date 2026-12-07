import SwiftUI
import AppKit

enum BrowserSelection: Hashable {
    case overview
    case databases
    case emoji
    case settings
    case table(dbID: String, tableName: String)
}

@MainActor
final class NavigationState: ObservableObject {
    static let shared = NavigationState()
    @Published var selection: BrowserSelection? = .overview
    /// Emoji 页筛选放在页面外，切换页面销毁视图后仍能保留。
    @Published var emojiFilter: String = defaultEmojiFilter

    static let defaultEmojiFilter = ProcessInfo.processInfo.arguments.contains("--emoji-chat")
        ? "__chat__"
        : "__mine__"
}

struct RootView: View {
    @ObservedObject private var model = WorkspaceModel.shared
    @ObservedObject private var navigation = NavigationState.shared
    @State private var databasesExpanded: Bool
    @State private var toast: String?
    @State private var toastToken = 0

    init(selection: BrowserSelection? = nil, databasesExpanded: Bool = false) {
        if let selection {
            NavigationState.shared.selection = selection
        }
        _databasesExpanded = State(initialValue: databasesExpanded)
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $navigation.selection) {
                Label("概览", systemImage: "gauge.with.dots.needle.50percent")
                    .padding(.leading, -8)
                    .tag(BrowserSelection.overview)

                databaseSectionHeader

                if databasesExpanded {
                    ForEach(model.databases) { database in
                        databaseRow(database)
                        tableRows(database)
                    }
                }

                Label("Emoji 表情", systemImage: "face.smiling")
                    .padding(.leading, -8)
                    .tag(BrowserSelection.emoji)

                Label("设置", systemImage: "gearshape")
                    .padding(.leading, -8)
                    .tag(BrowserSelection.settings)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        } detail: {
            detailView
                .navigationTitle(title(for: navigation.selection))
                .overlay(alignment: .bottom) { refreshBanner }
                .overlay(alignment: .topTrailing) { toastView }
        }
        .task { model.bootstrap() }
        .toolbar {
            ToolbarItem {
                let busy = model.sandboxSyncing || model.localRefreshing
                Button {
                    model.syncSandboxAndRescan()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .rotationEffect(.degrees(busy ? 360 : 0))
                        .animation(
                            busy
                                ? .linear(duration: 1).repeatForever(autoreverses: false)
                                : .default,
                            value: busy
                        )
                }
                .disabled(busy)
                .help(busy ? "正在同步沙盒数据…" : "同步沙盒最新数据并重新扫描")
            }
            ToolbarItem {
                Button {
                    revealWorkRoot()
                } label: {
                    Image(systemName: "folder")
                }
                .help("在 Finder 中打开工作目录")
            }
        }
    }

    private var databaseSectionHeader: some View {
        HStack(spacing: 6) {
            Label("数据库", systemImage: "cylinder.split.1x2")
            Spacer(minLength: 8)
            Text("\(model.databases.count)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.leading, -8)
        .contentShape(Rectangle())
        .onTapGesture {
            navigation.selection = .databases
            withAnimation(.easeInOut(duration: 0.15)) {
                databasesExpanded.toggle()
            }
        }
        .listRowBackground(
            navigation.selection == .databases
                ? Color.accentColor.opacity(0.16)
                : Color.clear
        )
    }

    private func databaseRow(_ database: DatabaseEntry) -> some View {
        let isExpanded = model.expandedDBs.contains(database.id)
        return HStack(spacing: 5) {
            Label(database.fileName, systemImage: "cylinder.split.1x2")
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(database.relativePath)
            Text("›")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 8)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
            Spacer(minLength: 0)
        }
        .padding(.leading, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.15)) {
                if isExpanded {
                    model.expandedDBs.remove(database.id)
                } else {
                    model.expandedDBs.insert(database.id)
                    model.loadTables(for: database)
                }
            }
        }
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private func tableRows(_ database: DatabaseEntry) -> some View {
        if model.expandedDBs.contains(database.id) {
            if let tables = model.tablesByDB[database.id] {
                if tables.isEmpty {
                    Text("（读取失败或无表）")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 44)
                } else {
                    ForEach(tables) { table in
                        Label(table.name, systemImage: table.isView ? "eye" : "tablecells")
                            .font(.system(size: 11))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.leading, 44)
                            .tag(BrowserSelection.table(dbID: database.id, tableName: table.name))
                    }
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .padding(.leading, 44)
            }
        }
    }

    @ViewBuilder
    private var detailView: some View {
        switch navigation.selection {
        case .overview, nil:
            OverviewView(model: model)
        case .databases:
            DatabaseOverviewView(model: model)
        case .emoji:
            EmojiGridView(model: model)
        case .settings:
            SettingsView()
        case let .table(dbID, tableName):
            if let database = model.databases.first(where: { $0.id == dbID }) {
                TableBrowserView(database: database, tableName: tableName)
                    .id(dbID + "#" + tableName)
            } else {
                Text("数据库已不存在，请重新扫描")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func title(for selection: BrowserSelection?) -> String {
        switch selection {
        case .overview, nil: return "I'm WeChat Inspector"
        case .databases: return "数据库"
        case .emoji: return "Emoji 表情"
        case .settings: return "设置"
        case let .table(_, tableName): return tableName
        }
    }

    @ViewBuilder
    private var refreshBanner: some View {
        if let notice = model.refreshNotice {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: icon(for: notice.level))
                    .foregroundStyle(color(for: notice.level))
                noticeText(notice)
                Spacer(minLength: 8)
                Button {
                    model.refreshNotice = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("关闭提示")
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(color(for: notice.level).opacity(0.35), lineWidth: 1)
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
            .task(id: notice.id) {
                guard notice.level != .error else { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, model.refreshNotice?.id == notice.id else { return }
                // 同步/解密仍在进行时保留提示，等结束时的结果覆盖它。
                guard !model.sandboxSyncing, !model.localRefreshing else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    model.refreshNotice = nil
                }
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private func noticeText(_ notice: RefreshNotice) -> some View {
        if let command = notice.copyCommand, let split = copySplit(in: notice.text) {
            // 空间够时保持单行；窗口太窄时退回两行，避免文字被截断。
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) {
                    Text(split.prefix).textSelection(.enabled).fixedSize()
                    copyButton(command)
                    Text(split.suffix).textSelection(.enabled).fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(split.prefix)
                        .textSelection(.enabled)
                    HStack(spacing: 3) {
                        copyButton(command)
                        Text(split.suffix)
                            .textSelection(.enabled)
                    }
                }
            }
            .font(.system(size: 12))
            .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(notice.text)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func copyButton(_ command: String) -> some View {
        Button {
            copySyncCommand(command)
        } label: {
            (Text("复制") + Text(" ") + Text(Image(systemName: "square.on.square")))
                .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
        .help("复制同步命令")
        .accessibilityLabel("复制同步命令")
    }

    /// 把提示文案按「复制」切成前后两段，供中间插入可点击的复制控件。
    private func copySplit(in text: String) -> (prefix: String, suffix: String)? {
        guard let range = text.range(of: "复制") else { return nil }
        return (String(text[..<range.lowerBound]), String(text[range.upperBound...]))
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

    private func copySyncCommand(_ command: String) {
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

    private func icon(for level: RefreshNotice.Level) -> String {
        switch level {
        case .info: return "arrow.triangle.2.circlepath"
        case .success: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private func color(for level: RefreshNotice.Level) -> Color {
        switch level {
        case .info: return .accentColor
        case .success: return .green
        case .error: return .orange
        }
    }

    private func revealWorkRoot() {
        guard let outRoot = model.outRoot else { return }
        if FileManager.default.fileExists(atPath: outRoot.path) {
            NSWorkspace.shared.open(outRoot)
        }
    }
}
