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
    static func scan(dataRoot: URL) -> [DatabaseEntry] {
        let fm = FileManager.default
        let mirrorRoot = dataRoot.appendingPathComponent("xwechat_files", isDirectory: true)
        guard fm.fileExists(atPath: mirrorRoot.path) else { return [] }
        guard let enumerator = fm.enumerator(
            at: mirrorRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var entries: [DatabaseEntry] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            guard name.hasSuffix("_decrypted.db") else { continue }
            let relative = url.path.replacingOccurrences(of: mirrorRoot.path + "/", with: "")
            entries.append(DatabaseEntry(url: url, relativePath: relative))
        }
        return entries.sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    static func emoticonDatabase(in databases: [DatabaseEntry]) -> DatabaseEntry? {
        databases.first { $0.relativePath.hasSuffix("db_storage/emoticon/emoticon_decrypted.db") }
            ?? databases.first { $0.relativePath.contains("/emoticon/") }
    }
}
