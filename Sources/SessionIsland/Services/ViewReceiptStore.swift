import Foundation

/// 负责记录点击卡片已处理时间、极短运行态防抖与新完成通知去重
/// 原则：100% 以各原客户端 App 内真实状态为准；进行中点击不消失；待处理/待看点击即消失（直到原 App 产生新更新）
/// C2：`lastSeenRunningAt` 只放内存；ack/baseline 变更后 2s 去抖合并写盘（不再每轮触发 cfprefsd IPC）
final class ViewReceiptStore {
    static let shared = ViewReceiptStore()

    private let defaults = UserDefaults.standard
    private let lock = NSLock()
    private let persistQueue = DispatchQueue(label: "com.sessionisland.receipts.persist", qos: .utility)
    private var persistScheduled = false
    private var dirty = false

    private let ackMapKey = "SessionIsland.ackTimestamps.v2"
    private let baselineMapKey = "SessionIsland.baselineTimestamps.v2"
    private let legacyLastSeenRunningKey = "SessionIsland.lastSeenRunningAt.v2"

    private var ackTimestamps: [String: TimeInterval]
    private var baselineTimestamps: [String: TimeInterval]
    /// 仅内存：运行态瞬时防抖
    private var lastSeenRunningAt: [String: TimeInterval] = [:]

    private var currentActiveKeys: Set<String> = []
    private var toastNotifiedForTimestamp: [String: TimeInterval] = [:]

    private init() {
        // 清理旧版残留的本地待看/手动未读死锁集合与持久化运行记录
        defaults.removeObject(forKey: "SessionIsland.pendingReview.v2")
        defaults.removeObject(forKey: "SessionIsland.manualUnread.v2")
        defaults.removeObject(forKey: legacyLastSeenRunningKey)

        ackTimestamps = (defaults.dictionary(forKey: ackMapKey) as? [String: TimeInterval]) ?? [:]
        baselineTimestamps = (defaults.dictionary(forKey: baselineMapKey) as? [String: TimeInterval]) ?? [:]
    }

    func localAckTime(for key: String) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return ackTimestamps[key] ?? 0
    }

    /// 记录当前帧观测到该会话正在运行（仅内存）
    func recordRunningNow(key: String) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        lastSeenRunningAt[key] = now
        currentActiveKeys.insert(key)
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
        lastSeenRunningAt.removeValue(forKey: key)
        lock.unlock()
    }

    /// 用户点击卡片时调用：
    /// - 原生自带已读/待处理状态的客户端 (.antigravity / .gpt / .grokBot) 绝不写入本地 ack，100% 以原 App 状态为准
    /// - .running / .waitingInput 绝不压制
    /// - 仅在无原生回执的客户端 (.claude 纯 CLI / .deepseek) 处于 .completedUnread 时记录点击时间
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
        markDirtyLocked()
        lock.unlock()
    }

    /// 显式标为已读（仅用于无原生已读端）
    func markAcknowledged(key: String, at timestamp: TimeInterval = Date().timeIntervalSince1970) {
        lock.lock()
        let prev = ackTimestamps[key] ?? 0
        let target = max(prev, timestamp)
        if target != prev {
            ackTimestamps[key] = target
            baselineTimestamps[key] = max(baselineTimestamps[key] ?? 0, target)
            markDirtyLocked()
        }
        lastSeenRunningAt.removeValue(forKey: key)
        currentActiveKeys.remove(key)
        pruneIfNeededLocked()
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
        markDirtyLocked()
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
        pruneIfNeededLocked()
        markDirtyLocked()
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

    /// 立即落盘（App 退出时调用）
    func flush() {
        lock.lock()
        let shouldWrite = dirty
        let ack = ackTimestamps
        let base = baselineTimestamps
        dirty = false
        lock.unlock()
        guard shouldWrite else { return }
        defaults.set(ack, forKey: ackMapKey)
        defaults.set(base, forKey: baselineMapKey)
    }

    private func markDirtyLocked() {
        dirty = true
        guard !persistScheduled else { return }
        persistScheduled = true
        persistQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.persistScheduled = false
            self.lock.unlock()
            self.flush()
        }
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
