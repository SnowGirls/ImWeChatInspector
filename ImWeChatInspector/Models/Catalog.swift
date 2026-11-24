import Foundation

struct DatabaseEntry: Identifiable, Hashable {
    let url: URL
    let relativePath: String

    var id: String { url.path }

    var fileName: String {
        url.lastPathComponent.replacingOccurrences(of: "_decrypted.db", with: "")
    }

    var groupName: String {
        let parts = relativePath.split(separator: "/")
        guard parts.count > 1 else { return "其他" }
        return String(parts[parts.count - 2])
    }
}

struct KeysInfo {
    let keyCount: Int
    let account: String
    let dbMapCount: Int
    let fileURL: URL

    static func load(dataRoot: URL) -> KeysInfo? {
        let url = dataRoot.appendingPathComponent("wechat_db_keys.json")
        guard
            let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        let keyCount = object.keys.filter { !$0.hasPrefix("_") }.count
        // 优先 _account_dir（镜像 xwechat_files 下的真实目录名），兼容旧文件的 _account。
        let rawDir = object["_account_dir"] as? String
        let account = (rawDir?.isEmpty == false ? rawDir : nil)
            ?? object["_account"] as? String
            ?? ""
        let dbMap = object["_db_map"] as? [String: Any] ?? [:]
        return KeysInfo(keyCount: keyCount, account: account, dbMapCount: dbMap.count, fileURL: url)
    }

    /// 表情库对应的 SQLCipher 密钥（64 hex），供导出的 emoji_exported.json 使用。
    static func emoticonDBKey(dataRoot: URL) -> String? {
        let url = dataRoot.appendingPathComponent("wechat_db_keys.json")
        guard
            let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let dbMap = object["_db_map"] as? [String: Any]
        else { return nil }

        for (identifier, rawPaths) in dbMap {
            let paths: [String]
            if let list = rawPaths as? [String] {
                paths = list
            } else if let single = rawPaths as? String {
                paths = [single]
            } else {
                paths = []
            }
            guard paths.contains(where: { $0.hasSuffix("db_storage/emoticon/emoticon.db") }) else {
                continue
            }
            if let key = object[identifier] as? String, key.count >= 32 {
                return key
            }
        }
        return nil
    }
}

enum CatalogScanner {
    private struct Candidate {
        let entry: DatabaseEntry
        let modified: Date
        let inAccountDir: Bool
    }

    /// 旧版镜像把 db_storage 直接放在 xwechat_files/ 下，新版在 xwechat_files/<账号>/ 下。
    /// 迁移后两种布局可能并存，同一个库会出现重复副本：按逻辑路径去重，
    /// 并优先保留账号子目录里的（同步写入的那份），避免旧副本覆盖新数据。
    static func scan(dataRoot: URL) -> [DatabaseEntry] {
        let fm = FileManager.default
        let mirrorRoot = dataRoot.appendingPathComponent("xwechat_files", isDirectory: true)
        guard fm.fileExists(atPath: mirrorRoot.path) else { return [] }
        guard let enumerator = fm.enumerator(
            at: mirrorRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let account = KeysInfo.load(dataRoot: dataRoot)?.account ?? ""
        var best: [String: Candidate] = [:]
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            guard name.hasSuffix("_decrypted.db") else { continue }
            let relative = url.path.replacingOccurrences(of: mirrorRoot.path + "/", with: "")
            let components = relative.split(separator: "/").map(String.init)
            let inAccountDir = !account.isEmpty
                && components.first.map { $0 == account || $0.hasPrefix(account + "_") } == true
            let logical = logicalPath(components: components, inAccountDir: inAccountDir, relative: relative)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            let candidate = Candidate(
                entry: DatabaseEntry(url: url, relativePath: relative),
                modified: modified,
                inAccountDir: inAccountDir
            )

            if let current = best[logical] {
                let shouldReplace = inAccountDir != current.inAccountDir
                    ? inAccountDir
                    : modified > current.modified
                if shouldReplace { best[logical] = candidate }
            } else {
                best[logical] = candidate
            }
        }
        return best.values
            .map(\.entry)
            .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    private static func logicalPath(components: [String], inAccountDir: Bool, relative: String) -> String {
        if inAccountDir {
            return components.dropFirst().joined(separator: "/")
        }
        // 旧布局的 login/ 对应新布局的 all_users/login/。
        if relative.hasPrefix("login/") {
            return "all_users/" + relative
        }
        return relative
    }

    static func emoticonDatabase(in databases: [DatabaseEntry]) -> DatabaseEntry? {
        databases.first { $0.relativePath.hasSuffix("db_storage/emoticon/emoticon_decrypted.db") }
            ?? databases.first { $0.relativePath.contains("/emoticon/") }
    }
}
