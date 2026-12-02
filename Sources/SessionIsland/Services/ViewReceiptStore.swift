import Foundation

/// 负责记录点击卡片已处理时间、极短运行态防抖与新完成通知去重
/// 原则：100% 以各原客户端 App 内真实状态为准；进行中点击不消失；待处理/待看点击即消失（直到原 App 产生新更新）
final class ViewReceiptStore {
    static let shared = ViewReceiptStore()

    private let defaults = UserDefaults.standard
    private let lock = NSLock()

    private let ackMapKey = "SessionIsland.ackTimestamps.v2"
    private let baselineMapKey = "SessionIsland.baselineTimestamps.v2"
    private let lastSeenRunningKey = "SessionIsland.lastSeenRunningAt.v2"

    private var ackTimestamps: [String: TimeInterval]
    private var baselineTimestamps: [String: TimeInterval]
    private var lastSeenRunningAt: [String: TimeInterval]

    private var currentActiveKeys: Set<String> = []
    private var toastNotifiedForTimestamp: [String: TimeInterval] = [:]

    private init() {
        // 清理旧版残留的本地待看/手动未读死锁集合
        defaults.removeObject(forKey: "SessionIsland.pendingReview.v2")
        defaults.removeObject(forKey: "SessionIsland.manualUnread.v2")

        ackTimestamps = (defaults.dictionary(forKey: ackMapKey) as? [String: TimeInterval]) ?? [:]
        baselineTimestamps = (defaults.dictionary(forKey: baselineMapKey) as? [String: TimeInterval]) ?? [:]
        lastSeenRunningAt = (defaults.dictionary(forKey: lastSeenRunningKey) as? [String: TimeInterval]) ?? [:]
    }

    func localAckTime(for key: String) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return ackTimestamps[key] ?? 0
    }

    /// 记录当前帧观测到该会话正在运行
    func recordRunningNow(key: String) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        lastSeenRunningAt[key] = now
        currentActiveKeys.insert(key)
        defaults.set(lastSeenRunningAt, forKey: lastSeenRunningKey)
        lock.unlock()
    }

    /// 3.5 秒瞬时防抖：避免模型或工具切换的 1~3 秒瞬间闪掉
    func isWithinRunningGracePeriod(key: String, graceSeconds: TimeInterval = 3.5) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let ts = lastSeenRunningAt[key] else { return false }
        return Date().timeIntervalSince1970 - ts <= graceSeconds
    }

    /// 运行已结束超出防抖窗口后立即清理，不强加本地待看锁
    func clearRunning(key: String) {
        lock.lock()
        defer { lock.unlock() }
        if lastSeenRunningAt.removeValue(forKey: key) != nil {
            defaults.set(lastSeenRunningAt, forKey: lastSeenRunningKey)
        }
    }

    /// 用户点击卡片时调用：
    /// - 原生自带已读/待处理状态的客户端 (.antigravity / .gpt / .grokBot) 绝不写入本地 ack，100% 以原 App 状态为准
    /// - .running / .waitingInput 绝不压制
    /// - 仅在无原生回执的客户端 (.claude / .deepseek) 处于 .completedUnread 时记录点击时间
    func markCardClicked(for item: SessionItem) {
        guard item.phase == .completedUnread else { return }
        guard item.provider == .claude || item.provider == .deepseek else { return }
        let now = Date().timeIntervalSince1970
        let ts = max(now, item.updatedAt.timeIntervalSince1970)

        lock.lock()
        ackTimestamps[item.key] = max(ackTimestamps[item.key] ?? 0, ts)
        baselineTimestamps[item.key] = max(baselineTimestamps[item.key] ?? 0, ts)
        lastSeenRunningAt.removeValue(forKey: item.key)
        currentActiveKeys.remove(item.key)
        pruneIfNeededLocked()
        persistLocked()
        lock.unlock()
    }

    /// 显式标为已读（例如“全部标为已看”、或检测到原 App 正在聚焦打开）
    func markAcknowledged(key: String, at timestamp: TimeInterval = Date().timeIntervalSince1970) {
        lock.lock()
        let prev = ackTimestamps[key] ?? 0
        let target = max(prev, timestamp)
        ackTimestamps[key] = target
        baselineTimestamps[key] = max(baselineTimestamps[key] ?? 0, target)
        lastSeenRunningAt.removeValue(forKey: key)
        currentActiveKeys.remove(key)
        pruneIfNeededLocked()
        persistLocked()
        lock.unlock()
    }

    func markAllAcknowledged(items: [SessionItem]) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        for item in items {
            let ts = max(now, item.updatedAt.timeIntervalSince1970)
            ackTimestamps[item.key] = max(ackTimestamps[item.key] ?? 0, ts)
            baselineTimestamps[item.key] = max(baselineTimestamps[item.key] ?? 0, ts)
            lastSeenRunningAt.removeValue(forKey: item.key)
            currentActiveKeys.remove(item.key)
        }
        pruneIfNeededLocked()
        persistLocked()
        lock.unlock()
    }

    func registerBaselineIfNeeded(key: String, updatedAt: TimeInterval, autoAckIfOlderThan ageThreshold: TimeInterval) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        if let existing = baselineTimestamps[key] {
            return existing
        }
        let age = Date().timeIntervalSince1970 - updatedAt
        let initialBaseline = age > ageThreshold ? updatedAt : 0
        baselineTimestamps[key] = initialBaseline
        defaults.set(baselineTimestamps, forKey: baselineMapKey)
        return initialBaseline
    }

    func consumeNewlyCompletedItems(from items: [SessionItem]) -> [SessionItem] {
        lock.lock()
        defer { lock.unlock() }

        var newlyCompleted: [SessionItem] = []
        var nextActive = Set<String>()

        for item in items {
            if item.phase == .running || item.phase == .waitingInput {
                nextActive.insert(item.key)
            } else if item.phase == .completedUnread {
                let ts = item.updatedAt.timeIntervalSince1970
                let alreadyNotified = (toastNotifiedForTimestamp[item.key] ?? 0) >= ts
                if currentActiveKeys.contains(item.key) && !alreadyNotified {
                    toastNotifiedForTimestamp[item.key] = ts
                    newlyCompleted.append(item)
                }
            }
        }

        currentActiveKeys = nextActive
        return newlyCompleted
    }

    private func persistLocked() {
        defaults.set(ackTimestamps, forKey: ackMapKey)
        defaults.set(baselineTimestamps, forKey: baselineMapKey)
        defaults.set(lastSeenRunningAt, forKey: lastSeenRunningKey)
    }

    private func pruneIfNeededLocked() {
        if ackTimestamps.count > 600 {
            let sorted = ackTimestamps.sorted { $0.value > $1.value }.prefix(400)
            ackTimestamps = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
        }
        if baselineTimestamps.count > 600 {
            let sorted = baselineTimestamps.sorted { $0.value > $1.value }.prefix(400)
            baselineTimestamps = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
        }
    }
}
