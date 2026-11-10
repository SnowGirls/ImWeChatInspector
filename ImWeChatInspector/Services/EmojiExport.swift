import Foundation

/// 与 export-wechat-emoji 对齐的导出约定：下载目录下新建时间戳文件夹，
/// 每 50 个分一组，文件名取链接里的 m 参数。
enum EmojiExport {
    static let groupSize = 50

    static func timestamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter.string(from: date)
    }

    static func rootFolder(in downloads: URL, date: Date = Date()) -> URL {
        let baseName = "ImWeChatEmoji_\(timestamp(date))"
        var candidate = downloads.appendingPathComponent(baseName, isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = downloads.appendingPathComponent("\(baseName)_\(suffix)", isDirectory: true)
            suffix += 1
        }
        return candidate
    }

    static func groupFolderName(_ index: Int) -> String {
        let group = index / groupSize
        let start = group * groupSize + 1
        let end = (group + 1) * groupSize
        return "\(start)_\(end)"
    }

    /// 参考实现：文件名优先取 URL 的 m 参数（通常是 md5），否则用六位序号。
    static func fileKey(for item: EmoticonItem, index: Int) -> String {
        if let raw = item.urls.first,
           let components = URLComponents(string: raw),
           let value = components.queryItems?.first(where: { $0.name == "m" })?.value,
           !value.isEmpty {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
            let sanitized = value.unicodeScalars
                .map { allowed.contains($0) ? String($0) : "_" }
                .joined()
            if !sanitized.isEmpty {
                return sanitized
            }
        }
        return String(format: "%06d", index + 1)
    }

    /// 避免 m 参数重复时互相覆盖（参考实现追加 _2、_3…）。
    static func uniqueFileKeys(for items: [EmoticonItem]) -> [String] {
        var counts: [String: Int] = [:]
        return items.enumerated().map { index, item in
            let base = fileKey(for: item, index: index)
            let count = (counts[base] ?? 0) + 1
            counts[base] = count
            return count == 1 ? base : "\(base)_\(count)"
        }
    }

    struct Progress: Sendable {
        let processed: Int
        let total: Int
        let succeeded: Int
        let failed: Int
    }

    struct Summary: Sendable {
        let folder: URL
        let total: Int
        let succeeded: Int
        let failed: Int
    }

    static func downloadsDirectory() -> URL? {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Downloads", isDirectory: true)
    }

    /// 导出到「下载/ImWeChatEmoji_时间戳」，每 50 个一组，只写 gif/png/jpg/webp。
    static func run(
        items: [EmoticonItem],
        cacheRoot: URL?,
        localKey: Data?,
        downloads: URL,
        dbKey: String?,
        report: @escaping @MainActor (Progress) -> Void
    ) async throws -> Summary {
        let fileManager = FileManager.default
        let root = rootFolder(in: downloads)

        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let metadata: [String: Any] = [
            "emoticon_urls": items.map { $0.urls.first ?? "" },
            "dbkey": dbKey ?? ""
        ]
        let metadataData = try JSONSerialization.data(
            withJSONObject: metadata,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try metadataData.write(
            to: root.appendingPathComponent("emoji_exported.json"),
            options: .atomic
        )

        let fileKeys = uniqueFileKeys(for: items)
        var succeeded = 0
        var failed = 0
        var createdGroups = Set<Int>()

        for (index, item) in items.enumerated() {
            let groupIndex = index / groupSize
            let groupFolder = root.appendingPathComponent(
                groupFolderName(index),
                isDirectory: true
            )
            if createdGroups.insert(groupIndex).inserted {
                try? fileManager.createDirectory(at: groupFolder, withIntermediateDirectories: true)
            }

            if let payload = await EmojiImageLoader.shared.exportableData(
                for: item,
                cacheRoot: cacheRoot,
                localKey: localKey
            ) {
                let fileURL = groupFolder.appendingPathComponent("\(fileKeys[index]).\(payload.ext)")
                do {
                    try payload.data.write(to: fileURL, options: .atomic)
                    succeeded += 1
                } catch {
                    failed += 1
                }
            } else {
                failed += 1
            }

            let done = index + 1
            await report(
                Progress(processed: done, total: items.count, succeeded: succeeded, failed: failed)
            )
        }

        return Summary(folder: root, total: items.count, succeeded: succeeded, failed: failed)
    }
}
