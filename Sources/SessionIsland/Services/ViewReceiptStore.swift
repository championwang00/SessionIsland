import Foundation

struct DismissedUnreadWatermark: Codable, Equatable {
    let provider: String
    let updatedAtSec: TimeInterval
    let stepCount: Int
    let subtitle: String
    let hasSyntheticTimestamp: Bool
    let dismissedAtSec: TimeInterval
}

/// 负责记录点击卡片已处理时间、极短运行态防抖、一键已读水位线与新完成通知去重
/// 原则：进行中/待处理绝不压制；一键已读仅压制当前未读快照，一旦出现任何新进度变化自动恢复显示
/// C2：`lastSeenRunningAt` 只放内存；ack/baseline/dismissedUnread 变更后 2s 去抖合并写盘（不再每轮触发 cfprefsd IPC）
final class ViewReceiptStore {
    static let shared = ViewReceiptStore()

    private let defaults: UserDefaults
    private let lock = NSLock()
    private let persistQueue = DispatchQueue(label: "com.sessionisland.receipts.persist", qos: .utility)
    private var persistScheduled = false
    private var dirty = false

    private let ackMapKey = "SessionIsland.ackTimestamps.v2"
    private let baselineMapKey = "SessionIsland.baselineTimestamps.v2"
    private let dismissedUnreadKey = "SessionIsland.dismissedUnread.v1"
    private let legacyLastSeenRunningKey = "SessionIsland.lastSeenRunningAt.v2"

    private var ackTimestamps: [String: TimeInterval]
    private var baselineTimestamps: [String: TimeInterval]
    private var dismissedUnreadWatermarks: [String: DismissedUnreadWatermark]
    /// 仅内存：运行态瞬时防抖
    private var lastSeenRunningAt: [String: TimeInterval] = [:]

    private var currentActiveKeys: Set<String> = []
    private var toastNotifiedForTimestamp: [String: TimeInterval] = [:]

    init(userDefaults: UserDefaults = .standard) {
        self.defaults = userDefaults
        // 清理旧版残留的本地待看/手动未读死锁集合与持久化运行记录
        defaults.removeObject(forKey: "SessionIsland.pendingReview.v2")
        defaults.removeObject(forKey: "SessionIsland.manualUnread.v2")
        defaults.removeObject(forKey: legacyLastSeenRunningKey)

        ackTimestamps = (defaults.dictionary(forKey: ackMapKey) as? [String: TimeInterval]) ?? [:]
        baselineTimestamps = (defaults.dictionary(forKey: baselineMapKey) as? [String: TimeInterval]) ?? [:]
        if let rawData = defaults.data(forKey: dismissedUnreadKey),
           let decoded = try? JSONDecoder().decode([String: DismissedUnreadWatermark].self, from: rawData) {
            dismissedUnreadWatermarks = decoded
        } else {
            dismissedUnreadWatermarks = [:]
        }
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
        return isWithinRunningGracePeriodLocked(key: key, now: Date().timeIntervalSince1970, graceSeconds: graceSeconds)
    }

    private func isWithinRunningGracePeriodLocked(key: String, now: TimeInterval, graceSeconds: TimeInterval = 3.5) -> Bool {
        guard let ts = lastSeenRunningAt[key] else { return false }
        return now - ts <= graceSeconds
    }

    /// 运行已结束超出防抖窗口后立即清理，不强加本地待看锁
    func clearRunning(key: String) {
        lock.lock()
        lastSeenRunningAt.removeValue(forKey: key)
        lock.unlock()
    }

