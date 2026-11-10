import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor
final class TableBrowserModel: ObservableObject {
    let dbPath: String
    let tableName: String
    let pageSize = 100

    @Published private(set) var columns: [ColumnInfo] = []
    @Published private(set) var rows: [[SQLValue]] = []
    @Published private(set) var total: Int64?
    @Published private(set) var page = 0
    @Published private(set) var isLoading = false
    @Published private(set) var loaded = false
    @Published var error: String?
    @Published var exportNote: String?
    @Published var filter = ""

    private let database: SQLiteDatabase?

    init(dbPath: String, tableName: String) {
        self.dbPath = dbPath
        self.tableName = tableName
        var opened: SQLiteDatabase?
        do {
            let db = try SQLiteDatabase(path: dbPath)
            self.columns = try db.columns(of: tableName)
            opened = db
        } catch {
            self.error = error.localizedDescription
        }
        self.database = opened
    }

    var hasPrevious: Bool { page > 0 }
    var hasNext: Bool { (total ?? 0) > Int64((page + 1) * pageSize) || rows.count == pageSize }
    var rangeDescription: String {
        guard loaded, !rows.isEmpty else { return "0 行" }
        let start = page * pageSize + 1
        let end = start + rows.count - 1
        if let total {
            let label = total >= 1_000_001 ? "100 万+" : "\(total)"
            return "\(start)–\(end) / \(label)"
        }
        return "\(start)–\(end)"
    }

    func reload(resetPage: Bool = false) {
        guard let database else { return }
        if resetPage { page = 0 }
        isLoading = true
        let table = tableName
        let columns = self.columns
        let filter = self.filter
        let page = self.page
        let pageSize = self.pageSize

        Task.detached(priority: .userInitiated) {
            do {
                let rows = try database.fetchPage(table: table, columns: columns, filter: filter, offset: page * pageSize, limit: pageSize)
                let total = database.countRows(table: table, columns: columns, filter: filter)
                await MainActor.run {
                    self.rows = rows
                    self.total = total
                    self.error = nil
                    self.isLoading = false
                    self.loaded = true
                }
            } catch {
                await MainActor.run {
                    self.rows = []
                    self.error = error.localizedDescription
                    self.isLoading = false
                    self.loaded = true
                }
            }
        }
    }

    func nextPage() {
        guard hasNext else { return }
        page += 1
        reload()
    }

    func previousPage() {
        guard hasPrevious else { return }
        page -= 1
        reload()
    }

    func applyFilter() {
        reload(resetPage: true)
    }

    func exportCSV(to url: URL) {
        guard let database else { return }
        let table = tableName
        let columns = self.columns
        let filter = self.filter
        exportNote = "正在导出…"
        Task.detached(priority: .userInitiated) {
            do {
                let count = try database.exportCSV(table: table, columns: columns, filter: filter, to: url)
                await MainActor.run {
                    self.exportNote = "已导出 \(count) 行到 \(url.lastPathComponent)"
                }
            } catch {
                await MainActor.run {
                    self.exportNote = nil
                    self.error = error.localizedDescription
                }
            }
        }
    }
}

struct TableBrowserView: View {
    let database: DatabaseEntry
    let tableName: String

    @StateObject private var model: TableBrowserModel
    @State private var filterDraft = ""

    init(database: DatabaseEntry, tableName: String) {
        self.database = database
        self.tableName = tableName
        _model = StateObject(wrappedValue: TableBrowserModel(dbPath: database.url.path, tableName: tableName))
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let error = model.error {
                errorBanner(error)
            }
            content
        }
        .navigationTitle(tableName)
        .onAppear {
            if !model.loaded { model.reload() }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(database.relativePath)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(.secondary)
                TextField("在文本列中筛选…", text: $filterDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .onSubmit { applyFilter() }
                if !model.filter.isEmpty || !filterDraft.isEmpty {
                    Button {
                        filterDraft = ""
                        model.filter = ""
                        model.applyFilter()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }

            Divider().frame(height: 16)

            Button {
                model.previousPage()
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(!model.hasPrevious || model.isLoading)

            Text(model.rangeDescription)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 120)

            Button {
                model.nextPage()
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!model.hasNext || model.isLoading)

            Divider().frame(height: 16)

            Button {
                exportCSV()
            } label: {
                Label("导出 CSV", systemImage: "square.and.arrow.up")
            }
            .controlSize(.small)
            .disabled(model.columns.isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var content: some View {
        Group {
            if model.columns.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tablecells.badge.ellipsis")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text(model.loaded ? "没有可显示的数据" : "正在读取…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        headerRow
                        Divider()
                        ForEach(Array(model.rows.enumerated()), id: \.offset) { index, row in
                            dataRow(index: index, row: row)
                            Divider()
                        }
                        if model.isLoading {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("读取中…").font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            .padding(10)
                        }
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if let note = model.exportNote {
                        Text(note)
                            .font(.system(size: 11))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.regularMaterial, in: Capsule())
                            .padding(10)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var headerRow: some View {
        HStack(spacing: 0) {
            Text("#")
                .frame(width: 56, alignment: .trailing)
                .padding(.trailing, 8)
            ForEach(model.columns) { column in
                VStack(alignment: .leading, spacing: 1) {
                    Text(column.name)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(column.typeLabel)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                .frame(width: width(for: column), alignment: .leading)
                .padding(.trailing, 10)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 6)
        .background(.quaternary.opacity(0.35))
    }

    private func dataRow(index: Int, row: [SQLValue]) -> some View {
        HStack(spacing: 0) {
            Text(String(model.page * model.pageSize + index + 1))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 56, alignment: .trailing)
                .padding(.trailing, 8)
            ForEach(Array(model.columns.enumerated()), id: \.offset) { columnIndex, column in
                let value = columnIndex < row.count ? row[columnIndex] : .null
                Text(value.displayText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(value.isNull ? Color.secondary : Color.primary)
                    .italic(value.isNull)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: width(for: column), alignment: .leading)
                    .padding(.trailing, 10)
                    .help(value.displayText)
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
    }

    private func width(for column: ColumnInfo) -> CGFloat {
        if column.isBlob { return 110 }
        let type = column.declaredType.uppercased()
        if type.contains("INT") { return 110 }
        if type.contains("REAL") || type.contains("FLOA") || type.contains("DOUB") { return 130 }
        return 240
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11))
                .textSelection(.enabled)
            Spacer()
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
    }

    private func applyFilter() {
        model.filter = filterDraft
        model.applyFilter()
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(tableName).csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        panel.prompt = "导出"
        if panel.runModal() == .OK, let url = panel.url {
            model.exportCSV(to: url)
        }
    }
}
