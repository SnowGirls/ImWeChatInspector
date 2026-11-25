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
                    guard let md5 = md5(of: row.blob) else { continue }
                    let time = row.time > 0 ? row.time : nil
                    if let time {
                        result.times[md5] = max(result.times[md5] ?? 0, time)
                    }
                    guard seen.insert(md5).inserted else { continue }
                    result.items.append(
                        EmoticonItem(
                            md5: md5,
                            packageID: nil,
                            packageName: "聊天表情",
                            caption: "",
                            aesKey: nil,
                            urls: [],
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

    private static func md5(of content: Data) -> String? {
        let raw: Data
        if Zstd.isZstd(content) {
            guard let decompressed = Zstd.decompress(content) else { return nil }
            raw = decompressed
        } else {
            raw = content
        }
        guard let xml = String(data: raw, encoding: .utf8) else { return nil }
        return parseMD5(xml)
    }

    private static let emojiPattern = try! NSRegularExpression(
        pattern: "<emoji[^>]*\\bmd5=\"([0-9a-fA-F]{32})\""
    )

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