    /// 用户点击卡片并跳转成功时调用：
    /// - 原生自带已读/待处理状态的客户端 (.gpt / .grokBot) 绝不写入本地 ack，100% 以原 App 状态为准
    /// - .running / .waitingInput 绝不压制
    /// - .claude / .antigravity 处于 .completedUnread 时记录未读水位线（解决目标会话已在当前窗口打开时 lastFocusedAt / last_user_view_time 不刷新导致未读消不掉的问题；后续有新步数/时间/摘要推进自动恢复未读）
    /// - .deepseek 处于 .completedUnread 时记录点击时间
    func markCardClicked(for item: SessionItem) {
        guard item.phase == .completedUnread else { return }
        if item.provider == .claude || item.provider == .antigravity {
            markUnreadItemsDismissed([item])
            return
        }
        guard item.provider == .deepseek else { return }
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

    private static func usesSyntheticTimestamp(for key: String) -> Bool {
        key.hasPrefix("grokBot:live-") || key.hasPrefix("claude:sidebar:")
    }

    /// 一键已读：记录当前筛选出的未读会话水位线；绝不压制进行中/待处理或仍在运行防抖窗口内的会话；若后续出现新的进度变化则自动恢复显示
    func markUnreadItemsDismissed(_ items: [SessionItem]) {
        let unreadItems = items.filter { $0.phase == .completedUnread }
        guard !unreadItems.isEmpty else { return }
        let now = Date().timeIntervalSince1970

        lock.lock()
        var didMutate = false
        for item in unreadItems {
            // 铁律：刚处于运行态（仍在 3.5s 瞬时切换防抖窗口内）的会话绝不允许被一键已读隐藏
            if isWithinRunningGracePeriodLocked(key: item.key, now: now) {
                continue
            }
            dismissedUnreadWatermarks[item.key] = DismissedUnreadWatermark(
                provider: item.provider.rawValue,
                updatedAtSec: item.updatedAt.timeIntervalSince1970,
                stepCount: item.stepCount ?? 0,
                subtitle: item.subtitle,
                hasSyntheticTimestamp: Self.usesSyntheticTimestamp(for: item.key),
                dismissedAtSec: now
            )
            if item.provider == .deepseek {
                let ts = max(now, item.updatedAt.timeIntervalSince1970)
                ackTimestamps[item.key] = max(ackTimestamps[item.key] ?? 0, ts)
                baselineTimestamps[item.key] = max(baselineTimestamps[item.key] ?? 0, ts)
            }
            lastSeenRunningAt.removeValue(forKey: item.key)
            currentActiveKeys.remove(item.key)
            didMutate = true
        }
        if didMutate {
            pruneIfNeededLocked()
            markDirtyLocked()
        }
        lock.unlock()
    }

    /// 对采集结果应用一键已读水位线；一旦某条会话进入进行中/待处理、时间推进、步数推进、摘要变化或原生已读后再次未读，自动清除水位线并恢复显示
    func reconcileAndFilterDismissedUnread(
        items: [SessionItem],
        refreshedProviders: Set<SessionProviderKind>
    ) -> [SessionItem] {
        lock.lock()
        defer { lock.unlock() }
        guard !dismissedUnreadWatermarks.isEmpty else { return items }

        var mutated = false
        var activeUnreadKeysByProvider: [String: Set<String>] = [:]
        var output: [SessionItem] = []
        output.reserveCapacity(items.count)

        for item in items {
            switch item.phase {
            case .running, .waitingInput, .idleRead:
                if dismissedUnreadWatermarks.removeValue(forKey: item.key) != nil {
                    mutated = true
                }
                output.append(item)

            case .completedUnread:
                activeUnreadKeysByProvider[item.provider.rawValue, default: []].insert(item.key)
                guard let watermark = dismissedUnreadWatermarks[item.key] else {
                    output.append(item)
                    continue
                }
                let stepAdvanced = (item.stepCount ?? 0) > watermark.stepCount
                let timeAdvanced = !watermark.hasSyntheticTimestamp
                    && (item.updatedAt.timeIntervalSince1970 > watermark.updatedAtSec + 1.0)
                let subtitleChanged = !item.subtitle.isEmpty && item.subtitle != watermark.subtitle

                if stepAdvanced || timeAdvanced || subtitleChanged {
                    dismissedUnreadWatermarks.removeValue(forKey: item.key)
                    mutated = true
                    output.append(item)
                } else {
                    output.append(item.markedLocallyRead())
                }
            }
        }

        let refreshedRaw = Set(refreshedProviders.map(\.rawValue))
        let staleKeys = dismissedUnreadWatermarks.compactMap { (key, wm) -> String? in
            guard refreshedRaw.contains(wm.provider) else { return nil }
            let stillUnread = activeUnreadKeysByProvider[wm.provider]?.contains(key) ?? false
            return stillUnread ? nil : key
        }
        if !staleKeys.isEmpty {
            for key in staleKeys {
                dismissedUnreadWatermarks.removeValue(forKey: key)
            }
            mutated = true
        }

        if mutated {
            markDirtyLocked()
        }
        return output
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
        let dismissed = dismissedUnreadWatermarks
        dirty = false
        lock.unlock()
        guard shouldWrite else { return }
        defaults.set(ack, forKey: ackMapKey)
        defaults.set(base, forKey: baselineMapKey)
        if let encoded = try? JSONEncoder().encode(dismissed) {
            defaults.set(encoded, forKey: dismissedUnreadKey)
        }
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
        if dismissedUnreadWatermarks.count > 600 {
            let sorted = dismissedUnreadWatermarks.sorted { $0.value.dismissedAtSec > $1.value.dismissedAtSec }.prefix(400)
            dismissedUnreadWatermarks = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
        }
    }
}
