import AppKit
import ApplicationServices
import Foundation

struct LiveSidebarStatus: Sendable, Equatable {
    let rawTitle: String
    var isWorking: Bool
    var isWaitingInput: Bool
}

struct LiveExecProcessSnapshot: Sendable, Equatable {
    let pid: pid_t
    let args: [String]
    let startSeconds: TimeInterval
    let cpuSeconds: Double
    let hasChildren: Bool
    let openRolloutPath: String?
    let ancestorPids: [pid_t]
    let processCwd: String?

    init(
        pid: pid_t,
        args: [String],
        startSeconds: TimeInterval,
        cpuSeconds: Double,
        hasChildren: Bool,
        openRolloutPath: String?,
        ancestorPids: [pid_t],
        processCwd: String? = nil
    ) {
        self.pid = pid
        self.args = args
        self.startSeconds = startSeconds
        self.cpuSeconds = cpuSeconds
        self.hasChildren = hasChildren
        self.openRolloutPath = openRolloutPath
        self.ancestorPids = ancestorPids
        self.processCwd = processCwd
    }
}

struct CodexGPTProvider: Sendable {
    private let homeDirectory: String
    private let codexDir: String
    private let claudeRegistryDir: String
    private let stateDBPath: String
    private let codexDBPath: String
    private let globalStateDBPath: String
    private let assumeHostAliveForTesting: Bool?
    private let enableLiveAX: Bool
    private let liveSidebarOverride: [String: LiveSidebarStatus]?
    private let allSidebarTitlesOverride: Set<String>?
    private let activeWindowTitleOverride: String?
    private let liveExecProcessesOverride: [LiveExecProcessSnapshot]?

    private struct LiveSidebarScanResult {
        var states: [String: LiveSidebarStatus] = [:]
        var allSidebarNormTitles: Set<String>? = nil
        var activeWindowNormTitle: String? = nil
    }

    private static let liveCacheLock = NSLock()
    private static var cachedLiveSidebarResult = LiveSidebarScanResult()
    private static var cachedLiveSidebarAt: TimeInterval = 0
    private static var axObserverActive: Bool = false
    private static let fallbackSidebarCacheTTL: TimeInterval = 2.0
    private static let observerSidebarCacheTTL: TimeInterval = 8.0
    private static var activeRunningByNormTitle: [String: String] = [:]
    private static var unseenCompletedByNormTitle: [String: (rawTitle: String, completedAt: Date)] = [:]
    private static var execActivityByPid: [pid_t: (cpuSec: Double, rolloutSize: Int64, lastActiveAt: TimeInterval)] = [:]

    static func setAXObserverActive(_ active: Bool) {
        liveCacheLock.lock()
        axObserverActive = active
        liveCacheLock.unlock()
    }

    static func invalidateLiveSidebarCache() {
        liveCacheLock.lock()
        cachedLiveSidebarAt = 0
        liveCacheLock.unlock()
    }

    static func markSessionViewed(title: String, rawId: String? = nil) {
        liveCacheLock.lock()
        if let rawId, rawId.hasPrefix("live:") {
            let exactNorm = String(rawId.dropFirst("live:".count))
            if !exactNorm.isEmpty {
                unseenCompletedByNormTitle.removeValue(forKey: exactNorm)
            }
        }
        let norm = normalizeSidebarTitle(title)
        if !norm.isEmpty {
            unseenCompletedByNormTitle.removeValue(forKey: norm)
            // 兼容 displayTitle 被 cleanPreview(..., maxLength: 60) 截断的场景
            if norm.count >= 20 {
                let matchingKeys = unseenCompletedByNormTitle.keys.filter { $0.hasPrefix(norm) }
                for k in matchingKeys {
                    unseenCompletedByNormTitle.removeValue(forKey: k)
                }
            }
        }
        liveCacheLock.unlock()
    }

    static func resetTransientStateForTesting() {
        liveCacheLock.lock()
        cachedLiveSidebarResult = LiveSidebarScanResult()
        cachedLiveSidebarAt = 0
        activeRunningByNormTitle.removeAll()
        unseenCompletedByNormTitle.removeAll()
        execActivityByPid.removeAll()
        liveCacheLock.unlock()
    }

    init(
        homeDirectory: String = NSHomeDirectory(),
        assumeHostAliveForTesting: Bool? = nil,
        enableLiveAX: Bool = true,
        liveSidebarOverride: [String: LiveSidebarStatus]? = nil,
        allSidebarTitlesOverride: Set<String>? = nil,
        activeWindowTitleOverride: String? = nil,
        liveExecProcessesOverride: [LiveExecProcessSnapshot]? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.codexDir = (homeDirectory as NSString).appendingPathComponent(".codex")
        self.claudeRegistryDir = (homeDirectory as NSString).appendingPathComponent(".claude/sessions")
        self.stateDBPath = (codexDir as NSString).appendingPathComponent("state_5.sqlite")
        self.codexDBPath = (codexDir as NSString).appendingPathComponent("sqlite/codex.db")
        self.globalStateDBPath = (codexDir as NSString).appendingPathComponent(".codex-global-state.sqlite")
        self.assumeHostAliveForTesting = assumeHostAliveForTesting
        self.enableLiveAX = enableLiveAX
        self.liveSidebarOverride = liveSidebarOverride
        self.allSidebarTitlesOverride = allSidebarTitlesOverride
        self.activeWindowTitleOverride = activeWindowTitleOverride
        self.liveExecProcessesOverride = liveExecProcessesOverride
    }

    var watchPaths: [String] {
        [
            stateDBPath,
            stateDBPath + "-wal",
            codexDBPath,
            codexDBPath + "-wal",
            globalStateDBPath,
            globalStateDBPath + "-wal"
        ]
    }

