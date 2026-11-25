import Foundation

enum EmoticonOrigin: String, Hashable {
    /// kNonStoreEmoticonTable：收藏的「我的表情」
    case favorite
    /// 已下载的表情包
    case store
    /// 聊天消息里的表情（仅存在于消息库与本地缓存）
    case chat
}

struct EmoticonItem: Identifiable, Hashable {
    let md5: String
    let packageID: String?
    let packageName: String?
    let caption: String
    let aesKey: String?
    let urls: [String]
    let packageCacheID: String?
    let thumbOffset: Int?
    let thumbSize: Int?
    let fileOffset: Int?
    let fileSize: Int?
    let origin: EmoticonOrigin
    /// 最近一次在聊天里出现的时间（Unix 秒）；表情库本身没有可靠时间字段，未知时为 nil。
    let timestamp: Int64?

    var id: String {
        (packageID ?? origin.rawValue) + ":" + md5
    }

    var displayName: String {
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(md5.prefix(8)) : trimmed
    }

    var timestampText: String? {
        guard let timestamp, timestamp > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(timestamp))
            .formatted(date: .abbreviated, time: .shortened)
    }

    func withTimestamp(_ value: Int64?) -> EmoticonItem {
        guard let value, value > 0, timestamp == nil else { return self }
        return EmoticonItem(
            md5: md5,
            packageID: packageID,
            packageName: packageName,
            caption: caption,
            aesKey: aesKey,
            urls: urls,
            packageCacheID: packageCacheID,
            thumbOffset: thumbOffset,
            thumbSize: thumbSize,
            fileOffset: fileOffset,
            fileSize: fileSize,
            origin: origin,
            timestamp: value
        )
    }

    /// 与 export-wechat-emoji 对齐：用 StickerHub 补全表情包的远端链接（下载链接优先）。
    func addingURLs(_ extra: [String]) -> EmoticonItem {
        guard !extra.isEmpty else { return self }
        return EmoticonItem(
            md5: md5,
            packageID: packageID,
            packageName: packageName,
            caption: caption,
            aesKey: aesKey,
            urls: EmoticonURLs.ranked(from: extra + urls),
            packageCacheID: packageCacheID,
            thumbOffset: thumbOffset,
            thumbSize: thumbSize,
            fileOffset: fileOffset,
            fileSize: fileSize,
            origin: origin,
            timestamp: timestamp
        )
    }

    /// 最新的在最前；没有时间的保持原有相对顺序排在后面（Swift sort 不稳定，需自带序号）。
    static func sortedNewestFirst(_ items: [EmoticonItem]) -> [EmoticonItem] {
        items.enumerated()
            .sorted { lhs, rhs in
                let l = lhs.element.timestamp ?? 0
                let r = rhs.element.timestamp ?? 0
                if l != r { return l > r }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}

enum EmoticonCatalogError: LocalizedError {
    case databaseUnavailable
    case query(String)

    var errorDescription: String? {
        switch self {
        case .databaseUnavailable:
            return "还没有解密后的表情库，请先完成一键抓取"
        case .query(let message):
            return "读取表情库失败：\(message)"
        }
    }
}

enum EmoticonCatalog {
    /// WeChat内置的骰子/猜拳随机表情，只有标识没有图片资源。
    private static let placeholderMD5s: Set<String> = ["dice_emoticon_md5", "jsb_emoticon_md5"]

    private struct NonStoreMeta {
        let aesKey: String?
        let urls: [String]
    }

    static func load(from database: DatabaseEntry) throws -> [EmoticonItem] {
        let db: SQLiteDatabase
        do {
            db = try SQLiteDatabase(path: database.url.path)
        } catch {
            throw EmoticonCatalogError.query(error.localizedDescription)
        }

        var nonStore: [EmoticonItem] = []
        var nonStoreByMD5: [String: NonStoreMeta] = [:]

        do {
            let rows = try db.runQuery(
                "SELECT md5, caption, aes_key, thumb_url, tp_url, cdn_url, extern_url, encrypt_url FROM kNonStoreEmoticonTable"
            )
            for row in rows {
                let md5 = text(row, 0).trimmingCharacters(in: .whitespaces).lowercased()
                guard !md5.isEmpty, !placeholderMD5s.contains(md5) else { continue }
                let caption = text(row, 1)
                let aesKey = normalizeKey(text(row, 2))
                let urls = EmoticonURLs.ranked(from: [
                    text(row, 5), text(row, 4), text(row, 3), text(row, 6), text(row, 7),
                ])
                nonStoreByMD5[md5] = NonStoreMeta(aesKey: aesKey, urls: urls)
                nonStore.append(
                    EmoticonItem(
                        md5: md5,
                        packageID: nil,
                        packageName: nil,
                        caption: caption,
                        aesKey: aesKey,
                        urls: urls,
                        packageCacheID: nil,
                        thumbOffset: nil,
                        thumbSize: nil,
                        fileOffset: nil,
                        fileSize: nil,
                        origin: .favorite,
                        timestamp: nil
                    )
                )
            }
        } catch {
            throw EmoticonCatalogError.query(error.localizedDescription)
        }

        var store: [EmoticonItem] = []
        do {
            let packageRows = try db.runQuery(
                """
                SELECT package_id_, package_name_ FROM kStoreEmoticonPackageTable
                WHERE coalesce(download_status_, 0) = 1 AND coalesce(remove_time_, 0) = 0
                ORDER BY sort_order_ ASC
                """
            )
            var packageNames: [String: String] = [:]
            for row in packageRows {
                let id = text(row, 0)
                guard !id.isEmpty else { continue }
                packageNames[id] = text(row, 1)
            }

            let captions = loadCaptions(from: db)
            let fileRows = try db.runQuery(
                """
                SELECT package_id_, md5_, sort_order_, thumb_offset_, thumb_size_,
                       emoticon_offset_, emoticon_size_
                FROM kStoreEmoticonFilesTable
                ORDER BY package_id_ ASC, sort_order_ ASC
                """
            )
            var seen = Set<String>()
            for row in fileRows {
                let packageID = text(row, 0)
                let md5 = text(row, 1).trimmingCharacters(in: .whitespaces).lowercased()
                guard !md5.isEmpty, let packageName = packageNames[packageID] else { continue }
                let key = packageID + ":" + md5
                guard seen.insert(key).inserted else { continue }
                let meta = nonStoreByMD5[md5]
                store.append(
                    EmoticonItem(
                        md5: md5,
                        packageID: packageID,
                        packageName: packageName,
                        caption: captions[key] ?? "",
                        aesKey: meta?.aesKey,
                        urls: meta?.urls ?? [],
                        packageCacheID: EmoticonKeyResolver.md5Hex(packageID),
                        thumbOffset: integer(row, 3),
                        thumbSize: integer(row, 4),
                        fileOffset: integer(row, 5),
                        fileSize: integer(row, 6),
                        origin: .store,
                        timestamp: nil
                    )
                )
            }
        } catch {
            // 没装表情包时该表可能不存在，忽略
        }

        return nonStore + store
    }

    /// 商店表情标题：优先中文，其次默认语言。
    private static func loadCaptions(from db: SQLiteDatabase) -> [String: String] {
        let rows = (try? db.runQuery(
            "SELECT package_id_, md5_, language_, caption_ FROM kStoreEmoticonCaptionsTable"
        )) ?? []
        var best: [String: (priority: Int, caption: String)] = [:]
        for row in rows {
            let key = text(row, 0) + ":" + text(row, 1).trimmingCharacters(in: .whitespaces).lowercased()
            let caption = text(row, 3).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !caption.isEmpty else { continue }
            let language = text(row, 2).lowercased()
            let priority: Int
            switch language {
            case "zh_cn": priority = 3
            case "zh_tw": priority = 2
            case "default": priority = 1
            default: priority = 0
            }
            if let current = best[key], current.priority >= priority { continue }
            best[key] = (priority, caption)
        }
        return best.mapValues(\.caption)
    }

    private static func text(_ row: [SQLValue], _ index: Int) -> String {
        guard index < row.count else { return "" }
        switch row[index] {
        case .text(let value): return value
        case .integer(let value): return String(value)
        default: return ""
        }
    }

    private static func integer(_ row: [SQLValue], _ index: Int) -> Int? {
        guard index < row.count else { return nil }
        switch row[index] {
        case .integer(let value): return Int(value)
        case .text(let value): return Int(value)
        default: return nil
        }
    }

    private static func normalizeKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.count == 32, trimmed.allSatisfy(\.isHexDigit) else { return nil }
        return trimmed
    }
}

