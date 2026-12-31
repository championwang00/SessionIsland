import AppKit
import ApplicationServices
import Foundation

struct AntigravityProvider: Sendable {
    private let baseDir: String
    private let dbPath: String
    private let annotationsDir: String
    private let presenceDir: String
    private let brainDir: String
    private let enableLiveAX: Bool
    private let assumeHostAliveForTesting: Bool?

    private static let liveCacheLock = NSLock()
    private static var cachedWaitingPermissionIds: Set<String> = []
    private static var cachedWaitingCheckedAt: TimeInterval = 0
    private static let liveCacheTTL: TimeInterval = 6.0

    init(
        homeDirectory: String = NSHomeDirectory(),
        enableLiveAX: Bool = true,
        assumeHostAliveForTesting: Bool? = nil
    ) {
        self.baseDir = (homeDirectory as NSString).appendingPathComponent(".gemini/antigravity")
        self.dbPath = (baseDir as NSString).appendingPathComponent("conversation_summaries.db")
        self.annotationsDir = (baseDir as NSString).appendingPathComponent("annotations")
        self.presenceDir = (baseDir as NSString).appendingPathComponent("presence")
        self.brainDir = (baseDir as NSString).appendingPathComponent("brain")
        self.enableLiveAX = enableLiveAX
        self.assumeHostAliveForTesting = assumeHostAliveForTesting
    }

    var watchPaths: [String] {
        [dbPath, dbPath + "-wal", annotationsDir, presenceDir]
    }

