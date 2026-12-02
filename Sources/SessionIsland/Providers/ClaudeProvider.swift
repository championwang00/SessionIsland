import AppKit
import ApplicationServices
import Foundation

struct ClaudeProvider {
    private let projectsDir: String
    private let claudeSessionsDir: String

    private static let liveCacheLock = NSLock()
    private static var cachedLiveSnapshot = LiveClaudeSnapshot()
    private static var cachedLiveAt: TimeInterval = 0
    private static let liveCacheTTL: TimeInterval = 3.0

    init(homeDirectory: String = NSHomeDirectory()) {
        self.projectsDir = (homeDirectory as NSString).appendingPathComponent(".claude/projects")
        self.claudeSessionsDir = (homeDirectory as NSString).appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
    }

    var watchPaths: [String] {
        var paths: [String] = [projectsDir]
        let fm = FileManager.default
        if fm.fileExists(atPath: claudeSessionsDir) {
            paths.append(claudeSessionsDir)
            if let subpaths = try? fm.subpathsOfDirectory(atPath: claudeSessionsDir) {
                for rel in subpaths {
                    let full = (claudeSessionsDir as NSString).appendingPathComponent(rel)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue {
                        paths.append(full)
                    }
                }
            }
        }
        return paths
    }

    func collect(frontmostBundleId: String?, preferences: AppPreferences, includeIdleHistory: Bool) -> [SessionItem]? {
        let fm = FileManager.default
        let hasSessionsDir = fm.fileExists(atPath: claudeSessionsDir)
        let hasProjectsDir = fm.fileExists(atPath: projectsDir)
        guard hasSessionsDir || hasProjectsDir else { return [] }

        let now = Date().timeIntervalSince1970
        let receiptStore = ViewReceiptStore.shared
        let isClientFrontmost = (frontmostBundleId == SessionProviderKind.claude.bundleIdentifier)
        let liveSnapshot = scanLiveClaudeWindow()

        struct JsonlFileEntry {
            let folder: String
            let fullPath: String
            let sessionId: String
            let mtimeSec: TimeInterval
        }

        // 先建一级 ~/.claude/projects/<folder>/<sessionId>.jsonl 索引（跳过 /subagents/ 等子目录）
        var jsonlBySessionId: [String: JsonlFileEntry] = [:]
        var allJsonlEntries: [JsonlFileEntry] = []
        if hasProjectsDir, let projFolders = try? fm.contentsOfDirectory(atPath: projectsDir) {
            for folder in projFolders {
                let folderPath = (projectsDir as NSString).appendingPathComponent(folder)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: folderPath, isDirectory: &isDir), isDir.boolValue,
                      let files = try? fm.contentsOfDirectory(atPath: folderPath) else {
                    continue
                }
                for fn in files where fn.hasSuffix(".jsonl") && !fn.hasPrefix(".") {
                    let fullPath = (folderPath as NSString).appendingPathComponent(fn)
                    if fullPath.contains("/subagents/") { continue }
                    guard let mtime = FileLockProbe.modificationDate(of: fullPath) else { continue }
                    let sessionId = String(fn.dropLast(6))
                    let entry = JsonlFileEntry(
                        folder: folder,
                        fullPath: fullPath,
                        sessionId: sessionId,
                        mtimeSec: mtime.timeIntervalSince1970
                    )
                    allJsonlEntries.append(entry)
                    if let existing = jsonlBySessionId[sessionId] {
                        if entry.mtimeSec > existing.mtimeSec {
                            jsonlBySessionId[sessionId] = entry
                        }
                    } else {
                        jsonlBySessionId[sessionId] = entry
                    }
                }
            }
        }

        var managedCliIds: Set<String> = []
        var matchedLiveTitles: Set<String> = []
        var results: [SessionItem] = []

        // 1. 主数据源：扫描 claude-code-sessions 下所有 local_*.json
        struct DesktopCandidate {
            let localSessionId: String
            let cliSessionId: String?
            let title: String?
            let cwd: String?
            let lastFocusedSec: TimeInterval
            let lastActivitySec: TimeInterval
            let lastTurnEdgeSec: TimeInterval
            let latestUserFrameSec: TimeInterval
            let turnOpenSec: TimeInterval
            let createdAtSec: TimeInterval
            let hasPendingPerms: Bool
            let hasAwaitingPerson: Bool
            let postSummary: [String: Any]?
            let sortRankSec: TimeInterval
        }