/// 借鉴 export-wechat-emoji 的 URL 打分：优先可直连的 stodownload 链接，压制防盗链地址。
enum EmoticonURLs {
    static func ranked(from fields: [String]) -> [String] {
        var seen = Set<String>()
        var scored: [(score: Int, url: String)] = []

        for field in fields {
            for raw in extract(from: field) {
                for variant in candidates(from: raw) where seen.insert(variant).inserted {
                    scored.append((score(variant), variant))
                }
            }
        }

        return scored
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.url.count > $1.url.count
            }
            .map(\.url)
    }

    /// 与 export-wechat-emoji 对齐：统一 https，并把 vweixinf 换成 wxapp
    /// （wxapp 是官方直连域名，优先用 https，失败再回落 http）。
    private static func candidates(from raw: String) -> [String] {
        var out: [String] = []
        var url = raw
        if url.hasPrefix("http://") {
            url = "https://" + url.dropFirst("http://".count)
        }
        out.append(url)
        if url.contains("vweixinf.tc.qq.com") {
            let wxapp = url.replacingOccurrences(of: "vweixinf.tc.qq.com", with: "wxapp.tc.qq.com")
            out.append(wxapp)
            if wxapp.hasPrefix("https://") {
                out.append("http://" + wxapp.dropFirst("https://".count))
            }
        }
        return out
    }

    private static func score(_ url: String) -> Int {
        let text = url.lowercased()
        var score = 0
        if text.hasPrefix("https://") { score += 20 }
        if text.contains("/stodownload") { score += 1000 }
        if text.contains("wxapp.tc.qq.com") {
            score += 500
        } else if text.contains("vweixinf.tc.qq.com") {
            score += 400
        }
        if text.contains("filekey=") { score += 100 }
        if text.contains("m=") { score += 50 }
        if text.contains("mmbiz.qpic.cn") { score -= 300 }
        if text.contains("/mmemoticon/") { score -= 100 }
        return score
    }

    private static func extract(from value: String) -> [String] {
        var out: [String] = []
        var searchRange = value.startIndex..<value.endIndex
        while searchRange.lowerBound < searchRange.upperBound {
            let http = value.range(of: "http://", range: searchRange)
            let https = value.range(of: "https://", range: searchRange)
            let start: String.Index
            switch (http?.lowerBound, https?.lowerBound) {
            case let (left?, right?): start = min(left, right)
            case let (left?, nil): start = left
            case let (nil, right?): start = right
            case (nil, nil): return out
            }
            let remainder = value[start...]
            let end = remainder.firstIndex { character in
                character.isWhitespace || "\"'<>\\".contains(character)
            } ?? value.endIndex
            if end > start {
                out.append(String(value[start..<end]))
            }
            searchRange = end..<value.endIndex
        }
        return out
    }
}
