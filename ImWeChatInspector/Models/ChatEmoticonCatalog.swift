import Foundation

/// 聊天窗口里的自定义表情不在 emoticon.db，而是散落在消息库：
/// 每个会话一张 `Msg_<hash>` 表，`local_type = 47`，message_content 是
/// zstd 压缩的 `<msg><emoji md5="..."/></msg>`。这里只负责找出这些 md5，
/// 图片仍交给 EmojiImageLoader 从 business/emoticon 缓存解密。
enum ChatEmoticonCatalog {
    struct Scan {
        /// 仅含 emoticon.db 里没有的 md5（收藏/表情包优先）。
        var items: [EmoticonItem] = []
        /// md5 -> 最近一次出现的 Unix 秒，用于按时间排序（收藏也能借此补全时间）。
        var times: [String: Int64] = [:]
        /// md5 -> cdnurl（收到的表情可能不在本地缓存，导出/预览时需要下载兜底）。
        var urls: [String: String] = [:]
    }

    /// `excluding` 传入 emoticon.db 里已有的 md5：收藏/表情包优先，聊天表情只补缺。
    static func scan(from databases: [DatabaseEntry], excluding known: Set<String>) -> Scan {
        var seen = known
        var result = Scan()

        for database in messageDatabases(in: databases) {
            guard let db = try? SQLiteDatabase(path: database.url.path),
                  let tables = try? db.tables()
            else { continue }

            for table in tables where table.name.hasPrefix("Msg_") {
                guard let rows = try? db.runTimestampedBlobQuery(
                    "SELECT create_time, message_content FROM \(quote(table.name)) "
                        + "WHERE local_type = 47 AND message_content IS NOT NULL"
                ) else { continue }

                for row in rows {
                    guard let parsed = parse(row.blob) else { continue }
                    let md5 = parsed.md5
                    let time = row.time > 0 ? row.time : nil
                    if let time {
                        result.times[md5] = max(result.times[md5] ?? 0, time)
                    }
                    if let url = parsed.cdnURL {
                        result.urls[md5] = url
                    }
                    guard seen.insert(md5).inserted else { continue }
                    result.items.append(
                        EmoticonItem(
                            md5: md5,
                            packageID: nil,
                            packageName: "聊天表情",
                            caption: "",
                            aesKey: nil,
                            urls: parsed.cdnURL.map { [$0] } ?? [],
                            packageCacheID: nil,
                            thumbOffset: nil,
                            thumbSize: nil,
                            fileOffset: nil,
                            fileSize: nil,
                            origin: .chat,
                            timestamp: time
                        )
                    )
                }
            }
        }
        return result
    }

    private static func messageDatabases(in databases: [DatabaseEntry]) -> [DatabaseEntry] {
        databases.filter { entry in
            guard entry.relativePath.lowercased().contains("/db_storage/message/") else { return false }
            let name = entry.url.lastPathComponent.lowercased()
            return (name.hasPrefix("message_") || name.hasPrefix("biz_message_"))
                && !name.hasPrefix("message_fts")
                && !name.hasPrefix("message_resource")
        }
    }

    private static func parse(_ content: Data) -> (md5: String, cdnURL: String?)? {
        let raw: Data
        if Zstd.isZstd(content) {
            guard let decompressed = Zstd.decompress(content) else { return nil }
            raw = decompressed
        } else {
            raw = content
        }
        guard let xml = String(data: raw, encoding: .utf8) else { return nil }
        guard let md5 = parseMD5(xml) else { return nil }
        return (md5, cdnURL(from: xml))
    }

    private static let emojiPattern = try! NSRegularExpression(
        pattern: "<emoji[^>]*\\bmd5=\"([0-9a-fA-F]{32})\""
    )

    /// 收到的/移动端发来的表情才有 cdnurl；桌面端自己发的极简 XML 里没有。
    private static let cdnURLPattern = try! NSRegularExpression(
        pattern: "\\bcdnurl\\s*=\\s*\"([^\"]+)\""
    )

    private static func cdnURL(from xml: String) -> String? {
        let range = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        guard let match = cdnURLPattern.firstMatch(in: xml, range: range),
              let urlRange = Range(match.range(at: 1), in: xml)
        else { return nil }
        return xml[urlRange]
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#38;", with: "&")
    }

    private static func parseMD5(_ xml: String) -> String? {
        let range = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        guard let match = emojiPattern.firstMatch(in: xml, range: range),
              let md5Range = Range(match.range(at: 1), in: xml)
        else { return nil }
        return xml[md5Range].lowercased()
    }

    private static func quote(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