        var desktopCandidates: [DesktopCandidate] = []
        if hasSessionsDir, let subpaths = try? fm.subpathsOfDirectory(atPath: claudeSessionsDir) {
            for rel in subpaths {
                let fileName = (rel as NSString).lastPathComponent
                guard fileName.hasPrefix("local_") && fileName.hasSuffix(".json") else { continue }
                let fullPath = (claudeSessionsDir as NSString).appendingPathComponent(rel)
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: fullPath)),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }

                let cliSessionId = (json["cliSessionId"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .nilIfEmpty
                if let cliSessionId {
                    managedCliIds.insert(cliSessionId)
                }

                if (json["isArchived"] as? Bool) == true {
                    continue
                }

                let localSessionId = (json["sessionId"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .nilIfEmpty ?? String(fileName.dropLast(5))

                let lastFocusedSec = normalizeTimestampSeconds(json["lastFocusedAt"])
                let lastActivitySec = normalizeTimestampSeconds(json["lastActivityAt"])
                let lastTurnEdgeSec = normalizeTimestampSeconds(json["lastTurnEdgeAt"])
                let latestUserFrameSec = normalizeTimestampSeconds(json["latestUserFrameAt"])
                let turnOpenSec = normalizeTimestampSeconds(json["turnOpenAt"])
                let createdAtSec = normalizeTimestampSeconds(json["createdAt"])

                if lastActivitySec <= 0 && latestUserFrameSec <= 0 && turnOpenSec <= 0 {
                    continue
                }

                let title = (json["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                let cwd = (json["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    ?? (json["originCwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

                let hasPendingPerms = ((json["pendingToolPermissions"] as? [Any])?.isEmpty == false)
                let hasAwaitingPerson = (json["interruptedAwaitingPerson"] != nil && !(json["interruptedAwaitingPerson"] is NSNull))
                let postSummary = json["postTurnSummary"] as? [String: Any]
                let cliMtime = cliSessionId.flatMap { jsonlBySessionId[$0]?.mtimeSec } ?? 0
                let sortRankSec = max(turnOpenSec, max(lastActivitySec, max(latestUserFrameSec, cliMtime)))

                desktopCandidates.append(
                    DesktopCandidate(
                        localSessionId: localSessionId,
                        cliSessionId: cliSessionId,
                        title: title,
                        cwd: cwd,
                        lastFocusedSec: lastFocusedSec,
                        lastActivitySec: lastActivitySec,
                        lastTurnEdgeSec: lastTurnEdgeSec,
                        latestUserFrameSec: latestUserFrameSec,
                        turnOpenSec: turnOpenSec,
                        createdAtSec: createdAtSec,
                        hasPendingPerms: hasPendingPerms,
                        hasAwaitingPerson: hasAwaitingPerson,
                        postSummary: postSummary,
                        sortRankSec: sortRankSec
                    )
                )
            }
        }

        desktopCandidates.sort { $0.sortRankSec > $1.sortRankSec }
        let openTurnCount = desktopCandidates.filter { $0.turnOpenSec > 0 }.count

        for (index, cand) in desktopCandidates.enumerated() {
            let statusCategory = cand.postSummary?["status_category"] as? String ?? ""
            let statusDetail = (cand.postSummary?["status_detail"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let needsAction = (cand.postSummary?["needs_action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hasTurnOpen = cand.turnOpenSec > 0

            let mayBeActiveOrRecent = (index < 50)
                || hasTurnOpen
                || (now - cand.sortRankSec <= 86400)
                || cand.hasPendingPerms
                || cand.hasAwaitingPerson
                || (cand.lastActivitySec > cand.lastFocusedSec + 1.0)
                || (cand.lastTurnEdgeSec > 0 && cand.lastActivitySec >= cand.lastTurnEdgeSec && cand.postSummary == nil)

            let tail: TailInfo
            if mayBeActiveOrRecent,
               let cliId = cand.cliSessionId,
               let jsonlEntry = jsonlBySessionId[cliId],
               let parsedTail = readTailAndParse(path: jsonlEntry.fullPath, maxBytes: 65_536) {
                tail = parsedTail
            } else {
                tail = TailInfo()
            }

            let workspacePath = cand.cwd ?? tail.cwd
            let wsName = workspacePath.flatMap { path -> String? in
                let name = URL(fileURLWithPath: path).lastPathComponent
                return name.isEmpty ? nil : name
            }
            let rawTitle = cand.title ?? tail.title ?? wsName ?? "Claude 会话"
            let normTitle = normalizeTitleForMatch(rawTitle)

            var liveSidebar = liveSnapshot.sidebarByTitle[normTitle]
            if liveSidebar != nil {
                matchedLiveTitles.insert(normTitle)
            } else if let candTitle = cand.title {
                let candNorm = normalizeTitleForMatch(candTitle)
                if let matched = liveSnapshot.sidebarByTitle[candNorm] {
                    liveSidebar = matched
                    matchedLiveTitles.insert(candNorm)
                }
            }

            var liveWindowAuthWaiting = false
            if liveSnapshot.mainPaneHasAuthButtons {
                if let activeNorm = liveSnapshot.activeMainTitleNorm, !activeNorm.isEmpty,
                   (normTitle == activeNorm || normTitle.contains(activeNorm) || activeNorm.contains(normTitle)) {
                    liveWindowAuthWaiting = true
                } else if liveSnapshot.activeMainTitleNorm == nil && hasTurnOpen && openTurnCount == 1 {
                    liveWindowAuthWaiting = true
                }
            }

            let effectiveActivitySec = max(cand.turnOpenSec, max(cand.lastActivitySec, tail.lastEventSec))
            let rawRunning = !cand.hasPendingPerms && !cand.hasAwaitingPerson && (
                hasTurnOpen
                    || (liveSidebar?.isRunning == true)
                    || (tail.isRunning && (now - effectiveActivitySec <= 300))
                    || (cand.lastTurnEdgeSec > 0
                        && cand.lastActivitySec >= cand.lastTurnEdgeSec
                        && cand.postSummary == nil
                        && (now - cand.lastActivitySec <= 180))
            )

            let key = "claude:\(cand.localSessionId)"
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

            let completedEdgeSec = cand.lastTurnEdgeSec > 0 ? cand.lastTurnEdgeSec : effectiveActivitySec
            let justSentWithUnfocusedInit = (cand.lastFocusedSec <= 0
                && cand.latestUserFrameSec > 0
                && cand.latestUserFrameSec >= completedEdgeSec - 2.0)
            let diskUnreadInApp = !hasTurnOpen
                && !justSentWithUnfocusedInit
                && completedEdgeSec > cand.lastFocusedSec + 1.0
                && completedEdgeSec > cand.latestUserFrameSec
            let isUnreadInApp = diskUnreadInApp || (!hasTurnOpen && (liveSidebar?.isUnread == true))

            let isWaitingInApp = cand.hasPendingPerms
                || cand.hasAwaitingPerson
                || (liveSidebar?.isWaiting == true)
                || liveWindowAuthWaiting
                || (isUnreadInApp && (statusCategory == "blocked" || !needsAction.isEmpty))

            // 全局铁律：.waitingInput 必须放在 .running 之前！
            let phase: SessionPhase
            if isWaitingInApp {
                phase = .waitingInput
            } else if effectiveRunning {
                phase = .running
            } else if isUnreadInApp {
                phase = .completedUnread
            } else if includeIdleHistory {
                phase = .idleRead
            } else {
                continue
            }

            let detailPreview: String?
            if !needsAction.isEmpty {
                detailPreview = TextSanitizer.cleanPreview(needsAction, maxLength: 85)
            } else if !statusDetail.isEmpty {
                detailPreview = TextSanitizer.cleanPreview(statusDetail, maxLength: 85)
            } else {
                detailPreview = tail.preview
            }
            let subtitleParts = [wsName, detailPreview].compactMap { $0 }.filter { !$0.isEmpty }

            let updatedSec = effectiveActivitySec > 0
                ? effectiveActivitySec
                : max(cand.latestUserFrameSec, cand.createdAtSec)
            let lastUsedSec = max(updatedSec, max(cand.lastFocusedSec, cand.createdAtSec))
            let lastUserInputDate = cand.latestUserFrameSec > 0
                ? Date(timeIntervalSince1970: cand.latestUserFrameSec)
                : nil
            let isFocusedNow = isClientFrontmost && !isUnreadInApp && cand.lastFocusedSec > 0

            results.append(
                SessionItem(
                    key: key,
                    rawId: cand.localSessionId,
                    provider: .claude,
                    title: TextSanitizer.cleanPreview(rawTitle, maxLength: 60),
                    subtitle: subtitleParts.joined(separator: " · "),
                    phase: phase,
                    updatedAt: Date(timeIntervalSince1970: updatedSec),
                    lastUsedAt: Date(timeIntervalSince1970: lastUsedSec),
                    lastUserInputAt: lastUserInputDate,
                    workspacePath: workspacePath,
                    projectId: nil,
                    hostId: nil,
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: isFocusedNow,
                    isAutomation: false,
                    isMarkedUnread: isUnreadInApp,
                    deepLinkURL: "claude://code/continue?session=\(cand.localSessionId)&source=spotlight",
                    filterPageURL: "claude://code/needs-input?source=desktop_action",
                    fallbackWebURL: nil
                )
            )
        }

        // 1b. 侧边栏补充远端/Web 活跃或未读会话（如未落盘到 local_*.json 的远端会话）
        let nowDate = Date()
        for (normTitle, entry) in liveSnapshot.sidebarByTitle where !matchedLiveTitles.contains(normTitle) {
            let isAuthOnThis = liveSnapshot.mainPaneHasAuthButtons
                && (liveSnapshot.activeMainTitleNorm.map { normTitle == $0 || normTitle.contains($0) || $0.contains(normTitle) } ?? false)
            let isWaiting = entry.isWaiting || isAuthOnThis
            let isRunning = entry.isRunning
            let isUnread = entry.isUnread
            guard isWaiting || isRunning || isUnread else { continue }

            let key = "claude:sidebar:\(normTitle)"
            let effectiveRunning: Bool
            if isRunning {
                receiptStore.recordRunningNow(key: key)
                effectiveRunning = true
            } else if receiptStore.isWithinRunningGracePeriod(key: key, graceSeconds: 3.5) {
                effectiveRunning = true
            } else {
                receiptStore.clearRunning(key: key)
                effectiveRunning = false
            }

            let phase: SessionPhase
            if isWaiting {
                phase = .waitingInput
            } else if effectiveRunning {
                phase = .running
            } else {
                phase = .completedUnread
            }

            let subText: String
            if isWaiting {
                subText = "Claude Desktop · 等待处理"
            } else if effectiveRunning {
                subText = "Claude Desktop · 运行中"
            } else {
                subText = "Claude Desktop · 未读回复"
            }

            results.append(
                SessionItem(
                    key: key,
                    rawId: "sidebar:\(normTitle)",
                    provider: .claude,
                    title: TextSanitizer.cleanPreview(entry.pureTitle, maxLength: 60),
                    subtitle: subText,
                    phase: phase,
                    updatedAt: nowDate,
                    lastUsedAt: nowDate,
                    lastUserInputAt: nil,
                    workspacePath: nil,
                    projectId: nil,
                    hostId: nil,
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: isClientFrontmost,
                    isAutomation: false,
                    isMarkedUnread: isUnread,
                    deepLinkURL: nil,
                    filterPageURL: "claude://code/needs-input?source=desktop_action",
                    fallbackWebURL: nil
                )
            )
        }

        // 2. 补充数据源：仅未在 managedCliIds 中且不含 /subagents/ 的纯终端 CLI .jsonl
        let unmanagedCandidates = allJsonlEntries
            .filter { !managedCliIds.contains($0.sessionId) }
            .sorted { $0.mtimeSec > $1.mtimeSec }

        for (index, cand) in unmanagedCandidates.enumerated() {
            guard index < 30 else { break }
            guard let tail = readTailAndParse(path: cand.fullPath, maxBytes: 65_536) else { continue }
            // 严禁用可能被 cost-state 心跳污染的文件 mtime 充当活动时间
            guard tail.lastEventSec > 0 else { continue }

            let eventAge = now - tail.lastEventSec
            if !includeIdleHistory && eventAge > max(7200, preferences.lookbackSeconds) {
                continue
            }

            let key = "claude:\(cand.sessionId)"
            let rawRunning = tail.isRunning && eventAge <= 120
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

            let localAck = receiptStore.localAckTime(for: key)
            let baseline = receiptStore.registerBaselineIfNeeded(
                key: key,
                updatedAt: tail.lastEventSec,
                autoAckIfOlderThan: 3600
            )
            let effectiveAck = max(localAck, baseline)

            let phase: SessionPhase
            if effectiveRunning {
                phase = .running
            } else if eventAge <= 3600 && tail.hasAssistantReply && tail.lastEventSec > effectiveAck + 1.5 {
                phase = .completedUnread
            } else if includeIdleHistory {
                phase = .idleRead
            } else {
                continue
            }

            let workspaceGuess = tail.cwd ?? decodeClaudeProjectFolder(cand.folder)
            let wsName = URL(fileURLWithPath: workspaceGuess).lastPathComponent
            let title = tail.title ?? (wsName.isEmpty ? "Claude 会话" : wsName)
            let subtitleParts = [wsName, tail.preview].compactMap { $0 }.filter { !$0.isEmpty }
            let eventDate = Date(timeIntervalSince1970: tail.lastEventSec)

            results.append(
                SessionItem(
                    key: key,
                    rawId: cand.sessionId,
                    provider: .claude,
                    title: TextSanitizer.cleanPreview(title, maxLength: 60),
                    subtitle: subtitleParts.joined(separator: " · "),
                    phase: phase,
                    updatedAt: eventDate,
                    lastUsedAt: eventDate,
                    lastUserInputAt: nil,
                    workspacePath: workspaceGuess,
                    projectId: nil,
                    hostId: nil,
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: false,
                    isAutomation: false,
                    isMarkedUnread: false,
                    deepLinkURL: nil,
                    filterPageURL: nil,
                    fallbackWebURL: nil
                )
            )
        }

        let actionable = results.filter { $0.phase.isActionable }
        let idle = results.filter { !$0.phase.isActionable }
            .sorted { $0.lastUsedAt > $1.lastUsedAt }
            .prefix(20)
        return actionable + idle
    }

    // MARK: - 实时 Claude.app 侧边栏 AXLink 与命令授权按钮检测（3.0s TTL 缓存，单次最多扫 450 节点）

    private struct LiveSidebarEntry {
        let pureTitle: String
        var isWaiting = false
        var isRunning = false
        var isUnread = false
    }

    private struct LiveClaudeSnapshot {
        var sidebarByTitle: [String: LiveSidebarEntry] = [:]
        var mainPaneHasAuthButtons = false
        var activeMainTitleNorm: String?
    }

    private func scanLiveClaudeWindow() -> LiveClaudeSnapshot {
        guard AXIsProcessTrusted() else { return LiveClaudeSnapshot() }

        let now = Date().timeIntervalSince1970
        Self.liveCacheLock.lock()
        if Self.cachedLiveAt > 0 && now - Self.cachedLiveAt <= Self.liveCacheTTL {
            let cached = Self.cachedLiveSnapshot
            Self.liveCacheLock.unlock()
            return cached
        }
        Self.liveCacheLock.unlock()

        func storeCache(_ snap: LiveClaudeSnapshot) -> LiveClaudeSnapshot {
            Self.liveCacheLock.lock()
            Self.cachedLiveSnapshot = snap
            Self.cachedLiveAt = Date().timeIntervalSince1970
            Self.liveCacheLock.unlock()
            return snap
        }

        let currentPid = ProcessInfo.processInfo.processIdentifier
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.claude.bundleIdentifier)
            .first(where: { $0.processIdentifier != currentPid && !$0.isTerminated }) else {
            return storeCache(LiveClaudeSnapshot())
        }

        let appElem = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else {
            return storeCache(LiveClaudeSnapshot())
        }

        var snapshot = LiveClaudeSnapshot()
        var remainingBudget = 450

        let waitingSuffixes = [
            "需要您的输入", "需要输入", "等待批准", "等待授权", "请求权限",
            "Needs your input", "Needs input", "Waiting for you", "Approval required"
        ]
        let runningSuffixes = ["运行中", "思考中", "Running", "Thinking"]
        let unreadSuffixes = ["未读回复", "未读", "Unread reply", "Unread"]

        for win in windows {
            if remainingBudget <= 0 { break }

            // 先轻量定位 WebArea / 侧边栏 / 主窗格容器（约 60 节点内即可命中最顶层）
            var sidebarRoot: AXUIElement?
            var mainRoot: AXUIElement?
            var initQueue: [AXUIElement] = [win]
            var initBudget = min(80, remainingBudget)
            while !initQueue.isEmpty && initBudget > 0 {
                let node = initQueue.removeFirst()
                initBudget -= 1
                remainingBudget -= 1

                let role = axString(node, kAXRoleAttribute as CFString) ?? ""
                let subrole = axString(node, kAXSubroleAttribute as CFString) ?? ""
                let title = axString(node, kAXTitleAttribute as CFString) ?? ""
                let desc = axString(node, kAXDescriptionAttribute as CFString) ?? ""

                if role == "AXWebArea", snapshot.activeMainTitleNorm == nil, !title.isEmpty {
                    let cleaned = cleanClaudeWindowTitle(title)
                    if !cleaned.isEmpty {
                        snapshot.activeMainTitleNorm = normalizeTitleForMatch(cleaned)
                    }
                }
                if sidebarRoot == nil && (subrole == "AXLandmarkComplementary" || title == "侧边栏" || desc == "侧边栏" || desc == "Sidebar") {
                    sidebarRoot = node
                    continue
                }
                if mainRoot == nil && (subrole == "AXLandmarkMain" || title == "主窗格" || desc == "主窗格") {
                    mainRoot = node
                    continue
                }
                if let children = axChildren(node), !children.isEmpty {
                    initQueue.append(contentsOf: children.prefix(80))
                }
            }

            // 1. 扫描侧边栏 AXLink（不展开 AXLink/AXButton 内部文字节点以节省预算，覆盖全量侧边栏）
            let sidebarStart = sidebarRoot ?? win
            var sbQueue: [AXUIElement] = [sidebarStart]
            var sbBudget = min(mainRoot != nil ? 300 : remainingBudget, remainingBudget)
            while !sbQueue.isEmpty && sbBudget > 0 {
                let node = sbQueue.removeFirst()
                sbBudget -= 1
                remainingBudget -= 1

                let role = axString(node, kAXRoleAttribute as CFString) ?? ""
                if role == "AXLink" {
                    let rawTitle = (axString(node, kAXTitleAttribute as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
                        ?? (axString(node, kAXDescriptionAttribute as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
                        ?? ""
                    if !rawTitle.isEmpty {
                        let parsed = parseClaudeSidebarLinkTitle(
                            rawTitle,
                            waitingSuffixes: waitingSuffixes,
                            runningSuffixes: runningSuffixes,
                            unreadSuffixes: unreadSuffixes
                        )
                        if !parsed.pureTitle.isEmpty {
                            let norm = normalizeTitleForMatch(parsed.pureTitle)
                            if var existing = snapshot.sidebarByTitle[norm] {
                                existing.isWaiting = existing.isWaiting || parsed.isWaiting
                                existing.isRunning = existing.isRunning || parsed.isRunning
                                existing.isUnread = existing.isUnread || parsed.isUnread
                                snapshot.sidebarByTitle[norm] = existing
                            } else {
                                snapshot.sidebarByTitle[norm] = parsed
                            }
                        }
                    }
                    continue
                }
                if role == (kAXButtonRole as String) {
                    continue
                }

                if let children = axChildren(node), !children.isEmpty {
                    sbQueue.append(contentsOf: children.prefix(160))
                }
            }

            // 2. 扫描主窗格授权弹窗按钮与标题
            if let mainStart = mainRoot, remainingBudget > 0 {
                var mainQueue: [AXUIElement] = [mainStart]
                var hasAllowBtn = false
                var hasDenyBtn = false

                while !mainQueue.isEmpty && remainingBudget > 0 {
                    let node = mainQueue.removeFirst()
                    remainingBudget -= 1

                    let role = axString(node, kAXRoleAttribute as CFString) ?? ""
                    if role == "AXHeading", snapshot.activeMainTitleNorm == nil {
                        let headingText = (axString(node, kAXTitleAttribute as CFString) ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !headingText.isEmpty && !headingText.hasPrefix("您说：") && !headingText.hasPrefix("Claude ") {
                            snapshot.activeMainTitleNorm = normalizeTitleForMatch(headingText)
                        }
                        continue
                    } else if role == (kAXButtonRole as String) {
                        let bTitle = (axString(node, kAXTitleAttribute as CFString) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let bDesc = (axString(node, kAXDescriptionAttribute as CFString) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let combined = (bTitle + " " + bDesc).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !combined.isEmpty {
                            if matchesClaudeAuthAllow(combined) {
                                hasAllowBtn = true
                            }
                            if matchesClaudeAuthDeny(combined) {
                                hasDenyBtn = true
                            }
                        }
                        continue
                    } else if role == "AXLink" {
                        continue
                    }

                    if let children = axChildren(node), !children.isEmpty {
                        mainQueue.append(contentsOf: children.prefix(80))
                    }
                }

                if hasAllowBtn && hasDenyBtn {
                    snapshot.mainPaneHasAuthButtons = true
                }
            }
        }

        return storeCache(snapshot)
    }

    private func parseClaudeSidebarLinkTitle(
        _ raw: String,
        waitingSuffixes: [String],
        runningSuffixes: [String],
        unreadSuffixes: [String]
    ) -> LiveSidebarEntry {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var isWaiting = false
        var isRunning = false
        var isUnread = false

        var stripped = true
        while stripped {
            stripped = false
            for suffix in waitingSuffixes {
                if let next = stripStatusSuffix(text, suffix: suffix) {
                    text = next
                    isWaiting = true
                    stripped = true
                    break
                }
            }
            if stripped { continue }
            for suffix in runningSuffixes {
                if let next = stripStatusSuffix(text, suffix: suffix) {
                    text = next
                    isRunning = true
                    stripped = true
                    break
                }
            }
            if stripped { continue }
            for suffix in unreadSuffixes {
                if let next = stripStatusSuffix(text, suffix: suffix) {
                    text = next
                    isUnread = true
                    stripped = true
                    break
                }
            }
        }

        return LiveSidebarEntry(
            pureTitle: text,
            isWaiting: isWaiting,
            isRunning: isRunning,
            isUnread: isUnread
        )
    }

    private func stripStatusSuffix(_ text: String, suffix: String) -> String? {
        guard text.count > suffix.count else { return nil }
        let lowerText = text.lowercased()
        let lowerSuffix = suffix.lowercased()
        guard lowerText.hasSuffix(lowerSuffix) else { return nil }
        let prefixEnd = text.index(text.endIndex, offsetBy: -suffix.count)
        let prevChar = text[text.index(before: prefixEnd)]
        // 要求后缀前是分隔符（空格/·/逗号/括号）避免截断正文词语
        guard prevChar.isWhitespace || prevChar == "·" || prevChar == "," || prevChar == "，" else {
            return nil
        }
        return String(text[..<prefixEnd])
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·,，")))
    }

    private func matchesClaudeAuthAllow(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("allow") || lower.contains("approve")
            || text.contains("允许") || text.contains("批准")
    }

    private func matchesClaudeAuthDeny(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("deny") || lower.contains("reject") || text.contains("拒绝")
    }

    private func cleanClaudeWindowTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" - Claude Code", " - Claude"] {
            if s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    private func normalizeTitleForMatch(_ raw: String) -> String {
        raw.lowercased()
            .replacingOccurrences(of: "…", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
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

    // MARK: - JSONL Tail 解析

    private struct TailInfo {
        var isRunning = false
        var hasAssistantReply = false
        var title: String?
        var preview: String?
        var cwd: String?
        var lastEventSec: TimeInterval = 0
    }

    private func readTailAndParse(path: String, maxBytes: Int = 65_536) -> TailInfo? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        let text: String
        let wasTruncated: Bool
        do {
            let fileSize = try handle.seekToEnd()
            wasTruncated = fileSize > UInt64(maxBytes)
            let offset = wasTruncated ? fileSize - UInt64(maxBytes) : 0
            try handle.seek(toOffset: offset)
            let data = handle.readDataToEndOfFile()
            text = String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }

        var body = text[...]
        if wasTruncated {
            if let firstNewline = body.firstIndex(of: "\n") {
                body = body[body.index(after: firstNewline)...]
            } else {
                return TailInfo()
            }
        }

        var info = TailInfo()
        for line in body.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if let cwd = obj["cwd"] as? String, !cwd.isEmpty {
                info.cwd = cwd
            }

            let type = obj["type"] as? String ?? ""
            if type == "user" {
                let msg = extractText(from: obj["message"])
                if let msg, msg.contains("[Request interrupted by user]") {
                    info.isRunning = false
                } else {
                    info.isRunning = true
                    info.hasAssistantReply = false
                    if info.title == nil, let msg {
                        let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            info.title = trimmed
                        }
                    }
                }
                if let ts = DateParser.parseTimestamp(obj["timestamp"] as? String)?.timeIntervalSince1970,
                   ts > info.lastEventSec {
                    info.lastEventSec = ts
                }
            } else if type == "api-request" {
                info.isRunning = true
                if let ts = DateParser.parseTimestamp(obj["timestamp"] as? String)?.timeIntervalSince1970,
                   ts > info.lastEventSec {
                    info.lastEventSec = ts
                }
            } else if type == "assistant" {
                info.hasAssistantReply = true
                let stopReason = (obj["message"] as? [String: Any])?["stop_reason"] as? String
                if stopReason == "tool_use" || stopReason == nil {
                    info.isRunning = true
                } else {
                    info.isRunning = false
                }
                if let msg = extractText(from: obj["message"]) {
                    let cleaned = TextSanitizer.cleanPreview(msg, maxLength: 85)
                    if !cleaned.isEmpty {
                        info.preview = cleaned
                    }
                }
                if let ts = DateParser.parseTimestamp(obj["timestamp"] as? String)?.timeIntervalSince1970,
                   ts > info.lastEventSec {
                    info.lastEventSec = ts
                }
            } else if type == "system" {
                if (obj["subtype"] as? String) == "turn_duration" {
                    info.isRunning = false
                }
                if let ts = DateParser.parseTimestamp(obj["timestamp"] as? String)?.timeIntervalSince1970,
                   ts > info.lastEventSec {
                    info.lastEventSec = ts
                }
            }
        }
        return info
    }

    private func extractText(from messageObj: Any?) -> String? {
        guard let msg = messageObj as? [String: Any] else { return nil }
        if let str = msg["content"] as? String, !str.isEmpty {
            return str
        }
        if let arr = msg["content"] as? [[String: Any]] {
            for block in arr {
                if (block["type"] as? String) == "text", let text = block["text"] as? String, !text.isEmpty {
                    return text
                }
            }
        }
        return nil
    }

    private func normalizeTimestampSeconds(_ value: Any?) -> TimeInterval {
        if value == nil || value is NSNull || value is Bool {
            return 0
        }
        let raw: Double
        if let num = value as? NSNumber {
            raw = num.doubleValue
        } else if let d = value as? Double {
            raw = d
        } else if let i = value as? Int {
            raw = Double(i)
        } else if let s = value as? String, let d = Double(s) {
            raw = d
        } else {
            return 0
        }
        guard raw > 0 else { return 0 }
        return raw > 1e11 ? (raw / 1000.0) : raw
    }

    private func decodeClaudeProjectFolder(_ folder: String) -> String {
        if folder.hasPrefix("-") {
            return "/" + folder.dropFirst().replacingOccurrences(of: "-", with: "/")
        }
        return folder
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
