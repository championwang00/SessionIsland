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
    /// 只读打开 SQLite 数据库（R6：绝不使用 immutable=1，以便感知 -wal 最新事务提交）
    /// 打开/查询失败返回 nil，由调用方（CollectorCache）复用上一帧结果，避免读到 checkpoint 之前的旧状态
    static func queryOptional(path: String, sql: String) -> [[String: SQLiteValue]]? {
        guard FileManager.default.fileExists(atPath: path) else {
            return []
        }
        return executeQuery(
            openTarget: path,
            flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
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
    private static var cache: [String: Date] = [:]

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
    /// C3：先走手写快速路径（固定格式，无锁无 Formatter），失败再按字符串缓存走 ISO8601DateFormatter
    static func parseTimestamp(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw.hasPrefix("0001-01-01") { return nil }
        if let fast = fastParse(raw) { return fast }

        lock.lock()
        if let hit = cache[raw] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let parsed = slowParse(raw)
        if let parsed {
            lock.lock()
            if cache.count > 4096 { cache.removeAll(keepingCapacity: true) }
            cache[raw] = parsed
            lock.unlock()
        }
        return parsed
    }

    /// 固定格式 `YYYY-MM-DD[ T]HH:MM:SS[.f{1,9}][Z|±HH:MM|±HHMM]` 的手写解析
    static func fastParse(_ s: String) -> Date? {
        var utf8 = Array(s.utf8)
        while let last = utf8.last, last == 0x20 || last == 0x0A || last == 0x0D || last == 0x09 { utf8.removeLast() }
        let n = utf8.count
        guard n >= 19 else { return nil }
        func digits(_ start: Int, _ len: Int) -> Int? {
            var v = 0
            for i in start..<(start + len) {
                let c = utf8[i]
                guard c >= 0x30 && c <= 0x39 else { return nil }
                v = v * 10 + Int(c - 0x30)
            }
            return v
        }
        guard utf8[4] == 0x2D, utf8[7] == 0x2D, (utf8[10] == 0x20 || utf8[10] == 0x54),
              utf8[13] == 0x3A, utf8[16] == 0x3A,
              let year = digits(0, 4), let month = digits(5, 2), let day = digits(8, 2),
              let hour = digits(11, 2), let minute = digits(14, 2), let second = digits(17, 2),
              (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61 else {
            return nil
        }
        var idx = 19
        var frac: Double = 0
        if idx < n, utf8[idx] == 0x2E {
            idx += 1
            var scale = 0.1
            var any = false
            while idx < n, utf8[idx] >= 0x30, utf8[idx] <= 0x39 {
                frac += Double(utf8[idx] - 0x30) * scale
                scale /= 10
                idx += 1
                any = true
            }
            if !any { return nil }
        }
        var offsetSec = 0
        if idx < n {
            let c = utf8[idx]
            if c == 0x5A || c == 0x7A { // Z
                idx += 1
            } else if c == 0x2B || c == 0x2D { // + / -
                let sign = (c == 0x2B) ? 1 : -1
                idx += 1
                guard idx + 2 <= n, let oh = digits(idx, 2) else { return nil }
                idx += 2
                var om = 0
                if idx < n, utf8[idx] == 0x3A { idx += 1 }
                if idx + 2 <= n, let m = digits(idx, 2) {
                    om = m
                    idx += 2
                }
                offsetSec = sign * (oh * 3600 + om * 60)
            } else {
                return nil
            }
        }
        guard idx == n else { return nil }
        // days from civil (Howard Hinnant)
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let epoch = Double(days * 86_400 + hour * 3600 + minute * 60 + second - offsetSec) + frac
        return Date(timeIntervalSince1970: epoch)
    }

    private static func slowParse(_ raw: String) -> Date? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.count >= 19, s[s.index(s.startIndex, offsetBy: 10)] == " " {
            let idx = s.index(s.startIndex, offsetBy: 10)
            s.replaceSubrange(idx...idx, with: "T")
        }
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