    /// 返回 nil 表示数据库瞬时锁忙，外层沿用上一帧避免列表闪烁
    func collect(frontmostBundleId: String?, preferences: AppPreferences, includeIdleHistory: Bool) -> [SessionItem]? {
        let now = Date().timeIntervalSince1970
        let receiptStore = ViewReceiptStore.shared
        let isClientFrontmost = (frontmostBundleId == SessionProviderKind.gpt.bundleIdentifier)

        guard let localThreads = fetchLocalThreads() else {
            return nil
        }

        // 运行态真相源查询失败（锁忙等）→ 返回 nil，由 CollectorCache 复用上一帧，绝不误判为「已停止」
        guard let rawActiveTurnIds = fetchActiveChatTurns(now: now) else {
            return nil
        }
        // A3：不用时间窗；客户端崩溃残留的 active_chat_turns / rollout open turn 由「宿主进程存活」兜底
        let hostAlive = isCodexHostAlive()
        let activeTurnIds = hostAlive ? rawActiveTurnIds : []
        let pendingSuggestionIds = fetchPendingSuggestionThreadIds()
        let unreadInboxByThread = fetchUnreadInboxItems()
        let automationByThread = fetchAutomationRuns()
        let catalogEntries = fetchCatalogEntries()
        let userActivityTimes = fetchUserActivityTimes()
        let electronUnreadResult = fetchElectronUnreadThreadIds()
        let hasElectronReadState = (electronUnreadResult != nil)
        let electronUnreadIds = electronUnreadResult ?? []
        let hiddenOrArchivedIds = fetchArchivedOrSubagentThreadIds()

        let liveSidebarStates: [String: LiveSidebarStatus]
        let allSidebarNormTitles: Set<String>?
        let activeWindowNormTitle: String?
        if hostAlive {
            let needsLiveScan = enableLiveAX && (liveSidebarOverride == nil || activeWindowTitleOverride == nil || allSidebarTitlesOverride == nil)
            let scanResult: LiveSidebarScanResult = needsLiveScan
                ? scanLiveSidebarStates()
                : LiveSidebarScanResult()

            if let overrideTitle = activeWindowTitleOverride {
                let norm = Self.normalizeSidebarTitle(overrideTitle)
                activeWindowNormTitle = norm.isEmpty ? nil : norm
            } else {
                activeWindowNormTitle = scanResult.activeWindowNormTitle
            }

            if let override = liveSidebarOverride {
                var normalized: [String: LiveSidebarStatus] = [:]
                for (k, v) in override {
                    let nk = Self.normalizeSidebarTitle(k.isEmpty ? v.rawTitle : k)
                    guard !nk.isEmpty else { continue }
                    if var existing = normalized[nk] {
                        existing.isWorking = existing.isWorking || v.isWorking
                        existing.isWaitingInput = existing.isWaitingInput || v.isWaitingInput
                        normalized[nk] = existing
                    } else {
                        normalized[nk] = v
                    }
                }
                liveSidebarStates = normalized
            } else {
                liveSidebarStates = scanResult.states
            }

            if let overrideAll = allSidebarTitlesOverride {
                allSidebarNormTitles = Set(overrideAll.map { Self.normalizeSidebarTitle($0) }.filter { !$0.isEmpty })
            } else {
                allSidebarNormTitles = scanResult.allSidebarNormTitles
            }
        } else {
            liveSidebarStates = [:]
            allSidebarNormTitles = nil
            activeWindowNormTitle = nil
        }

        let prevRunning: [String: String]
        let unseenMap: [String: (rawTitle: String, completedAt: Date)]
        Self.liveCacheLock.lock()
        if !hostAlive {
            Self.activeRunningByNormTitle.removeAll()
            Self.unseenCompletedByNormTitle.removeAll()
            prevRunning = [:]
            unseenMap = [:]
        } else {
            if isClientFrontmost, let winNorm = activeWindowNormTitle, !winNorm.isEmpty {
                Self.unseenCompletedByNormTitle.removeValue(forKey: winNorm)
            }
            prevRunning = Self.activeRunningByNormTitle
            unseenMap = Self.unseenCompletedByNormTitle
        }
        Self.liveCacheLock.unlock()

        // 同名历史会话只将侧栏实时状态绑定到 updatedAt 最新的一条
        var newestThreadIdByNormTitle: [String: (id: String, updatedAt: Date)] = [:]
        var localIdSet = Set<String>()
        for t in localThreads {
            let hostInfo = catalogEntries[t.id]
            let isTitleEmpty = t.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let isPreviewEmpty = t.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let isCatalogTitleEmpty = (hostInfo?.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
            if isTitleEmpty && isPreviewEmpty && isCatalogTitleEmpty {
                continue
            }
            localIdSet.insert(t.id)
            let catalogTitle = hostInfo?.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawTitle = !catalogTitle.isEmpty ? catalogTitle : t.title
            let cleanTitle = TextSanitizer.cleanPreview(rawTitle, maxLength: 60)
            let normTitle = Self.normalizeSidebarTitle(cleanTitle)
            guard !normTitle.isEmpty else { continue }
            if let cur = newestThreadIdByNormTitle[normTitle] {
                if t.updatedAt > cur.updatedAt {
                    newestThreadIdByNormTitle[normTitle] = (t.id, t.updatedAt)
                }
            } else {
                newestThreadIdByNormTitle[normTitle] = (t.id, t.updatedAt)
            }
        }
        for (threadId, entry) in catalogEntries where !localIdSet.contains(threadId) && !hiddenOrArchivedIds.contains(threadId) {
            let cleanTitle = TextSanitizer.cleanPreview(entry.displayTitle, maxLength: 60)
            let normTitle = Self.normalizeSidebarTitle(cleanTitle)
            guard !normTitle.isEmpty else { continue }
            if let cur = newestThreadIdByNormTitle[normTitle] {
                if entry.updatedAt > cur.updatedAt {
                    newestThreadIdByNormTitle[normTitle] = (threadId, entry.updatedAt)
                }
            } else {
                newestThreadIdByNormTitle[normTitle] = (threadId, entry.updatedAt)
            }
        }

        var mergedByKey: [String: SessionItem] = [:]
        var seenThreadIds = Set<String>()
        var matchedLiveNormTitles = Set<String>()
        var nextRunningByNormTitle: [String: String] = [:]
        var newlyUnseenByNormTitle: [String: (rawTitle: String, completedAt: Date)] = [:]
        var clearedUnseenNormTitles = Set<String>()
        var seenDBNormTitles = Set<String>()
        var emittedNormTitles = Set<String>()

        for t in localThreads {
            seenThreadIds.insert(t.id)
            let hostInfo = catalogEntries[t.id]
            let isTitleEmpty = t.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let isPreviewEmpty = t.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let isCatalogTitleEmpty = (hostInfo?.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
            if isTitleEmpty && isPreviewEmpty && isCatalogTitleEmpty {
                continue
            }

            let isCloud = isCloudHost(hostInfo)
            let isChatGPTCloud = isChatGPTCloudHost(hostInfo)
            let provider: SessionProviderKind = .gpt
            let hostId = hostInfo?.hostId ?? "local"
            let key = "gpt:\(t.id)"

            let catalogTitle = hostInfo?.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawTitle = !catalogTitle.isEmpty ? catalogTitle : t.title
            let cleanTitle = TextSanitizer.cleanPreview(rawTitle, maxLength: 60)
            let title = cleanTitle.isEmpty ? "ChatGPT 会话 \(t.id.prefix(8))" : cleanTitle
            let normTitle = Self.normalizeSidebarTitle(cleanTitle)

            var liveWorking = false
            var liveWaiting = false
            let isNewestForTitle = !normTitle.isEmpty && (newestThreadIdByNormTitle[normTitle]?.id == t.id)
            if isNewestForTitle, let live = liveSidebarStates[normTitle] {
                matchedLiveNormTitles.insert(normTitle)
                liveWorking = live.isWorking
                liveWaiting = live.isWaitingInput
            }

            let rolloutStatus = inspectRolloutTail(path: t.rolloutPath, now: now, hostAlive: hostAlive)
            let activeTurn = activeTurnIds.contains(t.id)
            let autoInfo = automationByThread[t.id]
            let inboxInfo = unreadInboxByThread[t.id]
            let cloudRunning = (hostInfo?.chatgptAsyncStatus ?? 0) != 0
            let autoRunning = autoInfo?.isRunning ?? false

            let rawRunning = activeTurn || cloudRunning || autoRunning || rolloutStatus.isRunning || liveWorking

            var updatedAt = max(t.updatedAt, rolloutStatus.mtime ?? t.updatedAt)
            let updatedSec = updatedAt.timeIntervalSince1970
            let activitySec = userActivityTimes[t.id] ?? 0

            let isElectronUnread = (hostInfo != nil) && electronUnreadIds.contains(t.id)
            let legacyUnread = hasElectronReadState ? false : t.hasUnreadReceipt
            let hasNativeUnread = legacyUnread
                || (inboxInfo != nil)
                || (autoInfo?.isUnread == true)
                || isElectronUnread
            let isWaitingInApp = rolloutStatus.isWaitingUserInput || pendingSuggestionIds.contains(t.id) || liveWaiting

            let effectiveRunning: Bool
            if rawRunning {
                receiptStore.recordRunningNow(key: key)
                effectiveRunning = true
            } else if receiptStore.isWithinRunningGracePeriod(key: key, graceSeconds: 3.5) {
                effectiveRunning = true
            } else {
                receiptStore.clearRunning(key: key)
                effectiveRunning = false
            }

            var hasUnseenCompletion = false
            if hostAlive && !normTitle.isEmpty {
                if effectiveRunning || isWaitingInApp {
                    nextRunningByNormTitle[normTitle] = title
                    clearedUnseenNormTitles.insert(normTitle)
                } else if isNewestForTitle {
                    seenDBNormTitles.insert(normTitle)
                    let justFinishedUnseen = (prevRunning[normTitle] != nil)
                        && !hasNativeUnread
                        && !(isClientFrontmost && activeWindowNormTitle == normTitle)
                    if justFinishedUnseen {
                        newlyUnseenByNormTitle[normTitle] = (title, Date())
                    }
                    let unseenEntry = (!clearedUnseenNormTitles.contains(normTitle))
                        ? (newlyUnseenByNormTitle[normTitle] ?? unseenMap[normTitle])
                        : nil
                    if let unseenEntry {
                        hasUnseenCompletion = true
                        updatedAt = max(updatedAt, unseenEntry.completedAt)
                    }
                }
            }

            let phase: SessionPhase
            if isWaitingInApp {
                phase = .waitingInput
            } else if effectiveRunning {
                phase = .running
            } else if hasNativeUnread || hasUnseenCompletion {
                phase = .completedUnread
            } else if includeIdleHistory {
                phase = .idleRead
            } else {
                continue
            }

            let snippet = rolloutStatus.lastAgentMessage
                ?? inboxInfo?.description
                ?? autoInfo?.summary
                ?? t.preview
            var metaParts: [String] = []
            if let ws = t.cwd, !ws.isEmpty {
                metaParts.append(URL(fileURLWithPath: ws).lastPathComponent)
            }
            if autoInfo != nil {
                metaParts.append("自动化")
            } else if isCloud {
                metaParts.append("云端")
            }
            let cleanSnippet = TextSanitizer.cleanPreview(snippet, maxLength: 85)
            if !cleanSnippet.isEmpty && cleanSnippet != cleanTitle {
                metaParts.append(cleanSnippet)
            }

            let deepLink = makeCodexDeepLink(threadId: t.id, hostId: hostId, isChatGPTCloud: isChatGPTCloud)
            let filterLink = (autoInfo != nil) ? "codex://automations" : (isCloud ? "https://chatgpt.com/codex" : "codex://launch")
            let lastUsedSec = max(updatedAt.timeIntervalSince1970, activitySec)

            var codexReasons: [String] = []
            if rolloutStatus.isWaitingUserInput { codexReasons.append("rollout waiting") }
            if pendingSuggestionIds.contains(t.id) { codexReasons.append("pending suggestion") }
            if liveWaiting { codexReasons.append("AX sidebar live waiting") }
            if activeTurn { codexReasons.append("active_chat_turns") }
            if cloudRunning { codexReasons.append("chatgpt_async_status!=0") }
            if autoRunning { codexReasons.append("automation running") }
            if rolloutStatus.isRunning { codexReasons.append("rollout open turn") }
            if liveWorking { codexReasons.append("AX sidebar live working") }
            if isElectronUnread { codexReasons.append("electron-thread-read-state-v1") }
            if legacyUnread { codexReasons.append("thread_read_receipts") }
            if inboxInfo != nil { codexReasons.append("unread inbox") }
            if autoInfo?.isUnread == true { codexReasons.append("automation unread") }
            if hasUnseenCompletion { codexReasons.append("unseen completion (ChatGPT unfocused)") }

            if !normTitle.isEmpty {
                emittedNormTitles.insert(normTitle)
            }
            mergedByKey[key] = SessionItem(
                key: key,
                rawId: t.id,
                provider: provider,
                title: title,
                subtitle: metaParts.isEmpty ? provider.displayName : metaParts.joined(separator: " · "),
                phase: phase,
                updatedAt: updatedAt,
                lastUsedAt: Date(timeIntervalSince1970: lastUsedSec),
                lastUserInputAt: nil,
                workspacePath: t.cwd,
                projectId: nil,
                hostId: hostId,
                stepCount: nil,
                subagentCount: 0,
                isCurrentlyFocusedInClient: isClientFrontmost && activitySec >= updatedSec - 3.0,
                isAutomation: autoInfo != nil,
                isMarkedUnread: isElectronUnread,
                deepLinkURL: deepLink,
                filterPageURL: filterLink,
                fallbackWebURL: isChatGPTCloud ? "https://chatgpt.com/c/\(t.id)" : nil,
                explain: codexReasons.isEmpty ? "idle" : codexReasons.joined(separator: "; ")
            )
        }

        for (threadId, entry) in catalogEntries where !seenThreadIds.contains(threadId) {
            if hiddenOrArchivedIds.contains(threadId) { continue }
            let isCloud = isCloudHost(entry)
            let isChatGPTCloud = isChatGPTCloudHost(entry)
            let provider: SessionProviderKind = .gpt
            let key = "gpt:\(threadId)"

            let title = TextSanitizer.cleanPreview(entry.displayTitle, maxLength: 60)
            let normTitle = Self.normalizeSidebarTitle(title)
            var liveWorking = false
            var liveWaiting = false
            let isNewestForTitle = !normTitle.isEmpty && (newestThreadIdByNormTitle[normTitle]?.id == threadId)
            if isNewestForTitle, let live = liveSidebarStates[normTitle] {
                matchedLiveNormTitles.insert(normTitle)
                liveWorking = live.isWorking
                liveWaiting = live.isWaitingInput
            }

            let activeTurn = activeTurnIds.contains(threadId)
            let autoInfo = automationByThread[threadId]
            let inboxInfo = unreadInboxByThread[threadId]
            let cloudRunning = (entry.chatgptAsyncStatus ?? 0) != 0
            let autoRunning = autoInfo?.isRunning ?? false
            let rawRunning = activeTurn || cloudRunning || autoRunning || liveWorking

            let activitySec = userActivityTimes[threadId] ?? 0
            let isElectronUnread = electronUnreadIds.contains(threadId)
            let hasNativeUnread = (inboxInfo != nil) || (autoInfo?.isUnread == true) || isElectronUnread
            let isWaitingInApp = pendingSuggestionIds.contains(threadId) || liveWaiting

            let effectiveRunning: Bool
            if rawRunning {
                receiptStore.recordRunningNow(key: key)
                effectiveRunning = true
            } else if receiptStore.isWithinRunningGracePeriod(key: key, graceSeconds: 3.5) {
                effectiveRunning = true
            } else {
                receiptStore.clearRunning(key: key)
                effectiveRunning = false
            }

            var updatedAt = entry.updatedAt
            var hasUnseenCompletion = false
            if hostAlive && !normTitle.isEmpty {
                if effectiveRunning || isWaitingInApp {
                    nextRunningByNormTitle[normTitle] = title.isEmpty ? "ChatGPT 云端对话" : title
                    clearedUnseenNormTitles.insert(normTitle)
                } else if isNewestForTitle {
                    seenDBNormTitles.insert(normTitle)
                    let justFinishedUnseen = (prevRunning[normTitle] != nil)
                        && !hasNativeUnread
                        && !(isClientFrontmost && activeWindowNormTitle == normTitle)
                    if justFinishedUnseen {
                        newlyUnseenByNormTitle[normTitle] = (title.isEmpty ? "ChatGPT 云端对话" : title, Date())
                    }
                    let unseenEntry = (!clearedUnseenNormTitles.contains(normTitle))
                        ? (newlyUnseenByNormTitle[normTitle] ?? unseenMap[normTitle])
                        : nil
                    if let unseenEntry {
                        hasUnseenCompletion = true
                        updatedAt = max(updatedAt, unseenEntry.completedAt)
                    }
                }
            }

            let phase: SessionPhase
            if isWaitingInApp {
                phase = .waitingInput
            } else if effectiveRunning {
                phase = .running
            } else if hasNativeUnread || hasUnseenCompletion {
                phase = .completedUnread
            } else if includeIdleHistory {
                phase = .idleRead
            } else {
                continue
            }

            var metaParts: [String] = []
            if isCloud { metaParts.append("云端") }
            if let ws = entry.cwd, !ws.isEmpty {
                metaParts.append(URL(fileURLWithPath: ws).lastPathComponent)
            }
            if let summary = inboxInfo?.description ?? autoInfo?.summary {
                let s = TextSanitizer.cleanPreview(summary, maxLength: 80)
                if !s.isEmpty { metaParts.append(s) }
            }

            let deepLink = makeCodexDeepLink(threadId: threadId, hostId: entry.hostId, isChatGPTCloud: isChatGPTCloud)
            let filterLink = isCloud ? "https://chatgpt.com/codex" : "codex://launch"
            let lastUsedSec = max(updatedAt.timeIntervalSince1970, activitySec)

            var catalogReasons: [String] = []
            if pendingSuggestionIds.contains(threadId) { catalogReasons.append("pending suggestion") }
            if liveWaiting { catalogReasons.append("AX sidebar live waiting") }
            if activeTurn { catalogReasons.append("active_chat_turns") }
            if cloudRunning { catalogReasons.append("chatgpt_async_status=\(entry.chatgptAsyncStatus ?? 0)") }
            if autoRunning { catalogReasons.append("automation running") }
            if liveWorking { catalogReasons.append("AX sidebar live working") }
            if !rawRunning && effectiveRunning { catalogReasons.append("running grace") }
            if isElectronUnread { catalogReasons.append("electron-thread-read-state-v1") }
            if inboxInfo != nil { catalogReasons.append("unread inbox") }
            if autoInfo?.isUnread == true { catalogReasons.append("automation unread") }
            if hasUnseenCompletion { catalogReasons.append("unseen completion (ChatGPT unfocused)") }

            if !normTitle.isEmpty {
                emittedNormTitles.insert(normTitle)
            }
            mergedByKey[key] = SessionItem(
                key: key,
                rawId: threadId,
                provider: provider,
                title: title.isEmpty ? (isCloud ? "GPT 云端任务 \(threadId.prefix(8))" : "GPT 会话 \(threadId.prefix(8))") : title,
                subtitle: metaParts.isEmpty ? provider.displayName : metaParts.joined(separator: " · "),
                phase: phase,
                updatedAt: updatedAt,
                lastUsedAt: Date(timeIntervalSince1970: lastUsedSec),
                lastUserInputAt: nil,
                workspacePath: entry.cwd,
                projectId: nil,
                hostId: entry.hostId,
                stepCount: nil,
                subagentCount: 0,
                isCurrentlyFocusedInClient: false,
                isAutomation: autoInfo != nil,
                isMarkedUnread: isElectronUnread,
                deepLinkURL: deepLink,
                filterPageURL: filterLink,
                fallbackWebURL: isChatGPTCloud ? "https://chatgpt.com/c/\(threadId)" : nil,
                explain: catalogReasons.isEmpty ? "catalog idle" : catalogReasons.joined(separator: "; ")
            )
        }

        for (threadId, inbox) in unreadInboxByThread where mergedByKey["gpt:\(threadId)"] == nil {
            if hiddenOrArchivedIds.contains(threadId) { continue }
            let key = "gpt:\(threadId)"

            mergedByKey[key] = SessionItem(
                key: key,
                rawId: threadId,
                provider: .gpt,
                title: inbox.title.isEmpty ? "ChatGPT 收件箱提醒" : inbox.title,
                subtitle: TextSanitizer.cleanPreview(inbox.description, maxLength: 80),
                phase: .completedUnread,
                updatedAt: inbox.createdAt,
                lastUsedAt: inbox.createdAt,
                lastUserInputAt: nil,
                workspacePath: nil,
                projectId: nil,
                hostId: "local",
                stepCount: nil,
                subagentCount: 0,
                isCurrentlyFocusedInClient: false,
                isAutomation: false,
                isMarkedUnread: false,
                deepLinkURL: "codex://threads/\(threadId)",
                filterPageURL: "codex://launch",
                fallbackWebURL: nil,
                explain: "unread inbox"
            )
        }

        // 尚未落盘入 catalog 的新云端对话：由 ChatGPT 侧栏 AX 实时状态合成条目
        let liveNow = Date()
        for (normTitle, entry) in liveSidebarStates where !matchedLiveNormTitles.contains(normTitle) {
            guard entry.isWorking || entry.isWaitingInput else { continue }
            let key = "gpt:live:\(normTitle)"
            let displayTitle = TextSanitizer.cleanPreview(entry.rawTitle, maxLength: 60)
            let resolvedTitle = displayTitle.isEmpty ? "ChatGPT 云端对话" : displayTitle
            if hostAlive {
                nextRunningByNormTitle[normTitle] = resolvedTitle
                clearedUnseenNormTitles.insert(normTitle)
            }
            emittedNormTitles.insert(normTitle)
            mergedByKey[key] = SessionItem(
                key: key,
                rawId: "live:\(normTitle)",
                provider: .gpt,
                title: resolvedTitle,
                subtitle: entry.isWaitingInput ? "云端 · 待处理" : "云端 · 处理中",
                phase: entry.isWaitingInput ? .waitingInput : .running,
                updatedAt: liveNow,
                lastUsedAt: liveNow,
                lastUserInputAt: nil,
                workspacePath: nil,
                projectId: nil,
                hostId: "chatgpt:live",
                stepCount: nil,
                subagentCount: 0,
                isCurrentlyFocusedInClient: false,
                isAutomation: false,
                isMarkedUnread: false,
                deepLinkURL: nil,
                filterPageURL: "codex://launch",
                fallbackWebURL: nil,
                explain: "AX sidebar live working=\(entry.isWorking) waiting=\(entry.isWaitingInput)"
            )
        }

        if hostAlive {
            let hasLiveSidebarInventory = (allSidebarNormTitles != nil && !(allSidebarNormTitles!.isEmpty))
            for (normTitle, rawTitle) in prevRunning
            where nextRunningByNormTitle[normTitle] == nil && !seenDBNormTitles.contains(normTitle) {
                // 若侧边栏可见且已不再包含该标题（例如新对话被 ChatGPT 自动重命名为摘要标题），
                // 说明旧标题已被替换/消失，绝不将其提升为幽灵未读条目。
                if hasLiveSidebarInventory, let visibleTitles = allSidebarNormTitles, !visibleTitles.contains(normTitle) {
                    clearedUnseenNormTitles.insert(normTitle)
                    continue
                }
                if !(isClientFrontmost && activeWindowNormTitle == normTitle) {
                    newlyUnseenByNormTitle[normTitle] = (rawTitle, liveNow)
                }
            }

            Self.liveCacheLock.lock()
            Self.activeRunningByNormTitle = nextRunningByNormTitle
            for k in clearedUnseenNormTitles {
                Self.unseenCompletedByNormTitle.removeValue(forKey: k)
            }
            for (k, v) in newlyUnseenByNormTitle {
                Self.unseenCompletedByNormTitle[k] = v
            }
            if hasLiveSidebarInventory, let visibleTitles = allSidebarNormTitles {
                let staleGhostKeys = Self.unseenCompletedByNormTitle.keys.filter { k in
                    !seenDBNormTitles.contains(k) && !visibleTitles.contains(k)
                }
                for k in staleGhostKeys {
                    Self.unseenCompletedByNormTitle.removeValue(forKey: k)
                }
            }
            if isClientFrontmost, let winNorm = activeWindowNormTitle, !winNorm.isEmpty {
                Self.unseenCompletedByNormTitle.removeValue(forKey: winNorm)
            }
            let remainingUnseen = Self.unseenCompletedByNormTitle
            Self.liveCacheLock.unlock()

            for (normTitle, info) in remainingUnseen where !emittedNormTitles.contains(normTitle) {
                let key = "gpt:live:\(normTitle)"
                if mergedByKey[key] == nil {
                    let displayTitle = TextSanitizer.cleanPreview(info.rawTitle, maxLength: 60)
                    mergedByKey[key] = SessionItem(
                        key: key,
                        rawId: "live:\(normTitle)",
                        provider: .gpt,
                        title: displayTitle.isEmpty ? "ChatGPT 云端对话" : displayTitle,
                        subtitle: "云端 · 已完成待看",
                        phase: .completedUnread,
                        updatedAt: info.completedAt,
                        lastUsedAt: info.completedAt,
                        lastUserInputAt: nil,
                        workspacePath: nil,
                        projectId: nil,
                        hostId: "chatgpt:live",
                        stepCount: nil,
                        subagentCount: 0,
                        isCurrentlyFocusedInClient: false,
                        isAutomation: false,
                        isMarkedUnread: false,
                        deepLinkURL: nil,
                        filterPageURL: "codex://launch",
                        fallbackWebURL: nil,
                        explain: "unseen completion (ChatGPT unfocused)"
                    )
                }
            }
        }

        // 补充：命令行启动的存活 codex exec 子任务（支持父进程链归属到 Claude 会话与「可能卡住」检测）
        for execItem in collectLiveExecSubtasks(now: now) {
            if mergedByKey[execItem.key] == nil {
                mergedByKey[execItem.key] = execItem
            }
        }

        let allValues = Array(mergedByKey.values)
        let actionable = allValues.filter { $0.phase.isActionable }
        let idle = allValues.filter { !$0.phase.isActionable }.sorted { $0.lastUsedAt > $1.lastUsedAt }.prefix(25)
        return actionable + idle
    }

    // MARK: - 命令行 `codex exec` 子任务探测、父会话归属与卡住检测

    private static let uuidRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#,
            options: [.caseInsensitive]
        )
    }()

