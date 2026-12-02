import Foundation

/// C4：通用 `(path, inode, size, mtime_ns)` 文件解析结果缓存。
/// 文件元数据未变时零读盘、零 JSON/正则解析，直接复用上一帧结果。
final class StatFileCache<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let maxEntries: Int
    private var entries: [String: (stat: FileLockProbe.StatInfo, value: Value)] = [:]

    init(maxEntries: Int = 512) {
        self.maxEntries = maxEntries
    }

    func getOrParse(path: String, parse: () -> Value?) -> Value? {
        guard let st = FileLockProbe.statInfo(path) else {
            lock.lock()
            entries.removeValue(forKey: path)
            lock.unlock()
            return nil
        }
        lock.lock()
        if let hit = entries[path], hit.stat == st {
            lock.unlock()
            return hit.value
        }
        lock.unlock()

        guard let parsed = parse() else { return nil }
        lock.lock()
        if entries.count >= maxEntries {
            entries.removeAll(keepingCapacity: true)
        }
        entries[path] = (st, parsed)
        lock.unlock()
        return parsed
    }

    /// 供需要同时拿到 StatInfo 的场景使用（如以文件 mtime 作回退时间）
    func getOrParseWithStat(path: String, parse: () -> Value?) -> (stat: FileLockProbe.StatInfo, value: Value)? {
        guard let st = FileLockProbe.statInfo(path) else {
            lock.lock()
            entries.removeValue(forKey: path)
            lock.unlock()
            return nil
        }
        lock.lock()
        if let hit = entries[path], hit.stat == st {
            lock.unlock()
            return (st, hit.value)
        }
        lock.unlock()

        guard let parsed = parse() else { return nil }
        lock.lock()
        if entries.count >= maxEntries {
            entries.removeAll(keepingCapacity: true)
        }
        entries[path] = (st, parsed)
        lock.unlock()
        return (st, parsed)
    }
}