    /// 返回 nil 表示数据库瞬时锁忙，外层沿用上一帧避免列表闪烁
    func collect(frontmostBundleId: String?, preferences: AppPreferences, includeIdleHistory: Bool) -> [SessionItem]? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }

        let subagentSQL = """
        SELECT conversation_id, parent_conversation_id
        FROM conversation_summaries
        WHERE killed = 0
          AND nesting_depth > 0
          AND (status IN ('CASCADE_RUN_STATUS_RUNNING', 'CASCADE_RUN_STATUS_BUSY', 'CASCADE_RUN_STATUS_CANCELING') OR not_fully_idle != 0);
        """
        var subagentCounts: [String: Int] = [:]
        var activeSubIdsByParent: [String: [String]] = [:]
        var parentBySubId: [String: String] = [:]
        if let subRows = SQLiteReader.queryOptional(path: dbPath, sql: subagentSQL) {
            for row in subRows {
                if let sid = row["conversation_id"]?.stringValue, !sid.isEmpty,
                   let pid = row["parent_conversation_id"]?.stringValue, !pid.isEmpty {
                    subagentCounts[pid, default: 0] += 1
                    activeSubIdsByParent[pid, default: []].append(sid)
                    parentBySubId[sid] = pid
                }
            }
        }

        let mainSQL = """
        SELECT conversation_id, title, preview, step_count, last_modified_time,
               workspace_uris, status, project_id, not_fully_idle, last_user_input_time
        FROM conversation_summaries
        WHERE killed = 0 AND nesting_depth = 0
        ORDER BY last_modified_time DESC
        LIMIT 500;
        """
        guard let rows = SQLiteReader.queryOptional(path: dbPath, sql: mainSQL) else {
            return nil
        }

        let waitingPermissionIds = enableLiveAX ? scanLivePermissionWindows(parentBySubId: parentBySubId) : []

        // R5：每轮只用 libproc 扫一次 Antigravity 进程（含 language_server）打开的 presence/*.lock，零锁竞争
        let openPresenceLocks = ProcessFDScanner.openFiles(
            bundleIdentifier: SessionProviderKind.antigravity.bundleIdentifier,
            fallbackAppPath: SessionProviderKind.antigravity.appPath,
            underDirectory: presenceDir,
            suffix: ".lock"
        )
        let presenceLockedIds = Set(openPresenceLocks.map {
            (($0 as NSString).lastPathComponent as NSString).deletingPathExtension
        })

        let receiptStore = ViewReceiptStore.shared
        let isClientFrontmost = (frontmostBundleId == SessionProviderKind.antigravity.bundleIdentifier)
        let hostAlive = isAntigravityHostAlive()
        let nowSec = Date().timeIntervalSince1970

        var results: [SessionItem] = []
        var idleKeptCount = 0

        for row in rows {
            guard let cid = row["conversation_id"]?.stringValue, !cid.isEmpty else { continue }

            let annotation = parseAnnotation(conversationId: cid)
            if annotation.archived { continue }

            let annTitle = annotation.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let dbTitle = row["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let preview = TextSanitizer.cleanPreview(row["preview"]?.stringValue)
            if annTitle.isEmpty && dbTitle.isEmpty && preview.isEmpty {
                continue
            }
            let title = !annTitle.isEmpty ? annTitle : (!dbTitle.isEmpty ? dbTitle : preview)

            let stepCount = row["step_count"]?.intValue
            let statusStr = row["status"]?.stringValue ?? ""
            let notFullyIdle = row["not_fully_idle"]?.boolValue ?? false
            let activeSubs = activeSubIdsByParent[cid] ?? []
            let subCount = subagentCounts[cid] ?? 0

            let lastModified = DateParser.parseTimestamp(row["last_modified_time"]?.stringValue) ?? Date(timeIntervalSince1970: 0)
            let lastUserInput = DateParser.parseTimestamp(row["last_user_input_time"]?.stringValue)
            let lastModifiedSec = lastModified.timeIntervalSince1970
            let lastUserInputSec = lastUserInput?.timeIntervalSince1970 ?? 0

            let transcriptInspect = inspectTranscriptState(
                conversationId: cid,
                lastUserInputSec: lastUserInputSec,
                hostAlive: hostAlive,
                nowSec: nowSec
            )
            let subTranscriptWaiting = activeSubs.contains(where: {
                inspectTranscriptState(conversationId: $0, lastUserInputSec: 0, hostAlive: hostAlive, nowSec: nowSec).pendingInteraction
            })

            let dbRunning = (
                statusStr == "CASCADE_RUN_STATUS_RUNNING"
                || statusStr == "CASCADE_RUN_STATUS_BUSY"
                || statusStr == "CASCADE_RUN_STATUS_CANCELING"
                || notFullyIdle
                || subCount > 0
            )
            let hasActiveBgTask = transcriptInspect.hasActiveBackgroundTask
            let rawRunning = dbRunning || hasActiveBgTask

            let workspacePath = parseFirstWorkspacePath(row["workspace_uris"]?.stringValue)
            let rawProjectId = row["project_id"]?.stringValue
            let projectId = (rawProjectId?.isEmpty == true || rawProjectId == "outside-of-project") ? nil : rawProjectId

            let isPresenceLocked = presenceLockedIds.contains(cid)

            let key = "antigravity:\(cid)"

            // 1. 进行中判定（含 3.5 秒瞬时防抖；结束后清理运行记录，不加本地死锁）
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

            // 2. 1:1 复刻 Antigravity main.js 的 Ao(a) 未读判定
            let lastModifiedWholeSec = Double(Int64(lastModifiedSec))
            let isUnreadInApp = annotation.markedAsUnread || (lastModifiedWholeSec > 0 && lastModifiedWholeSec > annotation.lastViewSeconds)
            let isUserActivelyViewing = isClientFrontmost && isPresenceLocked && !isUnreadInApp

            // 3. 双重检测「待授权 / 待处理」
            let isWaitingPermission = waitingPermissionIds.contains(cid)
                || activeSubs.contains(where: { waitingPermissionIds.contains($0) })
            // A8：不再要求 isUnreadInApp —— 用户看过但尚未回答的提问 / 计划审批仍是「待处理」，直到回答为止
            let hasTranscriptWaiting = transcriptInspect.pendingInteraction || subTranscriptWaiting
            let isWaitingInApp = isWaitingPermission || hasTranscriptWaiting

            // 全局铁律：.waitingInput 必须放在 .running 之前！
            let phase: SessionPhase
            if isWaitingInApp {
                phase = .waitingInput
            } else if effectiveRunning {
                phase = .running
            } else if isUnreadInApp {
                phase = .completedUnread
            } else if includeIdleHistory && idleKeptCount < 25 {
                idleKeptCount += 1
                phase = .idleRead
            } else {
                continue
            }

            var metaParts: [String] = []
            if let ws = workspacePath {
                metaParts.append(URL(fileURLWithPath: ws).lastPathComponent)
            }
            if let steps = stepCount, steps > 0 {
                metaParts.append("\(steps) 步")
            }
            if subCount > 0 {
                metaParts.append("\(subCount) 子代理")
            }
            if !preview.isEmpty && preview != title {
                metaParts.append(preview)
            }
            let subtitle = metaParts.joined(separator: " · ")

            let encodedProj = projectId?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            let filterURL = encodedProj.isEmpty
                ? "antigravity://open"
                : "antigravity://open?project=\(encodedProj)"

            let lastUsedSec = max(lastModifiedSec, annotation.lastViewSeconds, lastUserInputSec)

            var agReasons: [String] = []
            if isWaitingPermission { agReasons.append("AX permission card") }
            if hasTranscriptWaiting { agReasons.append("transcript/metadata pending") }
            if dbRunning { agReasons.append("db status=\(statusStr) nfi=\(notFullyIdle ? 1 : 0) subs=\(subCount)") }
            if hasActiveBgTask { agReasons.append("transcript active background task") }
            if !rawRunning && effectiveRunning { agReasons.append("running grace") }
            if isUnreadInApp { agReasons.append(annotation.markedAsUnread ? "marked_as_unread" : "lastModified>lastView") }

            results.append(
                SessionItem(
                    key: key,
                    rawId: cid,
                    provider: .antigravity,
                    title: title,
                    subtitle: subtitle.isEmpty ? "Anti-gravity 任务" : subtitle,
                    phase: phase,
                    updatedAt: lastModified,
                    lastUsedAt: Date(timeIntervalSince1970: lastUsedSec),
                    lastUserInputAt: lastUserInput,
                    workspacePath: workspacePath,
                    projectId: projectId,
                    hostId: nil,
                    stepCount: stepCount,
                    subagentCount: subCount,
                    isCurrentlyFocusedInClient: isUserActivelyViewing,
                    isAutomation: false,
                    isMarkedUnread: annotation.markedAsUnread,
                    deepLinkURL: nil,
                    filterPageURL: filterURL,
                    fallbackWebURL: nil,
                    explain: agReasons.isEmpty ? "db idle" : agReasons.joined(separator: "; ")
                )
            )
        }

        return results
    }

    /// 当 `includeIdleHistory == false` 时，为活跃子任务补齐处于空闲态的 Antigravity 父会话上下文节点
    func loadContextParentItems(forIds targetIds: Set<String>) -> [SessionItem] {
        guard !targetIds.isEmpty, FileManager.default.fileExists(atPath: dbPath) else { return [] }
        let safeIds = targetIds.filter {
            $0.range(of: #"^[A-Za-z0-9_-]{4,128}$"#, options: .regularExpression) != nil
        }
        guard !safeIds.isEmpty else { return [] }
        let inClause = safeIds.map { "'\($0)'" }.joined(separator: ",")
        let sql = """
        SELECT conversation_id, title, preview, step_count, last_modified_time,
               workspace_uris, project_id, last_user_input_time
        FROM conversation_summaries
        WHERE killed = 0 AND conversation_id IN (\(inClause));
        """
        var items: [SessionItem] = []
        for row in SQLiteReader.query(path: dbPath, sql: sql) {
            guard let cid = row["conversation_id"]?.stringValue, !cid.isEmpty else { continue }
            let annotation = parseAnnotation(conversationId: cid)
            if annotation.archived { continue }
            let annTitle = annotation.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let dbTitle = row["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let preview = TextSanitizer.cleanPreview(row["preview"]?.stringValue)
            let title = !annTitle.isEmpty ? annTitle : (!dbTitle.isEmpty ? dbTitle : (preview.isEmpty ? "Anti-gravity 任务" : preview))
            let workspacePath = parseFirstWorkspacePath(row["workspace_uris"]?.stringValue)
            let rawProjectId = row["project_id"]?.stringValue
            let projectId = (rawProjectId?.isEmpty == true || rawProjectId == "outside-of-project") ? nil : rawProjectId
            let lastModified = DateParser.parseTimestamp(row["last_modified_time"]?.stringValue) ?? Date()
            let lastUserInput = DateParser.parseTimestamp(row["last_user_input_time"]?.stringValue)
            let lastUsedSec = max(lastModified.timeIntervalSince1970, annotation.lastViewSeconds, lastUserInput?.timeIntervalSince1970 ?? 0)
            let encodedProj = projectId?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            let filterURL = encodedProj.isEmpty ? "antigravity://open" : "antigravity://open?project=\(encodedProj)"
            let wsName = workspacePath.map { URL(fileURLWithPath: $0).lastPathComponent }
            items.append(
                SessionItem(
                    key: "antigravity:\(cid)",
                    rawId: cid,
                    provider: .antigravity,
                    title: title,
                    subtitle: wsName ?? "Anti-gravity 任务",
                    phase: .idleRead,
                    updatedAt: lastModified,
                    lastUsedAt: Date(timeIntervalSince1970: lastUsedSec),
                    lastUserInputAt: lastUserInput,
                    workspacePath: workspacePath,
                    projectId: projectId,
                    hostId: nil,
                    stepCount: row["step_count"]?.intValue,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: false,
                    isAutomation: false,
                    isMarkedUnread: false,
                    deepLinkURL: nil,
                    filterPageURL: filterURL,
                    fallbackWebURL: nil,
                    explain: "context parent for active child"
                )
            )
        }
        return items
    }

    // MARK: - 实时窗口 AX 授权卡片检测（2.5s TTL 缓存，单窗最多扫 500 节点）

    private func scanLivePermissionWindows(parentBySubId: [String: String]) -> Set<String> {
        guard AXIsProcessTrusted() else { return [] }

        let now = Date().timeIntervalSince1970
        Self.liveCacheLock.lock()
        if Self.cachedWaitingCheckedAt > 0 && now - Self.cachedWaitingCheckedAt <= Self.liveCacheTTL {
            let cached = Self.cachedWaitingPermissionIds
            Self.liveCacheLock.unlock()
            return cached
        }
        Self.liveCacheLock.unlock()

        func storeCache(_ ids: Set<String>) -> Set<String> {
            Self.liveCacheLock.lock()
            Self.cachedWaitingPermissionIds = ids
            Self.cachedWaitingCheckedAt = Date().timeIntervalSince1970
            Self.liveCacheLock.unlock()
            return ids
        }

        let currentPid = ProcessInfo.processInfo.processIdentifier
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.antigravity.bundleIdentifier)
            .first(where: { $0.processIdentifier != currentPid && !$0.isTerminated }) else {
            return storeCache([])
        }

        let appElem = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElem, 0.2)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else {
            return storeCache([])
        }

        var waitingIds = Set<String>()

        for win in windows {
            var queue: [AXUIElement] = [win]
            var head = 0
            var visited = 0
            var activeCid: String?

            var hasExclusiveAuthBtn = false
            var hasAllowOrApproveBtn = false
            var hasRejectOrDenyBtn = false
            var hasCancelBtn = false

            while head < queue.count && visited < 260 {
                let node = queue[head]
                head += 1
                visited += 1

                let desc = axString(node, kAXDescriptionAttribute as CFString) ?? ""
                // 跳过中英文侧边栏、面包屑与内嵌网页 Cookie 同意框，避免误抓侧边栏 /c/<uuid> 或无关按钮
                if desc == "Sidebar" || desc == "边栏" || desc == "侧边栏" || desc == "面包屑导航" || desc == "Consent Manager" {
                    continue
                }

                let role = axString(node, kAXRoleAttribute as CFString) ?? ""
                if role == "AXWebArea" {
                    if let urlStr = axURLString(node) {
                        let lowerURL = urlStr.lowercased()
                        if activeCid == nil, let extracted = extractConversationId(from: urlStr) {
                            activeCid = extracted
                        }
                        // 跳过内嵌外部浏览器网页和 data:/about: 空白页，防止耗尽节点预算和跨进程 AX IPC
                        if lowerURL.hasPrefix("https://")
                            || lowerURL.hasPrefix("data:")
                            || lowerURL.hasPrefix("about:")
                            || (lowerURL.hasPrefix("http://") && !lowerURL.hasPrefix("http://127.0.0.1") && !lowerURL.hasPrefix("http://localhost")) {
                            continue
                        }
                    }
                } else if activeCid == nil && role == "AXLink" {
                    if let urlStr = axURLString(node), let extracted = extractConversationId(from: urlStr) {
                        activeCid = extracted
                    }
                }

                if role == (kAXButtonRole as String) {
                    let bTitle = (axString(node, kAXTitleAttribute as CFString) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let bDesc = desc.trimmingCharacters(in: .whitespacesAndNewlines)
                    let candidates = [bTitle, bDesc].filter { !$0.isEmpty }
                    for label in candidates {
                        let lower = label.lowercased()
                        if isExclusiveAuthButton(lower) {
                            hasExclusiveAuthBtn = true
                        }
                        if isAllowOrApproveButton(label: label, lower: lower) {
                            hasAllowOrApproveBtn = true
                        }
                        if isRejectOrDenyButton(label: label, lower: lower) {
                            hasRejectOrDenyBtn = true
                        }
                        if lower == "cancel" || label == "取消" {
                            hasCancelBtn = true
                        }
                    }
                }

                if let children = axChildren(node), !children.isEmpty {
                    queue.append(contentsOf: children.prefix(150))
                }
            }

            let windowHasAuthCard = hasExclusiveAuthBtn || (hasAllowOrApproveBtn && (hasRejectOrDenyBtn || hasCancelBtn))
            if windowHasAuthCard, let cid = activeCid {
                waitingIds.insert(cid)
                if let parentCid = parentBySubId[cid] {
                    waitingIds.insert(parentCid)
                }
            }
        }

        return storeCache(waitingIds)
    }

    private func extractConversationId(from urlStr: String) -> String? {
        guard let range = urlStr.range(of: "/c/") else { return nil }
        let after = urlStr[range.upperBound...]
        let idPart = after.split(whereSeparator: { $0 == "?" || $0 == "#" || $0 == "/" }).first
        guard let idStr = idPart, !idStr.isEmpty else { return nil }
        return String(idStr)
    }

    private func isExclusiveAuthButton(_ lower: String) -> Bool {
        lower == "always allow" || lower == "allow once" || lower == "run command"
            || lower.hasPrefix("always allow ") || lower.hasPrefix("allow once ")
    }

    private func isAllowOrApproveButton(label: String, lower: String) -> Bool {
        let exactLower: Set<String> = ["approve", "allow", "always allow", "allow once", "run", "accept", "run command"]
        if exactLower.contains(lower) { return true }
        return label == "允许" || label == "批准"
    }

    private func isRejectOrDenyButton(label: String, lower: String) -> Bool {
        let exactLower: Set<String> = ["reject", "deny", "decline"]
        if exactLower.contains(lower) { return true }
        return label == "拒绝"
    }

    private func axChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? [AXUIElement]
    }

    private func axString(_ element: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success else { return nil }
        return ref as? String
    }

    private func axURLString(_ element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &ref) == .success,
              let val = ref else {
            return nil
        }
        if let url = val as? URL { return url.absoluteString }
        return val as? String
    }

    private func isAntigravityHostAlive() -> Bool {
        if let override = assumeHostAliveForTesting { return override }
        let currentPid = ProcessInfo.processInfo.processIdentifier
        return !NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.antigravity.bundleIdentifier)
            .filter { $0.processIdentifier != currentPid && !$0.isTerminated }
            .isEmpty
    }

    private struct TranscriptTailParsed {
        var pendingInteraction: Bool = false
        var hasActiveBackgroundTask: Bool = false
    }

    private static let transcriptCacheLock = NSLock()
    private static var transcriptCache: [String: (stat: FileLockProbe.StatInfo, parsed: TranscriptTailParsed)] = [:]

    /// A8 + 后台异步任务运行检测：
    /// 1. 最后一次有意义的步骤是 ask_question / RequestFeedback 的 PLANNER_RESPONSE 且后续未回答 -> pendingInteraction
    /// 2. 发起了非守护后台任务（GENERIC + RUNNING + "Tool is running as a background task with task id: ..."），
    ///    且尚未收到该 taskId 的完成/唤醒/终止消息 -> 等待异步唤醒期间仍属「进行中」，绝不误判为 completedUnread 被一键已读隐藏。
    private func inspectTranscriptState(
        conversationId: String,
        lastUserInputSec: TimeInterval,
        hostAlive: Bool,
        nowSec: TimeInterval
    ) -> TranscriptTailParsed {
        let cidBrainDir = (brainDir as NSString).appendingPathComponent(conversationId)
        let transcriptPath = ((cidBrainDir as NSString)
            .appendingPathComponent(".system_generated/logs") as NSString)
            .appendingPathComponent("transcript.jsonl")

        var result = TranscriptTailParsed()
        if let st = FileLockProbe.statInfo(transcriptPath) {
            Self.transcriptCacheLock.lock()
            let hit = Self.transcriptCache[transcriptPath]
            Self.transcriptCacheLock.unlock()
            let parsed: TranscriptTailParsed
            if let hit, hit.stat == st {
                parsed = hit.parsed
            } else {
                parsed = parseTranscriptTail(path: transcriptPath)
                Self.transcriptCacheLock.lock()
                if Self.transcriptCache.count > 800 { Self.transcriptCache.removeAll(keepingCapacity: true) }
                Self.transcriptCache[transcriptPath] = (st, parsed)
                Self.transcriptCacheLock.unlock()
            }
            result.pendingInteraction = parsed.pendingInteraction
            let isFresh = (nowSec - st.mtime.timeIntervalSince1970) <= 3600
            result.hasActiveBackgroundTask = hostAlive && isFresh && parsed.hasActiveBackgroundTask
        }

        if !result.pendingInteraction {
            // 最新一份 *.metadata.json 声明 RequestFeedback 且晚于最后一次用户输入
            if let files = try? FileManager.default.contentsOfDirectory(atPath: cidBrainDir) {
                var newest: (path: String, stat: FileLockProbe.StatInfo)?
                for fn in files where fn.hasSuffix(".metadata.json") {
                    let metaPath = (cidBrainDir as NSString).appendingPathComponent(fn)
                    guard let st = FileLockProbe.statInfo(metaPath) else { continue }
                    if newest == nil || st.mtimeNs > newest!.stat.mtimeNs {
                        newest = (metaPath, st)
                    }
                }
                if let newest, newest.stat.mtime.timeIntervalSince1970 > lastUserInputSec,
                   let content = try? String(contentsOfFile: newest.path, encoding: .utf8),
                   content.range(of: #""[Rr]equestFeedback"\s*:\s*true"#, options: .regularExpression) != nil {
                    result.pendingInteraction = true
                }
            }
        }
        return result
    }

    private static let bgTaskMarker = "Tool is running as a background task with task id:"

    private func parseTranscriptTail(path: String) -> TranscriptTailParsed {
        guard let text = FileLockProbe.readTail(path: path, maxBytes: 32_768) else {
            return TranscriptTailParsed()
        }
        enum Pending { case none, ask, feedback }
        var pending = Pending.none
        var activeBgTaskIds = Set<String>()
        var lastCallHadDaemon = false

        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            let source = obj["source"] as? String ?? ""
            let type = obj["type"] as? String ?? ""
            let role = obj["role"] as? String ?? ""
            let status = obj["status"] as? String ?? ""
            let content = obj["content"] as? String ?? ""

            if source == "USER_EXPLICIT" || type == "USER_INPUT" || role == "user" {
                pending = .none
                continue
            }

            if type == "GENERIC" {
                if status == "RUNNING", let markerRange = content.range(of: Self.bgTaskMarker) {
                    if !lastCallHadDaemon {
                        let after = content[markerRange.upperBound...]
                            .trimmingCharacters(in: .whitespaces)
                        if let taskId = after.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).first,
                           !taskId.isEmpty {
                            activeBgTaskIds.insert(String(taskId))
                        }
                    }
                } else if !activeBgTaskIds.isEmpty, !content.isEmpty {
                    for tid in Array(activeBgTaskIds) where content.contains(tid) {
                        if content.contains("Killed task")
                            || content.contains("is not running")
                            || content.contains("Status: DONE")
                            || content.contains("Status: FAILED")
                            || content.contains("Status: KILLED")
                            || content.contains("Cancelled") {
                            activeBgTaskIds.remove(tid)
                        }
                    }
                }
                continue
            }

            if type == "SYSTEM_MESSAGE" {
                if !activeBgTaskIds.isEmpty, !content.isEmpty {
                    for tid in Array(activeBgTaskIds) where content.contains(tid) {
                        if !content.contains("is still running") {
                            activeBgTaskIds.remove(tid)
                        }
                    }
                }
                continue
            }

            guard type == "PLANNER_RESPONSE" || obj["tool_calls"] != nil else { continue }
            let calls = (obj["tool_calls"] as? [[String: Any]]) ?? []
            var triggered = Pending.none
            var hasDaemonCall = false

            for call in calls {
                let name = call["name"] as? String ?? ""
                let args = call["args"] as? [String: Any]
                if let isDaemonVal = args?["IsDaemon"] {
                    let s = String(describing: isDaemonVal).trimmingCharacters(in: CharacterSet(charactersIn: "\" ")).lowercased()
                    if s == "true" || s == "1" {
                        hasDaemonCall = true
                    }
                }
                if name == "manage_task", let args {
                    let act = String(describing: args["Action"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\" ")).lowercased()
                    if act == "kill", let rawTid = args["TaskId"] {
                        let tid = String(describing: rawTid).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                        activeBgTaskIds.remove(tid)
                    }
                }
                if name == "ask_question" {
                    triggered = .ask
                }
                if let metaStr = args?["ArtifactMetadata"] as? String,
                   metaStr.range(of: #""RequestFeedback"\s*:\s*true"#, options: .regularExpression) != nil {
                    triggered = .feedback
                }
            }
            lastCallHadDaemon = hasDaemonCall

            if triggered != .none {
                pending = triggered
            } else if pending == .ask {
                // ask_question 阻塞执行：之后出现任何模型回合 = 已得到回答
                pending = .none
            } else if pending == .feedback && !calls.isEmpty {
                // 计划审批后模型继续调用工具 = 未在等待；仅文字收尾（「请审阅」）不清除
                pending = .none
            }
        }
        return TranscriptTailParsed(
            pendingInteraction: pending != .none,
            hasActiveBackgroundTask: !activeBgTaskIds.isEmpty
        )
    }

    private struct AnnotationInfo {
        var title: String?
        var lastViewSeconds: TimeInterval = 0
        var archived: Bool = false
        var markedAsUnread: Bool = false
    }

    private static let annotationCache = StatFileCache<AnnotationInfo>(maxEntries: 800)

    private func parseAnnotation(conversationId: String) -> AnnotationInfo {
        let path = (annotationsDir as NSString).appendingPathComponent("\(conversationId).pbtxt")
        return Self.annotationCache.getOrParse(path: path) {
            guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
                return nil
            }

            var info = AnnotationInfo()

            if content.contains("archived:true") || content.contains("archived: true") {
                info.archived = true
            }
            if content.contains("marked_as_unread:true") || content.contains("marked_as_unread: true") {
                info.markedAsUnread = true
            }

            if let titleRange = content.range(of: #"title:\s*"([^"]*)""#, options: .regularExpression) {
                let matched = String(content[titleRange])
                if let firstQuote = matched.firstIndex(of: "\""),
                   let lastQuote = matched.lastIndex(of: "\""),
                   firstQuote < lastQuote {
                    let inner = String(matched[matched.index(after: firstQuote)..<lastQuote])
                    if !inner.isEmpty {
                        info.title = inner
                    }
                }
            }

            if let viewRange = content.range(
                of: #"last_user_view_time:\s*\{\s*seconds:\s*(\d+)(?:\s+nanos:\s*(\d+))?\s*\}"#,
                options: .regularExpression
            ) {
                let matched = String(content[viewRange])
                let numbers = matched
                    .components(separatedBy: CharacterSet.decimalDigits.inverted)
                    .filter { !$0.isEmpty }
                if let secStr = numbers.first, let sec = Double(secStr) {
                    var total = sec
                    if numbers.count >= 2, let nanos = Double(numbers[1]) {
                        total += nanos / 1_000_000_000.0
                    }
                    info.lastViewSeconds = total
                }
            }

            return info
        } ?? AnnotationInfo()
    }

    private func parseFirstWorkspacePath(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("["),
           let data = raw.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [String],
           let first = arr.first {
            return cleanFileURI(first)
        }
        let firstToken = raw.components(separatedBy: CharacterSet(charactersIn: ",\n ")).first { !$0.isEmpty }
        if let firstToken {
            return cleanFileURI(firstToken)
        }
        return nil
    }

    private func cleanFileURI(_ uri: String) -> String? {
        if uri.hasPrefix("file://"), let url = URL(string: uri) {
            return url.path
        }
        if uri.hasPrefix("/") {
            return uri
        }
        return nil
    }
}
