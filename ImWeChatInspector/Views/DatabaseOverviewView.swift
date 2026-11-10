import SwiftUI

struct DatabaseOverviewView: View {
    @ObservedObject var model: WorkspaceModel

    private struct DatabaseGroup: Identifiable {
        let name: String
        let databases: [DatabaseEntry]
        var id: String { name }
    }

    private var groups: [DatabaseGroup] {
        Dictionary(grouping: model.databases, by: \.groupName)
            .map { name, databases in
                DatabaseGroup(
                    name: name,
                    databases: databases.sorted {
                        $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
                    }
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var totalBytes: Int64 {
        model.databases.reduce(0) { $0 + fileSize(of: $1) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                statsGrid
                if model.databases.isEmpty {
                    emptyState
                } else {
                    ForEach(groups) { group in
                        groupCard(group)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("数据库")
                .font(.system(size: 26, weight: .bold))
            Text("db_storage 下解密后的 SQLite 库；点击左侧「数据库」可展开各库的表结构")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private var statsGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)], spacing: 12) {
            statCard(title: "解密库", value: "\(model.databases.count)", detail: "*_decrypted.db")
            statCard(title: "分组", value: "\(groups.count)", detail: "按 db_storage 子目录")
            statCard(title: "总大小", value: Self.sizeFormatter.string(fromByteCount: totalBytes), detail: "明文库合计")
        }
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

    private func groupCard(_ group: DatabaseGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(group.name)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                Spacer()
                Text("\(group.databases.count) 个库")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            VStack(spacing: 6) {
                ForEach(group.databases) { database in
                    databaseRow(database)
                }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
    }

    private func databaseRow(_ database: DatabaseEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "cylinder.split.1x2")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(shortName(database))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(database.relativePath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(Self.sizeFormatter.string(fromByteCount: fileSize(of: database)))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("尚未扫描到解密库")
                .font(.system(size: 13, weight: .semibold))
            Text("先完成一次「一键抓取」，或检查数据目录是否指向包含 xwechat_files 的 out/。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
    }

    private func shortName(_ database: DatabaseEntry) -> String {
        database.url.lastPathComponent.replacingOccurrences(of: "_decrypted.db", with: "")
    }

    private func fileSize(of database: DatabaseEntry) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: database.url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.isAdaptive = true
        return formatter
    }()
}