    /// 判断进程命令行是否为 `codex exec` 子任务（排除 `exec-server` 等后台服务）
    static func isCodexExecCommand(_ args: [String]) -> Bool {
        guard let first = args.first else { return false }
        let exeName = URL(fileURLWithPath: first).lastPathComponent.lowercased()
        guard exeName == "codex" || exeName == "codex-cli" else { return false }
        var i = 1
        while i < args.count {
            let arg = args[i]
            if arg == "--" { break }
            if arg == "exec" { return true }
            if arg == "exec-server" { return false }
            // 跳过带参数的全局 flag（如 -c key=val / -m model / -C dir）
            if arg == "-c" || arg == "-m" || arg == "-C" || arg == "-s" || arg == "-p"
                || arg == "--config" || arg == "--model" || arg == "--cd" || arg == "--profile" {
                i += 2
                continue
            }
            if arg.hasPrefix("-") {
                i += 1
                continue
            }
            // 第一个非 flag 子命令不是 exec，直接返回 false
            return false
        }
        return false
    }

    static func extractExecCwd(from args: [String]) -> String? {
        var i = 1
        while i < args.count - 1 {
            let arg = args[i]
            if arg == "--" { break }
            if arg == "-C" || arg == "--cd" {
                let val = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                return val.isEmpty ? nil : val
            }
            if arg.hasPrefix("--cd=") {
                let val = String(arg.dropFirst("--cd=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return val.isEmpty ? nil : val
            }
            i += 1
        }
        return nil
    }

    static func extractResumeThreadId(from args: [String]) -> String? {
        guard let execIdx = args.firstIndex(of: "exec") else { return nil }
        var resumeIdx: Int?
        for i in (execIdx + 1)..<args.count {
            if args[i] == "--" { break }
            if args[i] == "resume" {
                resumeIdx = i
                break
            }
        }
        guard let start = resumeIdx else { return nil }

        // 常见带值选项（如 `codex exec resume -m gpt-6.3-astra --effort high -i img.png -o out.md <uuid> -`）
        let flagsWithValue: Set<String> = [
            "-m", "--model", "-c", "--config", "-C", "--cd",
            "-i", "--image", "-o", "--output-last-message",
            "-s", "--sandbox", "-p", "--profile",
            "--effort", "--service-tier", "--color", "--output-schema"
        ]

        var i = start + 1
        while i < args.count {
            let arg = args[i]
            if arg == "--" {
                i += 1
                while i < args.count {
                    if isUUIDString(args[i]) { return args[i].lowercased() }
                    i += 1
                }
                break
            }
            if flagsWithValue.contains(arg) {
                i += 2
                continue
            }
            if arg.hasPrefix("-") {
                i += 1
                continue
            }
            if isUUIDString(arg) {
                return arg.lowercased()
            }
            i += 1
        }

        // 兜底：兼容未来新增未知选项，扫描 resume 之后任意严格 36 字符 UUID 参数
        for j in (start + 1)..<args.count {
            if isUUIDString(args[j]) {
                return args[j].lowercased()
            }
        }
        return nil
    }

    private static func isUUIDString(_ s: String) -> Bool {
        let ns = s as NSString
        guard ns.length == 36 else { return false }
        return uuidRegex.firstMatch(in: s, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func extractThreadId(fromRolloutPath path: String) -> String? {
        let name = URL(fileURLWithPath: path).lastPathComponent
        let ns = name as NSString
        let matches = uuidRegex.matches(in: name, options: [], range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { return nil }
        return ns.substring(with: last.range).lowercased()
    }

    /// 评估 `codex exec` 进程是否可能卡住（例如等待标准输入、既无子进程又无 CPU / rollout 进展）
    static func evaluateExecStuck(
        pid: pid_t,
        now: TimeInterval,
        uptimeSec: TimeInterval,
        cpuSec: Double,
        hasChildren: Bool,
        rolloutSize: Int64?,
        rolloutMtime: TimeInterval?
    ) -> (isStuck: Bool, idleMinutes: Int) {
        let curSize = rolloutSize ?? 0
        let lastActiveAt: TimeInterval
        liveCacheLock.lock()
        if var prev = execActivityByPid[pid] {
            if hasChildren || (cpuSec - prev.cpuSec >= 0.05) || (curSize > prev.rolloutSize) {
                prev.lastActiveAt = now
            }
            prev.cpuSec = max(prev.cpuSec, cpuSec)
            prev.rolloutSize = max(prev.rolloutSize, curSize)
            execActivityByPid[pid] = prev
            lastActiveAt = prev.lastActiveAt
        } else {
            let initialActive: TimeInterval
            if hasChildren {
                initialActive = now
            } else if let mtime = rolloutMtime {
                initialActive = mtime
            } else {
                initialActive = now - max(0, uptimeSec)
            }
            execActivityByPid[pid] = (cpuSec, curSize, initialActive)
            lastActiveAt = initialActive
        }
        liveCacheLock.unlock()

        let rolloutStaleSec = rolloutMtime.map { max(0, now - $0) } ?? max(0, uptimeSec)
        let inactiveSec = max(0, now - lastActiveAt)

        // 条件 1：典型卡在标准输入（运行 >= 90s，无子进程，累计 CPU < 0.5s，且 rollout 长时间未创建/未更新）
        let stuckAtStdin = (uptimeSec >= 90 && !hasChildren && cpuSec < 0.5 && rolloutStaleSec >= 90)
        // 条件 2：运行中途僵死（运行 >= 180s，无子进程，且 rollout 与 CPU 均 >= 180s 无进展）
        let stuckMidRun = (uptimeSec >= 180 && !hasChildren && rolloutStaleSec >= 180 && inactiveSec >= 180)
        if stuckAtStdin || stuckMidRun {
            let mins = max(1, Int(max(rolloutStaleSec, inactiveSec) / 60.0))
            return (true, mins)
        }
        return (false, 0)
    }

    private func scanLiveExecProcesses() -> [LiveExecProcessSnapshot] {
        if let override = liveExecProcessesOverride {
            return override
        }
        // 单测若显式指定 assumeHostAliveForTesting 且未注入 mock 进程，则不扫宿主机真实进程
        if assumeHostAliveForTesting != nil {
            return []
        }
        let candidatePids = ProcessFDScanner.pids(named: ["codex", "codex-cli"])
        guard !candidatePids.isEmpty else { return [] }

        let childMap = ProcessFDScanner.childPidMap()
        let sessionsPrefix = (codexDir as NSString).appendingPathComponent("sessions")
        let realSessionsPrefix = (sessionsPrefix as NSString).resolvingSymlinksInPath

        var out: [LiveExecProcessSnapshot] = []
        for pid in candidatePids {
            guard let args = ProcessFDScanner.commandArgs(pid: pid), Self.isCodexExecCommand(args) else {
                continue
            }
            guard let bsd = ProcessFDScanner.bsdInfo(pid: pid) else { continue }
            let cpu = ProcessFDScanner.taskCPUSeconds(pid: pid) ?? 0
            let hasChildren = !(childMap[pid]?.isEmpty ?? true)
            let openRollouts = ProcessFDScanner.openVnodePaths(pids: [pid]) { path in
                path.hasSuffix(".jsonl")
                    && (path.hasPrefix(sessionsPrefix) || path.hasPrefix(realSessionsPrefix))
                    && URL(fileURLWithPath: path).lastPathComponent.hasPrefix("rollout-")
            }
            let rolloutPath = openRollouts.sorted().last
            let ancestors = ProcessFDScanner.ancestorPids(of: pid, maxDepth: 10)
            let procCwd = ProcessFDScanner.currentWorkingDirectory(pid: pid)
            out.append(
                LiveExecProcessSnapshot(
                    pid: pid,
                    args: args,
                    startSeconds: TimeInterval(bsd.startSeconds),
                    cpuSeconds: cpu,
                    hasChildren: hasChildren,
                    openRolloutPath: rolloutPath,
                    ancestorPids: ancestors,
                    processCwd: procCwd
                )
            )
        }
        return out
    }

    struct ClaudeExecParentCandidate: Sendable, Equatable {
        let pid: pid_t
        let key: String
        let cwd: String?
        let status: String
        let updatedAtSec: TimeInterval
    }

    /// 归一化路径以便按目录组件边界做父/子匹配（处理 `~`、软链与末尾 `/`）
    static func normalizePathForMatch(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") || trimmed.hasPrefix("~") else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        var path = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path.isEmpty ? nil : path
    }

    private static func isGenericDirectoryForParentMatch(_ normalizedPath: String, homeDirectory: String) -> Bool {
        var generic: Set<String> = [
            "/", "/tmp", "/private/tmp", "/var", "/private/var",
            "/Users", "/Applications", "/Library", "/System", "/opt"
        ]
        if let normHome = normalizePathForMatch(homeDirectory) {
            generic.insert(normHome)
            for sub in ["Desktop", "Documents", "Downloads"] {
                generic.insert((normHome as NSString).appendingPathComponent(sub))
            }
        }
        return generic.contains(normalizedPath)
    }

    struct ExecParentCandidate: Sendable, Equatable {
        let pid: pid_t
        let key: String
        let cwd: String?
        let updatedAtSec: TimeInterval
    }

    /// 当嵌套 `codex exec` 脱离进程树（PPID=1）时，仅按「严格子目录」关系兜底归属到父 `codex exec`：
    /// 绝不允许同目录兄弟 `codex exec` 互认父子，防止成环或误挂。
    static func matchExecParentKeyByStrictSubdirCwd(
        execCwd: String?,
        execPid: pid_t,
        candidates: [ExecParentCandidate],
        homeDirectory: String = NSHomeDirectory()
    ) -> String? {
        guard let normExec = normalizePathForMatch(execCwd) else { return nil }
        let execDepth = normExec.split(separator: "/").count

        typealias Rank = (depthDiff: Int, negCandDepth: Int, negUpdatedAt: TimeInterval)
        var best: (rank: Rank, key: String)?

        for cand in candidates {
            guard cand.pid != execPid, let normCand = normalizePathForMatch(cand.cwd) else { continue }
            guard normExec.hasPrefix(normCand + "/") else { continue }
            guard !isGenericDirectoryForParentMatch(normCand, homeDirectory: homeDirectory) else { continue }

            let candDepth = normCand.split(separator: "/").count
            let depthDiff = max(1, execDepth - candDepth)
            let rank: Rank = (depthDiff, -candDepth, -cand.updatedAtSec)
            if let cur = best {
                if rank < cur.rank {
                    best = (rank, cand.key)
                }
            } else {
                best = (rank, cand.key)
            }
        }
        return best?.key
    }

    /// 当 `codex exec` 脱离进程树导致祖先 PID 匹配失败时，按工作目录兜底归属到活跃的 Claude 主会话。
    /// 优先级：精确相等 > 子目录（exec 在主会话下） > 父目录（主会话在 exec 下） > 目录更近更深 > 活跃态（busy/waiting） > 更新时间最新。
    static func matchExecParentKeyByCwd(
        execCwd: String?,
        candidates: [ClaudeExecParentCandidate],
        homeDirectory: String = NSHomeDirectory()
    ) -> String? {
        guard let normExec = normalizePathForMatch(execCwd) else { return nil }
        let execDepth = normExec.split(separator: "/").count

        typealias Rank = (matchKind: Int, depthDiff: Int, negCandDepth: Int, statusRank: Int, negUpdatedAt: TimeInterval)
        var best: (rank: Rank, key: String)?

        for cand in candidates {
            guard let normCand = normalizePathForMatch(cand.cwd) else { continue }
            let matchKind: Int
            if normExec == normCand {
                matchKind = 0
            } else if normExec.hasPrefix(normCand + "/") {
                guard !isGenericDirectoryForParentMatch(normCand, homeDirectory: homeDirectory) else { continue }
                matchKind = 1
            } else if normCand.hasPrefix(normExec + "/") {
                guard !isGenericDirectoryForParentMatch(normExec, homeDirectory: homeDirectory) else { continue }
                matchKind = 2
            } else {
                continue
            }
            let candDepth = normCand.split(separator: "/").count
            let depthDiff = abs(execDepth - candDepth)
            let isActive = (cand.status == "busy" || cand.status == "waiting")
            let rank: Rank = (matchKind, depthDiff, -candDepth, isActive ? 0 : 1, -cand.updatedAtSec)
            if let cur = best {
                if rank < cur.rank {
                    best = (rank, cand.key)
                }
            } else {
                best = (rank, cand.key)
            }
        }
        return best?.key
    }

    /// 读取 `~/.claude/sessions/<pid>.json`，同时支持祖先 PID 匹配与 `cwd` 兜底归属
    private func loadClaudeRegistryCandidates() -> [ClaudeExecParentCandidate] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: claudeRegistryDir) else { return [] }
        let checkAlive = (assumeHostAliveForTesting == nil)
        var out: [ClaudeExecParentCandidate] = []
        for fn in files where fn.hasSuffix(".json") {
            let full = (claudeRegistryDir as NSString).appendingPathComponent(fn)
            guard let data = fm.contents(atPath: full),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let pid = (json["pid"] as? NSNumber)?.int32Value ?? Int32(String(fn.dropLast(5))) ?? 0
            guard pid > 0 else { continue }
            if checkAlive && !ProcessFDScanner.isAlive(pid) { continue }
            if let kind = json["kind"] as? String, kind != "interactive" { continue }
            let hostId = (json["hostSessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sid = (json["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let keyId = (hostId?.isEmpty == false ? hostId : sid), !keyId.isEmpty else { continue }
            let rawCwd = (json["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cwd = (rawCwd?.isEmpty == false) ? rawCwd : nil
            let status = ((json["status"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let rawTs = ((json["statusUpdatedAt"] ?? json["updatedAt"] ?? json["startedAt"]) as? NSNumber)?.doubleValue ?? 0
            let updatedAtSec = rawTs > 1_000_000_000_000 ? rawTs / 1000.0 : rawTs
            out.append(
                ClaudeExecParentCandidate(
                    pid: pid,
                    key: "claude:\(keyId)",
                    cwd: cwd,
                    status: status,
                    updatedAtSec: updatedAtSec
                )
            )
        }
        return out
    }

    private func fetchExecThreadMetadata(ids: [String]) -> [String: (title: String, cwd: String?, rolloutPath: String)] {
        guard !ids.isEmpty, FileManager.default.fileExists(atPath: stateDBPath) else { return [:] }
        let safeIds = ids.filter { Self.isUUIDString($0) }
        guard !safeIds.isEmpty else { return [:] }
        let inClause = safeIds.map { "'\($0)'" }.joined(separator: ",")
        let sql = "SELECT id, title, cwd, rollout_path FROM threads WHERE id IN (\(inClause));"
        var map: [String: (title: String, cwd: String?, rolloutPath: String)] = [:]
        for row in SQLiteReader.query(path: stateDBPath, sql: sql) {
            guard let id = row["id"]?.stringValue, !id.isEmpty else { continue }
            let title = row["title"]?.stringValue ?? ""
            let cwd = row["cwd"]?.stringValue
            let rpath = row["rollout_path"]?.stringValue ?? ""
            map[id.lowercased()] = (title, cwd?.isEmpty == true ? nil : cwd, rpath)
        }
        return map
    }

    private func collectLiveExecSubtasks(now: TimeInterval) -> [SessionItem] {
        let procs = scanLiveExecProcesses()
        // 清理已退出进程的卡住追踪缓存
        let livePids = Set(procs.map(\.pid))
        Self.liveCacheLock.lock()
        Self.execActivityByPid = Self.execActivityByPid.filter { livePids.contains($0.key) }
        Self.liveCacheLock.unlock()

        guard !procs.isEmpty else { return [] }

        let claudeCandidates = loadClaudeRegistryCandidates()
        var claudeByPid: [pid_t: String] = [:]
        for cand in claudeCandidates {
            claudeByPid[cand.pid] = cand.key
        }
        var resolvedThreadIds: [String] = []
        for p in procs {
            if let rpath = p.openRolloutPath, let tid = Self.extractThreadId(fromRolloutPath: rpath) {
                resolvedThreadIds.append(tid)
            } else if let tid = Self.extractResumeThreadId(from: p.args) {
                resolvedThreadIds.append(tid)
            }
        }
        let metaByTid = fetchExecThreadMetadata(ids: resolvedThreadIds)

        // 预先构建全部存活 `codex exec` 的 key 与 cwd 索引，支持二级/多级嵌套 `codex exec` 归属到父 `codex exec`
        struct ResolvedExecInfo {
            let proc: LiveExecProcessSnapshot
            let threadId: String?
            let meta: (title: String, cwd: String?, rolloutPath: String)?
            let rolloutPath: String?
            let rolloutStat: FileLockProbe.StatInfo?
            let cwd: String?
            let rawId: String
            let key: String
            let updatedAt: Date
        }

        var resolvedProcs: [ResolvedExecInfo] = []
        resolvedProcs.reserveCapacity(procs.count)
        var execKeyByPid: [pid_t: String] = [:]
        var execParentCandidates: [ExecParentCandidate] = []

        for proc in procs {
            let tidFromFD = proc.openRolloutPath.flatMap { Self.extractThreadId(fromRolloutPath: $0) }
            let tidFromArgs = Self.extractResumeThreadId(from: proc.args)
            let threadId = tidFromFD ?? tidFromArgs
            let meta = threadId.flatMap { metaByTid[$0] }
            let rolloutPath = proc.openRolloutPath ?? (meta?.rolloutPath.isEmpty == false ? meta?.rolloutPath : nil)
            let rolloutStat = rolloutPath.flatMap { FileLockProbe.statInfo($0) }
            let cwd = meta?.cwd ?? Self.extractExecCwd(from: proc.args) ?? proc.processCwd
            let rawId = threadId ?? "exec-pid-\(proc.pid)"
            let key = "gpt:exec:\(rawId)"
            let updatedAt = rolloutStat?.mtime ?? Date(timeIntervalSince1970: proc.startSeconds)

            execKeyByPid[proc.pid] = key
            execParentCandidates.append(
                ExecParentCandidate(
                    pid: proc.pid,
                    key: key,
                    cwd: cwd,
                    updatedAtSec: updatedAt.timeIntervalSince1970
                )
            )
            resolvedProcs.append(
                ResolvedExecInfo(
                    proc: proc,
                    threadId: threadId,
                    meta: meta,
                    rolloutPath: rolloutPath,
                    rolloutStat: rolloutStat,
                    cwd: cwd,
                    rawId: rawId,
                    key: key,
                    updatedAt: updatedAt
                )
            )
        }

        var items: [SessionItem] = []
        for info in resolvedProcs {
            let proc = info.proc
            let meta = info.meta
            let rolloutStat = info.rolloutStat
            let cwd = info.cwd
            let rawId = info.rawId
            let key = info.key
            let updatedAt = info.updatedAt

            let uptimeSec = max(0, now - proc.startSeconds)
            let stuckEval = Self.evaluateExecStuck(
                pid: proc.pid,
                now: now,
                uptimeSec: uptimeSec,
                cpuSec: proc.cpuSeconds,
                hasChildren: proc.hasChildren,
                rolloutSize: rolloutStat?.size,
                rolloutMtime: rolloutStat?.mtime.timeIntervalSince1970
            )

            let wsName = cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
            let rawTitle = (meta?.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? meta!.title
                : (wsName.map { "Codex 子任务 · \($0)" } ?? "Codex 子任务 (PID \(proc.pid))")
            let cleanTitle = TextSanitizer.cleanPreview(rawTitle, maxLength: 60)

            // 沿祖先 PID 链从近到远优先归属到最近的父 `codex exec` 或 Claude 主会话；脱离进程树时先按严格子目录匹配父 `codex exec`，再按 cwd 匹配 Claude
            var pidParentKey: String? = nil
            var pidParentSource = "pid"
            for ancPid in proc.ancestorPids {
                if ancPid != proc.pid, let parentExecKey = execKeyByPid[ancPid], parentExecKey != key {
                    pidParentKey = parentExecKey
                    pidParentSource = "exec_pid"
                    break
                }
                if let claudeKey = claudeByPid[ancPid] {
                    pidParentKey = claudeKey
                    pidParentSource = "pid"
                    break
                }
            }

            let parentKey: String?
            let parentMatchSource: String
            if let pidParentKey {
                parentKey = pidParentKey
                parentMatchSource = pidParentSource
            } else if let execCwdParentKey = Self.matchExecParentKeyByStrictSubdirCwd(
                execCwd: cwd,
                execPid: proc.pid,
                candidates: execParentCandidates,
                homeDirectory: homeDirectory
            ), execCwdParentKey != key {
                parentKey = execCwdParentKey
                parentMatchSource = "exec_cwd"
            } else if let cwdParentKey = Self.matchExecParentKeyByCwd(
                execCwd: cwd,
                candidates: claudeCandidates,
                homeDirectory: homeDirectory
            ) {
                parentKey = cwdParentKey
                parentMatchSource = "cwd"
            } else {
                parentKey = nil
                parentMatchSource = "none"
            }
            let cpuStr = String(format: "%.1f", proc.cpuSeconds)

            var subParts: [String] = []
            if let wsName, !wsName.isEmpty { subParts.append(wsName) }
            subParts.append("codex exec")
            if stuckEval.isStuck {
                subParts.append("无进展 \(stuckEval.idleMinutes)m · CPU \(cpuStr)s")
            } else {
                subParts.append("CPU \(cpuStr)s")
            }

            let explain = stuckEval.isStuck
                ? "codex exec pid=\(proc.pid) stuck(idle=\(stuckEval.idleMinutes)m cpu=\(cpuStr)s children=\(proc.hasChildren)) parent=\(parentMatchSource)"
                : "codex exec pid=\(proc.pid) active(cpu=\(cpuStr)s children=\(proc.hasChildren)) parent=\(parentMatchSource)"

            items.append(
                SessionItem(
                    key: key,
                    rawId: rawId,
                    provider: .gpt,
                    title: cleanTitle.isEmpty ? "Codex 子任务 (PID \(proc.pid))" : cleanTitle,
                    subtitle: subParts.joined(separator: " · "),
                    phase: stuckEval.isStuck ? .waitingInput : .running,
                    updatedAt: updatedAt,
                    lastUsedAt: updatedAt,
                    lastUserInputAt: nil,
                    workspacePath: cwd,
                    projectId: nil,
                    hostId: "exec",
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: false,
                    isAutomation: false,
                    isMarkedUnread: false,
                    deepLinkURL: nil,
                    filterPageURL: "codex://launch",
                    fallbackWebURL: nil,
                    explain: explain,
                    hostPid: proc.pid,
                    parentKey: parentKey,
                    aliasIds: nil,
                    statusLabelOverride: stuckEval.isStuck ? "可能卡住" : nil
                )
            )
        }
        return items
    }

    /// 当 `includeIdleHistory == false` 时，为活跃子任务补齐处于空闲态的 Codex / GPT 父会话上下文节点
    func loadContextParentItems(forIds targetIds: Set<String>) -> [SessionItem] {
        let safeIds = targetIds.map { $0.lowercased() }.filter { Self.isUUIDString($0) }
        guard !safeIds.isEmpty else { return [] }
        let inClause = safeIds.map { "'\($0)'" }.joined(separator: ",")
        let catalogEntries = fetchCatalogEntries()

        var itemsById: [String: SessionItem] = [:]
        if FileManager.default.fileExists(atPath: stateDBPath) {
            let sql = """
            SELECT id, title, preview, cwd, updated_at
            FROM threads
            WHERE archived = 0 AND lower(id) IN (\(inClause));
            """
            for row in SQLiteReader.query(path: stateDBPath, sql: sql) {
                guard let id = row["id"]?.stringValue, !id.isEmpty else { continue }
                let hostInfo = catalogEntries[id]
                let hostId = hostInfo?.hostId ?? "local"
                let isChatGPTCloud = isChatGPTCloudHost(hostInfo)
                let rawTitle = (hostInfo?.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? hostInfo!.displayTitle
                    : (row["title"]?.stringValue ?? "")
                let cleanTitle = TextSanitizer.cleanPreview(rawTitle, maxLength: 60)
                let cwd = row["cwd"]?.stringValue
                let wsPath = (cwd?.isEmpty == false) ? cwd : hostInfo?.cwd
                let wsName = wsPath.map { URL(fileURLWithPath: $0).lastPathComponent }
                let updated = DateParser.dateFromUnix(row["updated_at"]?.doubleValue) ?? hostInfo?.updatedAt ?? Date()
                let deepLink = makeCodexDeepLink(threadId: id, hostId: hostId, isChatGPTCloud: isChatGPTCloud)
                itemsById[id.lowercased()] = SessionItem(
                    key: "gpt:\(id)",
                    rawId: id,
                    provider: .gpt,
                    title: cleanTitle.isEmpty ? "ChatGPT 会话 \(id.prefix(8))" : cleanTitle,
                    subtitle: wsName ?? "GPT",
                    phase: .idleRead,
                    updatedAt: updated,
                    lastUsedAt: updated,
                    lastUserInputAt: nil,
                    workspacePath: wsPath,
                    projectId: nil,
                    hostId: hostId,
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: false,
                    isAutomation: false,
                    isMarkedUnread: false,
                    deepLinkURL: deepLink,
                    filterPageURL: isChatGPTCloud ? "https://chatgpt.com/codex" : "codex://launch",
                    fallbackWebURL: isChatGPTCloud ? "https://chatgpt.com/c/\(id)" : nil,
                    explain: "context parent for active child"
                )
            }
        }

        // 兜底：若目标仅存在于 codex.db catalog（例如云端会话）
        for id in safeIds where itemsById[id] == nil {
            guard let entry = catalogEntries.first(where: { $0.key.lowercased() == id })?.value else { continue }
            let isChatGPTCloud = isChatGPTCloudHost(entry)
            let cleanTitle = TextSanitizer.cleanPreview(entry.displayTitle, maxLength: 60)
            let wsName = entry.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
            let deepLink = makeCodexDeepLink(threadId: entry.threadId, hostId: entry.hostId, isChatGPTCloud: isChatGPTCloud)
            itemsById[id] = SessionItem(
                key: "gpt:\(entry.threadId)",
                rawId: entry.threadId,
                provider: .gpt,
                title: cleanTitle.isEmpty ? "GPT 会话 \(entry.threadId.prefix(8))" : cleanTitle,
                subtitle: wsName ?? "GPT",
                phase: .idleRead,
                updatedAt: entry.updatedAt,
                lastUsedAt: entry.updatedAt,
                lastUserInputAt: nil,
                workspacePath: entry.cwd,
                projectId: nil,
                hostId: entry.hostId,
                stepCount: nil,
                subagentCount: 0,
                isCurrentlyFocusedInClient: false,
                isAutomation: false,
                isMarkedUnread: false,
                deepLinkURL: deepLink,
                filterPageURL: isChatGPTCloud ? "https://chatgpt.com/codex" : "codex://launch",
                fallbackWebURL: isChatGPTCloud ? "https://chatgpt.com/c/\(entry.threadId)" : nil,
                explain: "context parent from catalog"
            )
        }
        return Array(itemsById.values)
    }

    // MARK: - Sub-queries

    private struct LocalThreadRow {
        let id: String
        let rolloutPath: String
        let updatedAt: Date
        let cwd: String?
        let title: String
        let preview: String
        let hasUnreadReceipt: Bool
    }

    private func fetchLocalThreads() -> [LocalThreadRow]? {
        guard FileManager.default.fileExists(atPath: stateDBPath) else { return [] }
        let sql = """
        SELECT t.id, t.rollout_path, t.updated_at, t.source, t.cwd, t.title, t.preview, r.first_unread_turn
        FROM threads t
        LEFT JOIN thread_read_receipts r ON t.id = r.thread_id
        WHERE t.archived = 0
          AND t.attached_thread_parent_id IS NULL
          AND t.source NOT LIKE '{"subagent":%'
          AND t.source != 'exec'
        ORDER BY t.updated_at DESC
        LIMIT 250;
        """
        guard let rows = SQLiteReader.queryOptional(path: stateDBPath, sql: sql) else {
            return nil
        }
        var out: [LocalThreadRow] = []
        for row in rows {
            guard let id = row["id"]?.stringValue, !id.isEmpty else { continue }
            let rolloutPath = row["rollout_path"]?.stringValue ?? ""
            let updated = DateParser.dateFromUnix(row["updated_at"]?.doubleValue) ?? Date(timeIntervalSince1970: 0)
            let cwd = row["cwd"]?.stringValue
            let title = row["title"]?.stringValue ?? ""
            let preview = row["preview"]?.stringValue ?? ""
            let unreadStr = row["first_unread_turn"]?.stringValue ?? ""
            out.append(
                LocalThreadRow(
                    id: id,
                    rolloutPath: rolloutPath,
                    updatedAt: updated,
                    cwd: cwd?.isEmpty == true ? nil : cwd,
                    title: title,
                    preview: preview,
                    hasUnreadReceipt: !unreadStr.isEmpty
                )
            )
        }
        return out
    }

    private struct CatalogEntry {
        let hostId: String
        let hostKind: String
        let threadId: String
        let displayTitle: String
        let cwd: String?
        let conversationOrigin: String?
        let chatgptAsyncStatus: Int?
        let updatedAt: Date
    }

    private func fetchCatalogEntries() -> [String: CatalogEntry] {
        let sql = """
        SELECT c.host_id, h.host_kind, c.thread_id, c.display_title, c.cwd,
               c.conversation_origin, c.chatgpt_async_status, c.source_updated_at
        FROM local_thread_catalog c
        LEFT JOIN local_thread_catalog_hosts h ON c.host_id = h.host_id
        WHERE c.missing_candidate = 0
          AND (c.thread_source IS NULL OR (c.thread_source NOT LIKE '{"subagent":%' AND c.thread_source != 'exec'))
        ORDER BY c.source_updated_at DESC
        LIMIT 400;
        """
        var map: [String: CatalogEntry] = [:]
        for row in SQLiteReader.query(path: codexDBPath, sql: sql) {
            guard let tid = row["thread_id"]?.stringValue, !tid.isEmpty else { continue }
            let hostId = row["host_id"]?.stringValue ?? "local"
            let hostKind = row["host_kind"]?.stringValue ?? "local"
            let title = row["display_title"]?.stringValue ?? ""
            let cwd = row["cwd"]?.stringValue
            let origin = row["conversation_origin"]?.stringValue
            let asyncStatus = row["chatgpt_async_status"]?.intValue
            let updated = DateParser.dateFromUnix(row["source_updated_at"]?.doubleValue) ?? Date(timeIntervalSince1970: 0)

            if map[tid] == nil || hostId != "local" {
                map[tid] = CatalogEntry(
                    hostId: hostId,
                    hostKind: hostKind,
                    threadId: tid,
                    displayTitle: title,
                    cwd: cwd?.isEmpty == true ? nil : cwd,
                    conversationOrigin: origin,
                    chatgptAsyncStatus: asyncStatus,
                    updatedAt: updated
                )
            }
        }
        return map
    }

    private func isCloudHost(_ entry: CatalogEntry?) -> Bool {
        guard let entry else { return false }
        if entry.hostId == "local" { return false }
        let kind = entry.hostKind.lowercased()
        if kind == "chatgpt" || kind == "remote-control" || kind == "ssh" || kind == "wsl" {
            return true
        }
        return entry.hostId.hasPrefix("chatgpt:") || entry.hostId.hasPrefix("remote")
    }

    private func isChatGPTCloudHost(_ entry: CatalogEntry?) -> Bool {
        guard let entry else { return false }
        return entry.hostKind.lowercased() == "chatgpt" || entry.hostId.hasPrefix("chatgpt:")
    }

    private func fetchActiveChatTurns(now: TimeInterval) -> Set<String>? {
        let sql = "SELECT thread_id, observed_at_ms FROM active_chat_turns;"
        guard let rows = SQLiteReader.queryOptional(path: codexDBPath, sql: sql) else { return nil }
        var set = Set<String>()
        for row in rows {
            guard let tid = row["thread_id"]?.stringValue, !tid.isEmpty else { continue }
            set.insert(tid)
        }
        return set
    }

    private func fetchPendingSuggestionThreadIds() -> Set<String> {
        let sql = "SELECT thread_id FROM live_visualization_suggestions WHERE status = 'pending';"
        var set = Set<String>()
        for row in SQLiteReader.query(path: codexDBPath, sql: sql) {
            if let tid = row["thread_id"]?.stringValue, !tid.isEmpty {
                set.insert(tid)
            }
        }
        return set
    }

    private struct InboxInfo {
        let title: String
        let description: String
        let createdAt: Date
    }

    private func fetchUnreadInboxItems() -> [String: InboxInfo] {
        let sql = """
        SELECT title, description, thread_id, created_at
        FROM inbox_items
        WHERE read_at IS NULL AND thread_id IS NOT NULL
        ORDER BY created_at DESC
        LIMIT 20;
        """
        var map: [String: InboxInfo] = [:]
        for row in SQLiteReader.query(path: codexDBPath, sql: sql) {
            guard let tid = row["thread_id"]?.stringValue, !tid.isEmpty else { continue }
            let title = row["title"]?.stringValue ?? ""
            let desc = row["description"]?.stringValue ?? ""
            let created = DateParser.dateFromUnix(row["created_at"]?.doubleValue) ?? Date()
            map[tid] = InboxInfo(title: title, description: desc, createdAt: created)
        }
        return map
    }

    private struct AutomationInfo {
        let isRunning: Bool
        let isUnread: Bool
        let summary: String
    }

    private func fetchAutomationRuns() -> [String: AutomationInfo] {
        let sql = """
        SELECT thread_id, status, read_at, thread_title, inbox_title, inbox_summary
        FROM automation_runs
        ORDER BY updated_at DESC
        LIMIT 20;
        """
        var map: [String: AutomationInfo] = [:]
        for row in SQLiteReader.query(path: codexDBPath, sql: sql) {
            guard let tid = row["thread_id"]?.stringValue, !tid.isEmpty else { continue }
            let status = (row["status"]?.stringValue ?? "").uppercased()
            let readAt = row["read_at"]?.doubleValue
            let isRunning = status.contains("RUNNING") || status.contains("PROGRESS") || status.contains("PENDING")
            let isUnread = (readAt == nil || readAt == 0) && !isRunning
            let summary = row["inbox_summary"]?.stringValue ?? row["inbox_title"]?.stringValue ?? ""
            map[tid] = AutomationInfo(isRunning: isRunning, isUnread: isUnread, summary: summary)
        }
        return map
    }

    private static let globalJsonCacheLock = NSLock()
    private static var cachedElectronUnread: (path: String, inode: UInt64, dataVersion: Int64, ids: Set<String>)?
    private static var cachedUserActivity: (path: String, inode: UInt64, dataVersion: Int64, map: [String: TimeInterval])?

    private func fetchElectronUnreadThreadIds() -> Set<String>? {
        let stamp = SQLiteConnectionPool.shared.versionStamp(of: globalStateDBPath)
        if let stamp {
            Self.globalJsonCacheLock.lock()
            if let hit = Self.cachedElectronUnread,
               hit.path == globalStateDBPath, hit.inode == stamp.inode, hit.dataVersion == stamp.dataVersion {
                Self.globalJsonCacheLock.unlock()
                return hit.ids
            }
            Self.globalJsonCacheLock.unlock()
        }

        let sql = "SELECT value FROM settings WHERE key = 'electron-thread-read-state-v1' LIMIT 1;"
        guard let rows = SQLiteReader.queryOptional(path: globalStateDBPath, sql: sql) else {
            return nil
        }
        guard let jsonStr = rows.first?["value"]?.stringValue,
              let data = jsonStr.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let unreadByIdentity = root["unreadByIdentity"] as? [String: Any] else {
            return nil
        }
        var ids = Set<String>()
        for (_, identityObj) in unreadByIdentity {
            guard let buckets = identityObj as? [String: Any] else { continue }
            for (_, arrObj) in buckets {
                if let threadIds = arrObj as? [String] {
                    for tid in threadIds where !tid.isEmpty {
                        ids.insert(tid)
                    }
                }
            }
        }
        if let stamp {
            Self.globalJsonCacheLock.lock()
            Self.cachedElectronUnread = (globalStateDBPath, stamp.inode, stamp.dataVersion, ids)
            Self.globalJsonCacheLock.unlock()
        }
        return ids
    }

    private func fetchArchivedOrSubagentThreadIds() -> Set<String> {
        guard FileManager.default.fileExists(atPath: stateDBPath) else { return [] }
        let sql = """
        SELECT id
        FROM threads
        WHERE archived != 0
           OR attached_thread_parent_id IS NOT NULL
           OR source LIKE '{"subagent":%'
           OR source = 'exec';
        """
        var ids = Set<String>()
        for row in SQLiteReader.query(path: stateDBPath, sql: sql) {
            if let id = row["id"]?.stringValue, !id.isEmpty {
                ids.insert(id)
            }
        }
        return ids
    }

    private func fetchUserActivityTimes() -> [String: TimeInterval] {
        let stamp = SQLiteConnectionPool.shared.versionStamp(of: globalStateDBPath)
        if let stamp {
            Self.globalJsonCacheLock.lock()
            if let hit = Self.cachedUserActivity,
               hit.path == globalStateDBPath, hit.inode == stamp.inode, hit.dataVersion == stamp.dataVersion {
                Self.globalJsonCacheLock.unlock()
                return hit.map
            }
            Self.globalJsonCacheLock.unlock()
        }

        let sql = "SELECT value FROM settings WHERE key = 'thread-user-activity-times-v1' LIMIT 1;"
        guard let row = SQLiteReader.query(path: globalStateDBPath, sql: sql).first,
              let jsonStr = row["value"]?.stringValue,
              let data = jsonStr.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var result: [String: TimeInterval] = [:]
        for (k, v) in dict {
            guard let num = v as? Double else { continue }
            let sec = num > 100_000_000_000 ? num / 1000.0 : num
            if let data = k.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [String],
               let threadId = arr.last {
                result[threadId] = max(result[threadId] ?? 0, sec)
            } else {
                result[k] = max(result[k] ?? 0, sec)
            }
        }
        if let stamp {
            Self.globalJsonCacheLock.lock()
            Self.cachedUserActivity = (globalStateDBPath, stamp.inode, stamp.dataVersion, result)
            Self.globalJsonCacheLock.unlock()
        }
        return result
    }

    private struct RolloutTailStatus {
        var isRunning: Bool = false
        var isWaitingUserInput: Bool = false
        var lastAgentMessage: String?
        var mtime: Date?
    }

    /// 宿主存活：ChatGPT.app（Codex 桌面）或 codex CLI 进程
    private func isCodexHostAlive() -> Bool {
        if let override = assumeHostAliveForTesting { return override }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.gpt.bundleIdentifier)
            .filter({ !$0.isTerminated }).isEmpty {
            return true
        }
        return !ProcessFDScanner.pids(named: ["codex", "codex-cli"]).isEmpty
    }

    private struct ParsedRolloutTail {
        var openTurn = false
        var openCalls = Set<String>()
        var anonymousOpenCall = false
        var waiting = false
        var lastAgentMessage: String?
    }

    private static let tailCacheLock = NSLock()
    private static var tailCache: [String: (stat: FileLockProbe.StatInfo, parsed: ParsedRolloutTail)] = [:]

    /// A3：rollout 尾部只作「回合是否仍打开」的证据，且必须宿主进程存活；无任何 mtime 时间窗。
    /// function_call / custom_tool_call 需与 *_output 按 call_id 配对，task_complete / turn_aborted 关闭回合。
    private func inspectRolloutTail(path: String, now: TimeInterval, hostAlive: Bool) -> RolloutTailStatus {
        guard !path.isEmpty, let st = FileLockProbe.statInfo(path) else {
            return RolloutTailStatus()
        }
        var parsed: ParsedRolloutTail
        Self.tailCacheLock.lock()
        let hit = Self.tailCache[path]
        Self.tailCacheLock.unlock()
        if let hit, hit.stat == st {
            parsed = hit.parsed
        } else {
            parsed = parseRolloutTail(path: path)
            Self.tailCacheLock.lock()
            if Self.tailCache.count > 600 { Self.tailCache.removeAll(keepingCapacity: true) }
            Self.tailCache[path] = (st, parsed)
            Self.tailCacheLock.unlock()
        }
        let open = parsed.openTurn || !parsed.openCalls.isEmpty || parsed.anonymousOpenCall
        return RolloutTailStatus(
            isRunning: hostAlive && open && !parsed.waiting,
            isWaitingUserInput: hostAlive && parsed.waiting,
            lastAgentMessage: parsed.lastAgentMessage,
            mtime: st.mtime
        )
    }

    private func parseRolloutTail(path: String) -> ParsedRolloutTail {
        var r = ParsedRolloutTail()
        guard let tail = FileLockProbe.readTail(path: path, maxBytes: 24_576) else { return r }
        for line in tail.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String,
                  let payload = obj["payload"] as? [String: Any],
                  let pType = payload["type"] as? String else {
                continue
            }
            if type == "event_msg" {
                switch pType {
                case "task_started", "turn_started":
                    r.openTurn = true
                    r.waiting = false
                case "exec_command_begin", "patch_apply_begin", "mcp_tool_call_begin", "web_search_begin":
                    r.openTurn = true
                    r.waiting = false
                case "request_user_input", "elicitation_request", "exec_approval_request", "apply_patch_approval_request":
                    r.waiting = true
                case "user_message":
                    r.waiting = false
                case "task_complete", "turn_aborted":
                    r.openTurn = false
                    r.waiting = false
                    r.openCalls.removeAll()
                    r.anonymousOpenCall = false
                    if let msg = payload["last_agent_message"] as? String, !msg.isEmpty {
                        r.lastAgentMessage = msg
                    }
                case "agent_message":
                    if let msg = payload["message"] as? String, !msg.isEmpty {
                        r.lastAgentMessage = msg
                    }
                default:
                    break
                }
            } else if type == "response_item" {
                switch pType {
                case "function_call", "custom_tool_call", "local_shell_call":
                    if let cid = payload["call_id"] as? String, !cid.isEmpty {
                        r.openCalls.insert(cid)
                    } else {
                        r.anonymousOpenCall = true
                    }
                case "function_call_output", "custom_tool_call_output", "local_shell_call_output":
                    if let cid = payload["call_id"] as? String, !cid.isEmpty {
                        r.openCalls.remove(cid)
                    } else {
                        r.anonymousOpenCall = false
                    }
                default:
                    break
                }
            }
        }
        return r
    }

    private func makeCodexDeepLink(threadId: String, hostId: String, isChatGPTCloud: Bool) -> String? {
        if isChatGPTCloud {
            return nil
        }
        if !hostId.isEmpty && hostId != "local" {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "&=+#:?")
            if let encoded = hostId.addingPercentEncoding(withAllowedCharacters: allowed) {
                return "codex://threads/\(threadId)?hostId=\(encoded)"
            }
        }
        return "codex://threads/\(threadId)"
    }

    // MARK: - 实时扫描 ChatGPT 桌面端侧边栏 AX 树（补齐云端流式对话「处理中 / 待处理」）

    private static func normalizeSidebarTitle(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "…", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func scanLiveSidebarStates() -> LiveSidebarScanResult {
        guard AXIsProcessTrusted() else { return LiveSidebarScanResult() }

        let now = Date().timeIntervalSince1970
        Self.liveCacheLock.lock()
        let activeTTL = Self.axObserverActive ? Self.observerSidebarCacheTTL : Self.fallbackSidebarCacheTTL
        if Self.cachedLiveSidebarAt > 0 && now - Self.cachedLiveSidebarAt <= activeTTL {
            let cached = Self.cachedLiveSidebarResult
            Self.liveCacheLock.unlock()
            return cached
        }
        Self.liveCacheLock.unlock()

        func storeCache(_ res: LiveSidebarScanResult) -> LiveSidebarScanResult {
            Self.liveCacheLock.lock()
            Self.cachedLiveSidebarResult = res
            Self.cachedLiveSidebarAt = Date().timeIntervalSince1970
            Self.liveCacheLock.unlock()
            return res
        }

        let currentPid = ProcessInfo.processInfo.processIdentifier
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.gpt.bundleIdentifier)
            .first(where: { $0.processIdentifier != currentPid && !$0.isTerminated }) else {
            return storeCache(LiveSidebarScanResult())
        }

        let appElem = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElem, 0.2)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else {
            return storeCache(LiveSidebarScanResult())
        }

        var winNormTitle: String? = nil
        var winTitleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(windows[0], kAXTitleAttribute as CFString, &winTitleRef) == .success,
           let rawWinTitle = winTitleRef as? String {
            let norm = Self.normalizeSidebarTitle(rawWinTitle)
            if !norm.isEmpty {
                winNormTitle = norm
            }
        }

        let navAttrs: [CFString] = [
            kAXSubroleAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]
        var sidebarRoots: [AXUIElement] = []
        for win in windows {
            var q: [AXUIElement] = [win]
            var head = 0
            var visited = 0
            while head < q.count && visited < 200 {
                let node = q[head]
                head += 1
                visited += 1
                let vals = copyMultiAX(node, navAttrs)
                let sub = vals[kAXSubroleAttribute as CFString] as? String ?? ""
                if sub == "AXLandmarkMain" { continue }
                if sub == "AXLandmarkComplementary" {
                    sidebarRoots.append(node)
                    break
                }
                if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                    q.append(contentsOf: children.prefix(120))
                }
            }
        }

        guard !sidebarRoots.isEmpty else {
            return storeCache(LiveSidebarScanResult(states: [:], activeWindowNormTitle: winNormTitle))
        }

        let ignoredTitles: Set<String> = [
            "置顶聊天", "隐藏侧边栏", "显示侧边栏", "返回", "前进", "添加新项目",
            "Pin chat", "Hide sidebar", "Show sidebar", "Back", "Forward", "Add project"
        ]
        let workingTokens = Self.sidebarWorkingTokens
        let waitingTokens = Self.sidebarWaitingTokens

        let scanAttrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]
        let childStatusAttrs: [CFString] = [
            kAXSubroleAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXValueAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]

        var result: [String: LiveSidebarStatus] = [:]
        var allVisibleNormTitles = Set<String>()
        var scanned = 0
        let buttonRole = kAXButtonRole as String

        for root in sidebarRoots {
            var queue: [AXUIElement] = [root]
            var head = 0
            while head < queue.count && scanned < 1800 {
                let node = queue[head]
                head += 1
                scanned += 1

                let vals = copyMultiAX(node, scanAttrs)
                let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
                if role == buttonRole {
                    let title = (vals[kAXTitleAttribute as CFString] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let desc = (vals[kAXDescriptionAttribute as CFString] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !title.isEmpty && !desc.isEmpty && !ignoredTitles.contains(title) && !ignoredTitles.contains(desc) {
                        let norm = Self.normalizeSidebarTitle(title)
                        if !norm.isEmpty {
                            allVisibleNormTitles.insert(norm)
                        }
                        var isWorking = false
                        var isWaiting = false
                        if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                            for child in children.prefix(10) {
                                let cv = copyMultiAX(child, childStatusAttrs)
                                let csub = cv[kAXSubroleAttribute as CFString] as? String ?? ""
                                if csub == "AXApplicationStatus" {
                                    let st = ((cv[kAXTitleAttribute as CFString] as? String)
                                        ?? (cv[kAXDescriptionAttribute as CFString] as? String)
                                        ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                    if workingTokens.contains(st) {
                                        isWorking = true
                                    }
                                }
                                if Self.matchesAnyToken(cv: cv, tokens: waitingTokens) {
                                    isWaiting = true
                                } else if let grandChildren = cv[kAXChildrenAttribute as CFString] as? [AXUIElement], !grandChildren.isEmpty {
                                    for gc in grandChildren.prefix(6) {
                                        let gcv = copyMultiAX(gc, [kAXTitleAttribute as CFString, kAXDescriptionAttribute as CFString, kAXValueAttribute as CFString])
                                        if Self.matchesAnyToken(cv: gcv, tokens: waitingTokens) {
                                            isWaiting = true
                                            break
                                        }
                                    }
                                }
                            }
                        }

                        if isWorking || isWaiting {
                            if !norm.isEmpty {
                                if var existing = result[norm] {
                                    existing.isWorking = existing.isWorking || isWorking
                                    existing.isWaitingInput = existing.isWaitingInput || isWaiting
                                    result[norm] = existing
                                } else {
                                    result[norm] = LiveSidebarStatus(
                                        rawTitle: title,
                                        isWorking: isWorking,
                                        isWaitingInput: isWaiting
                                    )
                                }
                            }
                        }
                    }
                    continue
                }

                if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                    queue.append(contentsOf: children.prefix(250))
                }
            }
        }

        return storeCache(
            LiveSidebarScanResult(
                states: result,
                allSidebarNormTitles: allVisibleNormTitles.isEmpty ? nil : allVisibleNormTitles,
                activeWindowNormTitle: winNormTitle
            )
        )
    }

    static let sidebarWorkingTokens: Set<String> = [
        "正在处理", "正在處理", "处理中", "處理中",
        "正在生成", "生成中", "思考中", "运行中", "運行中",
        "working", "in progress", "running", "thinking",
        "作業中", "작업 중"
    ]

    static let sidebarWaitingTokens: Set<String> = [
        "needs input", "needs user input", "needs approval",
        "waiting for input", "waiting for user input",
        "input needed", "approval needed",
        "需要用户输入", "需要输入", "等待用户输入", "等待输入", "待输入",
        "需要批准", "待批准", "需要审批", "待审批", "需要授权", "待授权",
        "需要用戶輸入", "需要輸入", "等待用戶輸入", "等待輸入", "待輸入",
        "需要批準", "待批準", "需要審批", "待審批", "需要授權", "待授權"
    ]

    static func matchesWaitingToken(_ raw: String) -> Bool {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !low.isEmpty && sidebarWaitingTokens.contains(low)
    }

    private static func matchesAnyToken(cv: [CFString: AnyObject], tokens: Set<String>) -> Bool {
        for key in [kAXTitleAttribute as CFString, kAXDescriptionAttribute as CFString, kAXValueAttribute as CFString] {
            if let raw = cv[key] as? String {
                let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !low.isEmpty && tokens.contains(low) {
                    return true
                }
            }
        }
        return false
    }

    private func copyMultiAX(_ element: AXUIElement, _ attrs: [CFString]) -> [CFString: AnyObject] {
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, attrs as CFArray, [], &valuesRef)
        guard err == .success, let arr = valuesRef as? [AnyObject], arr.count == attrs.count else {
            return [:]
        }
        var dict: [CFString: AnyObject] = [:]
        dict.reserveCapacity(attrs.count)
        let axErrorTypeId = AXValueGetTypeID()
        for i in 0..<attrs.count {
            let obj = arr[i]
            if CFGetTypeID(obj) == axErrorTypeId {
                let axVal = obj as! AXValue
                if AXValueGetType(axVal) == .axError {
                    continue
                }
            }
            dict[attrs[i]] = obj
        }
        return dict
    }
}
