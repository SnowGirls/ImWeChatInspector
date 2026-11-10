import Foundation

/// 从镜像库里读取账号自己的头像：contact.db 里有远程头像地址，
/// head_image.db 里通常还有一份本地缩略图（JPEG），离线也能显示。
enum AccountAvatarReader {
    static func avatarURL(account: String, dataRoot: URL) -> String? {
        let url = dataRoot.appendingPathComponent("xwechat_files/db_storage/contact/contact_decrypted.db")
        guard let db = try? SQLiteDatabase(path: url.path) else { return nil }
        let sql = """
            SELECT big_head_url, small_head_url FROM contact
            WHERE instr(?1, username) = 1
            ORDER BY length(username) DESC LIMIT 1
            """
        guard let rows = try? db.runQuery(sql, params: [account]), let row = rows.first else { return nil }
        for value in row {
            if case let .text(text) = value,
               let url = URL(string: text), url.scheme?.hasPrefix("http") == true {
                return text
            }
        }
        return nil
    }

    static func avatarImage(account: String, dataRoot: URL) -> Data? {
        let url = dataRoot.appendingPathComponent("xwechat_files/db_storage/head_image/head_image_decrypted.db")
        guard let db = try? SQLiteDatabase(path: url.path) else { return nil }
        let sql = """
            SELECT image_buffer FROM head_image
            WHERE instr(?1, username) = 1
            ORDER BY length(username) DESC LIMIT 1
            """
        return try? db.firstBlob(sql, params: [account])
    }
}
