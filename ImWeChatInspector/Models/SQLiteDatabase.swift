import Foundation
import SQLite3

enum SQLValue: Hashable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Int64)

    var displayText: String {
        switch self {
        case .null:
            return "NULL"
        case .integer(let value):
            return String(value)
        case .real(let value):
            return value.formatted(.number.precision(.fractionLength(0...6)))
        case .text(let value):
            return value.count > 300 ? String(value.prefix(300)) + "…" : value
        case .blob(let count):
            return "<\(count) bytes>"
        }
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}

struct ColumnInfo: Identifiable, Hashable {
    let position: Int
    let name: String
    let declaredType: String
    let isPrimaryKey: Bool

    var id: Int { position }

    var isBlob: Bool {
        declaredType.uppercased().contains("BLOB")
    }

    var isTextLike: Bool {
        let upper = declaredType.uppercased()
        return upper.isEmpty || upper.contains("CHAR") || upper.contains("TEXT") || upper.contains("CLOB")
    }

    var typeLabel: String {
        declaredType.isEmpty ? "ANY" : declaredType
    }
}

struct TableInfo: Identifiable, Hashable {
    let name: String
    let kind: String
    var id: String { "\(kind):\(name)" }
    var isView: Bool { kind == "view" }
}

struct QueryResult {
    let columns: [ColumnInfo]
    let rows: [[SQLValue]]
    let cappedTotal: Int64?
}

enum SQLiteError: LocalizedError {
    case open(String)
    case query(String)

    var errorDescription: String? {
        switch self {
        case .open(let message):
            return "打开数据库失败：\(message)"
        case .query(let message):
            return "查询失败：\(message)"
        }
    }
}

/// 只读 SQLite 封装。所有方法内部加锁，可跨线程调用。
final class SQLiteDatabase: @unchecked Sendable {
    private var handle: OpaquePointer?
    private let lock = NSLock()
    let path: String

    private static let countCap: Int64 = 1_000_001

