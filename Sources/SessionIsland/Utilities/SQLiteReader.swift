import Foundation
import SQLite3

enum SQLiteValue {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)

    var stringValue: String? {
        switch self {
        case .text(let s): return s
        case .integer(let i): return String(i)
        case .real(let d): return String(d)
        case .null: return nil
        }
    }

    var intValue: Int? {
        switch self {
        case .integer(let i): return Int(i)
        case .real(let d): return Int(d)
        case .text(let s): return Int(s)
        case .null: return nil
        }
    }

    var int64Value: Int64? {
        switch self {
        case .integer(let i): return i
        case .real(let d): return Int64(d)
        case .text(let s): return Int64(s)
        case .null: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .real(let d): return d
        case .integer(let i): return Double(i)
        case .text(let s): return Double(s)
        case .null: return nil
        }
    }

    var boolValue: Bool {
        switch self {
        case .integer(let i): return i != 0
        case .real(let d): return d != 0
        case .text(let s):
            let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return low == "1" || low == "true" || low == "yes"
        case .null: return false
        }
    }
}

enum SQLiteReader {
    /// 只读打开 SQLite 数据库（不使用 immutable=1，以便感知 -wal 最新事务提交）
    /// 当数据库存在但因宿主刚完成 checkpoint 删除了 -wal 等原因导致普通只读打开返回 nil 时，自动降级为 immutable=1 URI 重试一次
    static func queryOptional(path: String, sql: String) -> [[String: SQLiteValue]]? {
        guard FileManager.default.fileExists(atPath: path) else {
            return []
        }

        if let rows = executeQuery(
            openTarget: path,
            flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
            sql: sql
        ) {
            return rows
        }

        let immutableURI = URL(fileURLWithPath: path).absoluteString + "?immutable=1"
        return executeQuery(
            openTarget: immutableURI,
            flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX,
            sql: sql
        )
    }

    private static func executeQuery(
        openTarget: String,
        flags: Int32,
        sql: String
    ) -> [[String: SQLiteValue]]? {
        var db: OpaquePointer?
        let openResult = sqlite3_open_v2(openTarget, &db, flags, nil)
        guard openResult == SQLITE_OK, let handle = db else {
            if let db {
                sqlite3_close_v2(db)
            }
            return nil
        }
        defer {
            sqlite3_close_v2(handle)
        }

        sqlite3_busy_timeout(handle, 400)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
            return nil
        }
        defer {
            sqlite3_finalize(statement)
        }

        let colCount = sqlite3_column_count(statement)
        var colNames: [String] = []
        colNames.reserveCapacity(Int(colCount))
        for i in 0..<colCount {
            if let cName = sqlite3_column_name(statement, i) {
                colNames.append(String(cString: cName))
            } else {
                colNames.append("col_\(i)")
            }
        }

        var rows: [[String: SQLiteValue]] = []
        var busyRetries = 0
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_ROW {
                var row: [String: SQLiteValue] = [:]
                for i in 0..<colCount {
                    let key = colNames[Int(i)]
                    let type = sqlite3_column_type(statement, i)
                    switch type {
                    case SQLITE_INTEGER:
                        row[key] = .integer(sqlite3_column_int64(statement, i))
                    case SQLITE_FLOAT:
                        row[key] = .real(sqlite3_column_double(statement, i))
                    case SQLITE_TEXT:
                        if let textPtr = sqlite3_column_text(statement, i) {
                            row[key] = .text(String(cString: textPtr))
                        } else {
                            row[key] = .null
                        }
                    default:
                        row[key] = .null
                    }
                }
                rows.append(row)
            } else if step == SQLITE_BUSY || step == SQLITE_LOCKED {
                busyRetries += 1
                if busyRetries > 20 {
                    return nil
                }
                usleep(10_000)
                continue
            } else if step == SQLITE_DONE {
                break
            } else {
                return nil
            }
        }

        return rows
    }

    static func query(path: String, sql: String) -> [[String: SQLiteValue]] {
        queryOptional(path: path, sql: sql) ?? []
    }
}

enum DateParser {
    private static let lock = NSLock()

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// 解析如 "2026-12-02 04:15:10.383667+00:00" 或标准 RFC3339 时间戳
    static func parseTimestamp(_ raw: String?) -> Date? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return nil
        }
        if s.hasPrefix("0001-01-01") {
            return nil
        }
        // 将空格分隔转为 'T' 以兼容 ISO8601DateFormatter
        if s.count >= 19, s[s.index(s.startIndex, offsetBy: 10)] == " " {
            let idx = s.index(s.startIndex, offsetBy: 10)
            s.replaceSubrange(idx...idx, with: "T")
        }
        // 处理超过3位或不定长的小数秒：截断为毫秒 3 位，或者直接剥离后加回小数秒
        var fractionalSeconds: TimeInterval = 0
        if let dotIdx = s.firstIndex(of: ".") {
            let afterDot = s.index(after: dotIdx)
            var endOfDigits = afterDot
            while endOfDigits < s.endIndex && s[endOfDigits].isNumber {
                endOfDigits = s.index(after: endOfDigits)
            }
            let fracStr = String(s[afterDot..<endOfDigits])
            if let fracNum = Double("0." + fracStr) {
                fractionalSeconds = fracNum
            }
            s.removeSubrange(dotIdx..<endOfDigits)
        }
        if !s.hasSuffix("Z") && !s.contains("+") && s.dropFirst(10).contains("-") == false {
            s += "Z"
        }

        lock.lock()
        defer { lock.unlock() }
        if let d = isoStandard.date(from: s) {
            return d.addingTimeInterval(fractionalSeconds)
        }
        if let d = isoFractional.date(from: s) {
            return d
        }
        return nil
    }

    /// 兼容秒或毫秒 Unix 时间戳
    static func dateFromUnix(_ value: Double?) -> Date? {
        guard let v = value, v > 1_000_000_000 else { return nil }
        if v > 100_000_000_000 {
            return Date(timeIntervalSince1970: v / 1000.0)
        }
        return Date(timeIntervalSince1970: v)
    }
}

enum TextSanitizer {
    static func cleanPreview(_ text: String?, maxLength: Int = 90) -> String {
        guard let text else { return "" }
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxLength else { return collapsed }
        let endIdx = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
        return String(collapsed[..<endIdx]) + "…"
    }
}
