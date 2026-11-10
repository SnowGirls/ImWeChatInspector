import Foundation

struct AccountSummary: Identifiable, Hashable {
    let name: String
    let url: URL
    let keyCount: Int
    let databaseCount: Int
    let modified: Date?
    let avatarURL: String?
    let avatarImage: Data?

    var id: String { name }
}

/// `out/<wxid>/` 布局：每个WeChat账号一个目录，内含 xwechat_files、
/// wechat_db_keys.json 和 weixin-key-dumper.log。
enum AccountCatalog {
    static let payloadNames = ["xwechat_files", "app_data", "wechat_db_keys.json", "weixin-key-dumper.log"]
    private static let stagingPrefix = ".staging-"

    static func prepareWorkspace(root: URL, defaults: UserDefaults) -> [AccountSummary] {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        migrateLegacyLayout(in: root)
        removeStaleStaging(in: root)

        if let saved = defaults.string(forKey: "dataRoot") {
            defaults.removeObject(forKey: "dataRoot")
            let url = URL(fileURLWithPath: saved).standardizedFileURL
            if isOutside(url, root: root) {
                _ = importAccount(from: url, into: root)
            }
        }
        return scan(root: root)
    }

    /// 旧版本把 wechat_db_keys.json / xwechat_files / 日志直接放在 out/ 下，
    /// 这里按 keys 里的 _account（或镜像里的 wxid 目录）一次性搬进 out/<wxid>/。
    static func migrateLegacyLayout(in root: URL) {
        let fm = FileManager.default
        let keys = root.appendingPathComponent("wechat_db_keys.json")
        let mirror = root.appendingPathComponent("xwechat_files", isDirectory: true)
        let log = root.appendingPathComponent("weixin-key-dumper.log")
        guard fm.fileExists(atPath: keys.path) || fm.fileExists(atPath: mirror.path) else { return }
        guard let name = accountName(fromKeysAt: keys) ?? mirrorAccount(in: mirror) else { return }

        let target = root.appendingPathComponent(name, isDirectory: true)
        guard (try? fm.createDirectory(at: target, withIntermediateDirectories: true)) != nil else { return }
        for item in [mirror, keys, log] where fm.fileExists(atPath: item.path) {
            moveMerging(from: item, to: target.appendingPathComponent(item.lastPathComponent))
        }
    }

    /// 把用户以前手动选择的数据目录（不在 out/ 下）并入账号布局。
    static func importAccount(from legacy: URL, into root: URL) -> String? {
        let fm = FileManager.default
        guard isOutside(legacy, root: root) else { return nil }
        let keys = legacy.appendingPathComponent("wechat_db_keys.json")
        let mirror = legacy.appendingPathComponent("xwechat_files", isDirectory: true)
        guard fm.fileExists(atPath: keys.path) || fm.fileExists(atPath: mirror.path) else { return nil }
        guard let name = accountName(fromKeysAt: keys) ?? mirrorAccount(in: mirror) else { return nil }

        let target = root.appendingPathComponent(name, isDirectory: true)
        guard (try? fm.createDirectory(at: target, withIntermediateDirectories: true)) != nil else { return nil }
        for item in payloadNames {
            let src = legacy.appendingPathComponent(item)
            guard fm.fileExists(atPath: src.path) else { continue }
            moveMerging(from: src, to: target.appendingPathComponent(item))
        }
        return name
    }

    static func scan(root: URL) -> [AccountSummary] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var result: [AccountSummary] = []
        for item in items {
            guard (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let keys = item.appendingPathComponent("wechat_db_keys.json")
            let mirror = item.appendingPathComponent("xwechat_files", isDirectory: true)
            guard fm.fileExists(atPath: keys.path) || fm.fileExists(atPath: mirror.path) else { continue }

            let info = KeysInfo.load(dataRoot: item)
            let modified = modificationDate(of: keys) ?? modificationDate(of: mirror)
            result.append(
                AccountSummary(
                    name: item.lastPathComponent,
                    url: item,
                    keyCount: info?.keyCount ?? 0,
                    databaseCount: CatalogScanner.scan(dataRoot: item).count,
                    modified: modified,
                    avatarURL: AccountAvatarReader.avatarURL(account: item.lastPathComponent, dataRoot: item),
                    avatarImage: AccountAvatarReader.avatarImage(account: item.lastPathComponent, dataRoot: item)
                )
            )
        }
        return result.sorted {
            let left = $0.modified ?? .distantPast
            let right = $1.modified ?? .distantPast
            if left != right { return left > right }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// 新流水线在 _account_dir 写 xwechat_files 下的真实目录名（可能是带后缀的
    /// wxid_xxxx），_account 则是 login 交集推出的裸 wxid；优先用 _account_dir，
    /// 没有（旧 keys 文件）再退回 _account。
    static func accountName(fromKeysAt url: URL) -> String? {
        guard
            let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let account = (object["_account_dir"] as? String).flatMap(safeName)
            ?? (object["_account"] as? String).flatMap(safeName)
        return account
    }

    /// 没有 _account 时，从 xwechat_files/<wxid_*>/ 推断账号。
    static func mirrorAccount(in mirror: URL) -> String? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: mirror,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let candidates = items.filter {
            $0.lastPathComponent.hasPrefix("wxid_")
                && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        let withBusiness = candidates.first {
            fm.fileExists(atPath: $0.appendingPathComponent("business").path)
        }
        return safeName((withBusiness ?? candidates.first)?.lastPathComponent ?? "")
    }

    static func safeName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let sanitized = String(trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        guard !sanitized.isEmpty, sanitized != ".", sanitized != ".." else { return nil }
        return String(sanitized.prefix(128))
    }

    static func isOutside(_ url: URL, root: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        return path != rootPath && !path.hasPrefix(rootPath + "/")
    }

    static func removeStaleStaging(in root: URL, olderThan interval: TimeInterval = 86_400) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) else { return }
        let cutoff = Date().addingTimeInterval(-interval)
        for item in items where item.lastPathComponent.hasPrefix(stagingPrefix) {
            let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            if date < cutoff { try? fm.removeItem(at: item) }
        }
    }

    /// 目录递归合并：同名文件覆盖，新增文件搬入，最后删除空源目录。
    static func moveMerging(from src: URL, to dst: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else { return }
        guard fm.fileExists(atPath: dst.path) else {
            try? fm.moveItem(at: src, to: dst)
            return
        }

        let srcIsDir = (try? src.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        let dstIsDir = (try? dst.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        guard srcIsDir && dstIsDir else {
            try? fm.removeItem(at: dst)
            try? fm.moveItem(at: src, to: dst)
            return
        }

        let children = (try? fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil)) ?? []
        for child in children {
            moveMerging(from: child, to: dst.appendingPathComponent(child.lastPathComponent))
        }
        try? fm.removeItem(at: src)
    }

    static func stagingDirectory(in root: URL) -> URL {
        root.appendingPathComponent("\(stagingPrefix)\(Int(Date().timeIntervalSince1970))", isDirectory: true)
    }

    private static func modificationDate(of url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
}
