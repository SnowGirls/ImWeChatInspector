import SwiftUI
import AppKit

enum BrowserSelection: Hashable {
    case overview
    case capture
    case databases
    case emoji
    case table(dbID: String, tableName: String)
}

@MainActor
final class NavigationState: ObservableObject {
    static let shared = NavigationState()
    @Published var selection: BrowserSelection? = .overview
}

struct RootView: View {
    @ObservedObject private var model = WorkspaceModel.shared
    @ObservedObject private var navigation = NavigationState.shared
    @State private var databasesExpanded: Bool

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
                Label("一键抓取", systemImage: "antenna.radiowaves.left.and.right")
                    .padding(.leading, -8)
                    .tag(BrowserSelection.capture)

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
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        } detail: {
            detailView
                .navigationTitle(title(for: navigation.selection))
        }
        .task { model.bootstrap() }
        .toolbar {
            ToolbarItem {
                if model.sandboxSyncing || model.localRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        model.syncSandboxAndRescan()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("同步沙盒最新数据并重新扫描")
                }
            }
            ToolbarItem {
                Button {
                    revealDataRoot()
                } label: {
                    Image(systemName: "folder")
                }
                .help("在 Finder 中打开数据目录")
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
        case .capture:
            CaptureView(model: model)
        case .databases:
            DatabaseOverviewView(model: model)
        case .emoji:
            EmojiGridView(model: model)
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
        case .capture: return "一键抓取"
        case .databases: return "数据库"
        case .emoji: return "Emoji 表情"
        case let .table(_, tableName): return tableName
        }
    }

    private func revealDataRoot() {
        guard let dataRoot = model.dataRoot else { return }
        if FileManager.default.fileExists(atPath: dataRoot.path) {
            NSWorkspace.shared.open(dataRoot)
        }
    }
}