    init(path: String) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 rc=\(rc)"
            sqlite3_close_v2(db)
            throw SQLiteError.open(message)
        }
        sqlite3_busy_timeout(db, 3_000)
        self.handle = db
        self.path = path
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    private func withDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { throw SQLiteError.query("数据库已关闭") }
        return try body(handle)
    }

    private static func quoteIdentifier(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func escapeLikePattern(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private static func makeStatement(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteError.query(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private static func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    // MARK: - Schema

    func tables() throws -> [TableInfo] {
        try withDB { db in
            let sql = """
                SELECT name, type FROM sqlite_master
                WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%'
                ORDER BY (type = 'view'), name COLLATE NOCASE
                """
            let stmt = try Self.makeStatement(db, sql)
            defer { sqlite3_finalize(stmt) }

            var raw: [TableInfo] = []
            var virtualTableNames = Set<String>()
            while sqlite3_step(stmt) == SQLITE_ROW {
                let name = String(cString: sqlite3_column_text(stmt, 0))
                let kind = String(cString: sqlite3_column_text(stmt, 1))
                raw.append(TableInfo(name: name, kind: kind))
            }

            let virtualSQL = "SELECT name FROM sqlite_master WHERE type = 'table' AND sql LIKE 'CREATE VIRTUAL TABLE%'"
            let vStmt = try Self.makeStatement(db, virtualSQL)
            defer { sqlite3_finalize(vStmt) }
            while sqlite3_step(vStmt) == SQLITE_ROW {
                virtualTableNames.insert(String(cString: sqlite3_column_text(vStmt, 0)).lowercased())
            }

            let shadowSuffixes = ["_data", "_idx", "_content", "_docsize", "_config", "_segments", "_segdir", "_stat"]
            let names = Set(raw.map { $0.name.lowercased() })
            let filtered = raw.filter { table in
                for suffix in shadowSuffixes where table.name.lowercased().hasSuffix(suffix) {
                    let base = String(table.name.lowercased().dropLast(suffix.count))
                    if names.contains(base) || virtualTableNames.contains(base) {
                        return false
                    }
                }
                return true
            }
            return filtered
        }
    }

    func columns(of table: String) throws -> [ColumnInfo] {
        try withDB { db in
            let stmt = try Self.makeStatement(db, "PRAGMA table_info(\(Self.quoteIdentifier(table)))")
            defer { sqlite3_finalize(stmt) }

            var columns: [ColumnInfo] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let position = Int(sqlite3_column_int(stmt, 0))
                let namePtr = sqlite3_column_text(stmt, 1)
                let typePtr = sqlite3_column_text(stmt, 2)
                let pk = sqlite3_column_int(stmt, 5) != 0
                columns.append(
                    ColumnInfo(
                        position: position,
                        name: namePtr.map { String(cString: $0) } ?? "col\(position)",
                        declaredType: typePtr.map { String(cString: $0) } ?? "",
                        isPrimaryKey: pk
                    )
                )
            }
            if columns.isEmpty {
                throw SQLiteError.query("表 \(table) 不存在或没有可用列")
            }
            return columns
        }
    }

    // MARK: - Queries

    private func filterClause(for columns: [ColumnInfo], term: String) -> (sql: String, params: [String])? {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidates = columns.filter(\.isTextLike).prefix(12)
        guard !candidates.isEmpty else { return nil }
        let pattern = "%" + Self.escapeLikePattern(trimmed) + "%"
        let clauses = candidates.map { "\(Self.quoteIdentifier($0.name)) LIKE ? ESCAPE '\\'" }
        return (clauses.joined(separator: " OR "), Array(repeating: pattern, count: clauses.count))
    }

    private func selectList(_ columns: [ColumnInfo]) -> String {
        columns
            .map { column in
                let quoted = Self.quoteIdentifier(column.name)
                return column.isBlob ? "length(\(quoted))" : quoted
            }
            .joined(separator: ", ")
    }

    func countRows(table: String, columns: [ColumnInfo], filter: String) -> Int64? {
        do {
            return try withDB { db in
                let filterPart = self.filterClause(for: columns, term: filter)
                var sql = "SELECT count(*) FROM (SELECT 1 FROM \(Self.quoteIdentifier(table))"
                if let filterPart { sql += " WHERE \(filterPart.sql)" }
                sql += " LIMIT \(Self.countCap))"
                let stmt = try Self.makeStatement(db, sql)
                defer { sqlite3_finalize(stmt) }
                if let filterPart {
                    for (offset, value) in filterPart.params.enumerated() {
                        Self.bindText(stmt, Int32(offset + 1), value)
                    }
                }
                guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
                return sqlite3_column_int64(stmt, 0)
            }
        } catch {
            return nil
        }
    }

    func fetchPage(table: String, columns: [ColumnInfo], filter: String, offset: Int, limit: Int) throws -> [[SQLValue]] {
        try withDB { db in
            let filterPart = self.filterClause(for: columns, term: filter)
            var sql = "SELECT \(self.selectList(columns)) FROM \(Self.quoteIdentifier(table))"
            if let filterPart { sql += " WHERE \(filterPart.sql)" }
            sql += " LIMIT ? OFFSET ?"

            let stmt = try Self.makeStatement(db, sql)
            defer { sqlite3_finalize(stmt) }

            var index: Int32 = 1
            if let filterPart {
                for value in filterPart.params {
                    Self.bindText(stmt, index, value)
                    index += 1
                }
            }
            sqlite3_bind_int(stmt, index, Int32(limit))
            sqlite3_bind_int(stmt, index + 1, Int32(offset))

            var rows: [[SQLValue]] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                if rc != SQLITE_ROW {
                    throw SQLiteError.query(String(cString: sqlite3_errmsg(db)))
                }
                var row: [SQLValue] = []
                row.reserveCapacity(columns.count)
                for columnIndex in 0..<columns.count {
                    let ci = Int32(columnIndex)
                    switch sqlite3_column_type(stmt, ci) {
                    case SQLITE_INTEGER:
                        row.append(.integer(sqlite3_column_int64(stmt, ci)))
                    case SQLITE_FLOAT:
                        row.append(.real(sqlite3_column_double(stmt, ci)))
                    case SQLITE_TEXT:
                        if let ptr = sqlite3_column_text(stmt, ci) {
                            row.append(.text(String(cString: ptr)))
                        } else {
                            row.append(.null)
                        }
                    case SQLITE_BLOB:
                        row.append(.blob(Int64(sqlite3_column_bytes(stmt, ci))))
                    default:
                        row.append(.null)
                    }
                }
                rows.append(row)
            }
            return rows
        }
    }

    // MARK: - CSV

    func firstBlob(_ sql: String, params: [String] = []) throws -> Data? {
        try withDB { db in
            let stmt = try Self.makeStatement(db, sql)
            defer { sqlite3_finalize(stmt) }
            for (offset, value) in params.enumerated() {
                Self.bindText(stmt, Int32(offset + 1), value)
            }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            guard let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
            let count = Int(sqlite3_column_bytes(stmt, 0))
            guard count > 0 else { return nil }
            return Data(bytes: bytes, count: count)
        }
    }

    /// 读取单列 BLOB（如消息库里的压缩 message_content）。
    func runBlobQuery(_ sql: String, params: [String] = []) throws -> [Data] {
        try withDB { db in
            let stmt = try Self.makeStatement(db, sql)
            defer { sqlite3_finalize(stmt) }
            for (offset, value) in params.enumerated() {
                Self.bindText(stmt, Int32(offset + 1), value)
            }

            var blobs: [Data] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                if rc != SQLITE_ROW {
                    throw SQLiteError.query(String(cString: sqlite3_errmsg(db)))
                }
                guard let bytes = sqlite3_column_blob(stmt, 0) else { continue }
                let count = Int(sqlite3_column_bytes(stmt, 0))
                if count > 0 {
                    blobs.append(Data(bytes: bytes, count: count))
                }
            }
            return blobs
        }
    }

    /// 读取「整数时间戳 + BLOB」两列（如消息库的 create_time 与压缩 message_content）。
    func runTimestampedBlobQuery(_ sql: String, params: [String] = []) throws -> [(time: Int64, blob: Data)] {
        try withDB { db in
            let stmt = try Self.makeStatement(db, sql)
            defer { sqlite3_finalize(stmt) }
            for (offset, value) in params.enumerated() {
                Self.bindText(stmt, Int32(offset + 1), value)
            }

            var rows: [(Int64, Data)] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                if rc != SQLITE_ROW {
                    throw SQLiteError.query(String(cString: sqlite3_errmsg(db)))
                }
                let time = sqlite3_column_int64(stmt, 0)
                guard let bytes = sqlite3_column_blob(stmt, 1) else { continue }
                let count = Int(sqlite3_column_bytes(stmt, 1))
                if count > 0 {
                    rows.append((time, Data(bytes: bytes, count: count)))
                }
            }
            return rows
        }
    }

    func runQuery(_ sql: String, params: [String] = []) throws -> [[SQLValue]] {        try withDB { db in
            let stmt = try Self.makeStatement(db, sql)
            defer { sqlite3_finalize(stmt) }
            for (offset, value) in params.enumerated() {
                Self.bindText(stmt, Int32(offset + 1), value)
            }

            let columnCount = sqlite3_column_count(stmt)
            var rows: [[SQLValue]] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                if rc != SQLITE_ROW {
                    throw SQLiteError.query(String(cString: sqlite3_errmsg(db)))
                }
                var row: [SQLValue] = []
                row.reserveCapacity(Int(columnCount))
                for index in 0..<columnCount {
                    switch sqlite3_column_type(stmt, index) {
                    case SQLITE_INTEGER:
                        row.append(.integer(sqlite3_column_int64(stmt, index)))
                    case SQLITE_FLOAT:
                        row.append(.real(sqlite3_column_double(stmt, index)))
                    case SQLITE_TEXT:
                        if let ptr = sqlite3_column_text(stmt, index) {
                            row.append(.text(String(cString: ptr)))
                        } else {
                            row.append(.null)
                        }
                    case SQLITE_BLOB:
                        row.append(.blob(Int64(sqlite3_column_bytes(stmt, index))))
                    default:
                        row.append(.null)
                    }
                }
                rows.append(row)
            }
            return rows
        }
    }

    func exportCSV(table: String, columns: [ColumnInfo], filter: String, to url: URL) throws -> Int {
        let temporaryURL = url.appendingPathExtension("partial")
        FileManager.default.createFile(atPath: temporaryURL.path, contents: nil)
        guard let stream = OutputStream(url: temporaryURL, append: false) else {
            throw SQLiteError.query("无法写入 \(url.path)")
        }
        stream.open()
        defer {
            stream.close()
            try? FileManager.default.removeItem(at: temporaryURL)
        }

        func write(_ text: String) {
            let bytes = Array(text.utf8)
            bytes.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                _ = stream.write(base, maxLength: buffer.count)
            }
        }

        func csvField(_ value: SQLValue) -> String {
            let raw: String
            switch value {
            case .null: raw = ""
            case .integer(let v): raw = String(v)
            case .real(let v): raw = String(v)
            case .text(let v): raw = v
            case .blob(let n): raw = "<blob \(n) bytes>"
            }
            if raw.contains("\"") || raw.contains(",") || raw.contains("\n") || raw.contains("\r") {
                return "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return raw
        }

        write("\u{FEFF}")
        write(columns.map { csvField(.text($0.name)) }.joined(separator: ",") + "\r\n")

        var exported = 0
        var offset = 0
        let pageSize = 1_000
        while true {
            let rows = try fetchPage(table: table, columns: columns, filter: filter, offset: offset, limit: pageSize)
            if rows.isEmpty { break }
            var chunk = ""
            for row in rows {
                chunk += row.map(csvField).joined(separator: ",") + "\r\n"
            }
            write(chunk)
            exported += rows.count
            if rows.count < pageSize { break }
            offset += pageSize
        }

        stream.close()
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporaryURL)
        } else {
            try FileManager.default.moveItem(at: temporaryURL, to: url)
        }
        return exported
    }
}
