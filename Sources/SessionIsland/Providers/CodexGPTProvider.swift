import AppKit
import Foundation

struct CodexGPTProvider: Sendable {
    private let codexDir: String
    private let stateDBPath: String
    private let codexDBPath: String
    private let globalStateDBPath: String
    private let assumeHostAliveForTesting: Bool?

    init(homeDirectory: String = NSHomeDirectory(), assumeHostAliveForTesting: Bool? = nil) {
        self.codexDir = (homeDirectory as NSString).appendingPathComponent(".codex")
        self.stateDBPath = (codexDir as NSString).appendingPathComponent("state_5.sqlite")
        self.codexDBPath = (codexDir as NSString).appendingPathComponent("sqlite/codex.db")
        self.globalStateDBPath = (codexDir as NSString).appendingPathComponent(".codex-global-state.sqlite")
        self.assumeHostAliveForTesting = assumeHostAliveForTesting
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

        var mergedByKey: [String: SessionItem] = [:]
        var seenThreadIds = Set<String>()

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
            let provider: SessionProviderKind = .gpt
            let hostId = hostInfo?.hostId ?? "local"
            let key = "gpt:\(t.id)"

            let rolloutStatus = inspectRolloutTail(path: t.rolloutPath, now: now, hostAlive: hostAlive)
            let activeTurn = activeTurnIds.contains(t.id)
            let autoInfo = automationByThread[t.id]
            let inboxInfo = unreadInboxByThread[t.id]
            let cloudRunning = (hostInfo?.chatgptAsyncStatus ?? 0) != 0
            let autoRunning = autoInfo?.isRunning ?? false

            let rawRunning = activeTurn || cloudRunning || autoRunning || rolloutStatus.isRunning

            let updatedAt = max(t.updatedAt, rolloutStatus.mtime ?? t.updatedAt)
            let updatedSec = updatedAt.timeIntervalSince1970
            let activitySec = userActivityTimes[t.id] ?? 0

            let isElectronUnread = (hostInfo != nil) && electronUnreadIds.contains(t.id)
            let legacyUnread = hasElectronReadState ? false : t.hasUnreadReceipt
            let hasNativeUnread = legacyUnread
                || (inboxInfo != nil)
                || (autoInfo?.isUnread == true)
                || isElectronUnread
            let isWaitingInApp = rolloutStatus.isWaitingUserInput || pendingSuggestionIds.contains(t.id)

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

            let phase: SessionPhase
            if isWaitingInApp {
                phase = .waitingInput
            } else if effectiveRunning {
                phase = .running
            } else if hasNativeUnread {
                phase = .completedUnread
            } else if includeIdleHistory {
                phase = .idleRead
            } else {
                continue
            }

            let catalogTitle = hostInfo?.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawTitle = !catalogTitle.isEmpty ? catalogTitle : t.title
            let cleanTitle = TextSanitizer.cleanPreview(rawTitle, maxLength: 60)
            let title = cleanTitle.isEmpty ? "ChatGPT 会话 \(t.id.prefix(8))" : cleanTitle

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

            let deepLink = makeCodexDeepLink(threadId: t.id, hostId: hostId, isCloud: isCloud)
            let filterLink = (autoInfo != nil) ? "codex://automations" : (isCloud ? "https://chatgpt.com/codex" : "codex://launch")
            let lastUsedSec = max(updatedSec, activitySec)

            var codexReasons: [String] = []
            if rolloutStatus.isWaitingUserInput { codexReasons.append("rollout waiting") }
            if pendingSuggestionIds.contains(t.id) { codexReasons.append("pending suggestion") }
            if activeTurn { codexReasons.append("active_chat_turns") }
            if cloudRunning { codexReasons.append("chatgpt_async_status!=0") }
            if autoRunning { codexReasons.append("automation running") }
            if rolloutStatus.isRunning { codexReasons.append("rollout open turn") }
            if isElectronUnread { codexReasons.append("electron-thread-read-state-v1") }
            if legacyUnread { codexReasons.append("thread_read_receipts") }
            if inboxInfo != nil { codexReasons.append("unread inbox") }
            if autoInfo?.isUnread == true { codexReasons.append("automation unread") }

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
                fallbackWebURL: isCloud ? "https://chatgpt.com/c/\(t.id)" : nil,
                explain: codexReasons.isEmpty ? "idle" : codexReasons.joined(separator: "; ")
            )
        }

        for (threadId, entry) in catalogEntries where !seenThreadIds.contains(threadId) {
            if hiddenOrArchivedIds.contains(threadId) { continue }
            let isCloud = isCloudHost(entry)
            let provider: SessionProviderKind = .gpt
            let key = "gpt:\(threadId)"
            let updatedSec = entry.updatedAt.timeIntervalSince1970

            let activeTurn = activeTurnIds.contains(threadId)
            let autoInfo = automationByThread[threadId]
            let inboxInfo = unreadInboxByThread[threadId]
            let cloudRunning = (entry.chatgptAsyncStatus ?? 0) != 0
            let autoRunning = autoInfo?.isRunning ?? false
            let rawRunning = activeTurn || cloudRunning || autoRunning

            let activitySec = userActivityTimes[threadId] ?? 0
            let isElectronUnread = electronUnreadIds.contains(threadId)
            let hasNativeUnread = (inboxInfo != nil) || (autoInfo?.isUnread == true) || isElectronUnread
            let isWaitingInApp = pendingSuggestionIds.contains(threadId)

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

            let phase: SessionPhase
            if isWaitingInApp {
                phase = .waitingInput
            } else if effectiveRunning {
                phase = .running
            } else if hasNativeUnread {
                phase = .completedUnread
            } else if includeIdleHistory {
                phase = .idleRead
            } else {
                continue
            }

            let title = TextSanitizer.cleanPreview(entry.displayTitle, maxLength: 60)
            var metaParts: [String] = []
            if isCloud { metaParts.append("云端") }
            if let ws = entry.cwd, !ws.isEmpty {
                metaParts.append(URL(fileURLWithPath: ws).lastPathComponent)
            }
            if let summary = inboxInfo?.description ?? autoInfo?.summary {
                let s = TextSanitizer.cleanPreview(summary, maxLength: 80)
                if !s.isEmpty { metaParts.append(s) }
            }

            let deepLink = makeCodexDeepLink(threadId: threadId, hostId: entry.hostId, isCloud: isCloud)
            let filterLink = isCloud ? "https://chatgpt.com/codex" : "codex://launch"
            let lastUsedSec = max(updatedSec, activitySec)

            var catalogReasons: [String] = []
            if pendingSuggestionIds.contains(threadId) { catalogReasons.append("pending suggestion") }
            if activeTurn { catalogReasons.append("active_chat_turns") }
            if cloudRunning { catalogReasons.append("chatgpt_async_status=\(entry.chatgptAsyncStatus ?? 0)") }
            if autoRunning { catalogReasons.append("automation running") }
            if !rawRunning && effectiveRunning { catalogReasons.append("running grace") }
            if isElectronUnread { catalogReasons.append("electron-thread-read-state-v1") }
            if inboxInfo != nil { catalogReasons.append("unread inbox") }
            if autoInfo?.isUnread == true { catalogReasons.append("automation unread") }

            mergedByKey[key] = SessionItem(
                key: key,
                rawId: threadId,
                provider: provider,
                title: title.isEmpty ? (isCloud ? "GPT 云端任务 \(threadId.prefix(8))" : "GPT 会话 \(threadId.prefix(8))") : title,
                subtitle: metaParts.isEmpty ? provider.displayName : metaParts.joined(separator: " · "),
                phase: phase,
                updatedAt: entry.updatedAt,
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
                fallbackWebURL: isCloud ? "https://chatgpt.com/c/\(threadId)" : nil,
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

        let allValues = Array(mergedByKey.values)
        let actionable = allValues.filter { $0.phase.isActionable }
        let idle = allValues.filter { !$0.phase.isActionable }.sorted { $0.lastUsedAt > $1.lastUsedAt }.prefix(25)
        return actionable + idle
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

    private func makeCodexDeepLink(threadId: String, hostId: String, isCloud: Bool) -> String {
        let uuidPattern = #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#
        if threadId.range(of: uuidPattern, options: .regularExpression) != nil {
            return "codex://threads/\(threadId)"
        }
        if isCloud {
            return "https://chatgpt.com/c/\(threadId)"
        }
        return "codex://threads/\(threadId)"
    }
}
