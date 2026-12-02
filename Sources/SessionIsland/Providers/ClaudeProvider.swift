import AppKit
import ApplicationServices
import Foundation

/// Claude 三源合并（R2 合规）：
/// 1. 进程注册表 `~/.claude/sessions/<pid>.json`：运行 / 等待的唯一真相源（busy / waiting + waitingFor），kill(pid,0)+procStart 防 PID 复用
/// 2. 桌面会话记录 `claude-code-sessions/<当前账号>/<org>/local_*.json`：标题、归档、turnOpenAt、lastTurnEdgeAt/lastFocusedAt（未读推断）、turnWrapUp.needsUser
/// 3. CLI 转录 `~/.claude/projects/**/<sessionId>.jsonl`：仅作预览文本与纯 CLI 会话标题兜底，绝不用于判定运行
/// 另：Claude.app 侧栏 AX（只读）作为待处理 / 未读的兜底（P1-3 c）
struct ClaudeProvider {
    private let home: String
    private let projectsDir: String
    private let claudeSessionsDir: String
    private let registryDir: String
    private let configPath: String

    private static let liveCacheLock = NSLock()
    private static var cachedLiveSnapshot = LiveClaudeSnapshot()
    private static var cachedLiveAt: TimeInterval = 0
    private static let liveCacheTTL: TimeInterval = 3.0

    init(homeDirectory: String = NSHomeDirectory()) {
        self.home = homeDirectory
        self.projectsDir = (homeDirectory as NSString).appendingPathComponent(".claude/projects")
        self.registryDir = (homeDirectory as NSString).appendingPathComponent(".claude/sessions")
        self.claudeSessionsDir = (homeDirectory as NSString).appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        self.configPath = (homeDirectory as NSString).appendingPathComponent("Library/Application Support/Claude/config.json")
    }

    var watchPaths: [String] {
        var paths: [String] = [projectsDir, registryDir]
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

    // MARK: - 当前账号（只读取 lastKnownAccountUuid 一个键，绝不读取 / 输出任何凭据字段）

    private static let accountLock = NSLock()
    private static var cachedAccount: (mtimeNs: Int64, uuid: String?)?

    func currentAccountUuid() -> String? {
        guard let st = FileLockProbe.statInfo(configPath) else { return nil }
        Self.accountLock.lock()
        if let c = Self.cachedAccount, c.mtimeNs == st.mtimeNs {
            Self.accountLock.unlock()
            return c.uuid
        }
        Self.accountLock.unlock()
        var uuid: String?
        if let data = FileManager.default.contents(atPath: configPath),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = root["lastKnownAccountUuid"] as? String,
           value.range(of: #"^[0-9a-fA-F-]{8,64}$"#, options: .regularExpression) != nil {
            uuid = value
        }
        Self.accountLock.lock()
        Self.cachedAccount = (st.mtimeNs, uuid)
        Self.accountLock.unlock()
        return uuid
    }

    // MARK: - 进程注册表

    struct RegistryEntry {
        let pid: Int32
        let sessionId: String
        let hostSessionId: String?
        let cwd: String?
        let status: String
        let waitingFor: String?
        let name: String?
        let entrypoint: String?
        let kind: String?
        let updatedAtSec: TimeInterval
        let procStartVerified: Bool?
    }

    private static let procStartFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return f
    }()
    private static let procStartLock = NSLock()

    /// 读取全部「存活且非 PID 复用」的交互式注册表项
    func loadRegistry() -> [RegistryEntry] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: registryDir) else { return [] }
        var out: [RegistryEntry] = []
        for fn in files where fn.hasSuffix(".json") {
            let path = (registryDir as NSString).appendingPathComponent(fn)
            guard let data = fm.contents(atPath: path),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let pidNum = (json["pid"] as? NSNumber)?.int32Value ?? Int32(String(fn.dropLast(5))) ?? 0
            guard pidNum > 0, ProcessFDScanner.isAlive(pidNum) else { continue }
            guard let sessionId = (json["sessionId"] as? String)?.nilIfEmpty else { continue }
            let kind = json["kind"] as? String
            if let kind, kind != "interactive" { continue }

            // PID 复用防护：procStart（ctime 格式本地时间）与内核 pbi_start_tvsec 比对
            var verified: Bool?
            if let raw = json["procStart"] as? String {
                let collapsed = raw.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
                Self.procStartLock.lock()
                let date = Self.procStartFormatter.date(from: collapsed)
                Self.procStartLock.unlock()
                if let date, let bsd = ProcessFDScanner.bsdInfo(pid: pidNum) {
                    verified = abs(date.timeIntervalSince1970 - TimeInterval(bsd.startSeconds)) <= 2.0
                }
            }
            if verified == false { continue }

            let updated = normalizeTimestampSeconds(json["statusUpdatedAt"] ?? json["updatedAt"])
            out.append(
                RegistryEntry(
                    pid: pidNum,
                    sessionId: sessionId,
                    hostSessionId: (json["hostSessionId"] as? String)?.nilIfEmpty,
                    cwd: (json["cwd"] as? String)?.nilIfEmpty,
                    status: (json["status"] as? String) ?? "",
                    waitingFor: (json["waitingFor"] as? String)?.nilIfEmpty,
                    name: (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                    entrypoint: json["entrypoint"] as? String,
                    kind: kind,
                    updatedAtSec: updated,
                    procStartVerified: verified
                )
            )
        }
        return out
    }

    // MARK: - 桌面会话记录

    struct DesktopRecord {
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
        let needsUser: String?
        let interruptedAwaitingPerson: Bool
        let postSummary: [String: Any]?
        let sortRankSec: TimeInterval
    }

    /// 只读当前账号目录（无法确定账号时读取全部并按 sessionId 去重，取最近活动的一份）
    func loadDesktopRecords(accountUuid: String?) -> (records: [DesktopRecord], managedCliIds: Set<String>) {
        let fm = FileManager.default
        var roots: [String] = []
        if let accountUuid {
            let dir = (claudeSessionsDir as NSString).appendingPathComponent(accountUuid)
            if fm.fileExists(atPath: dir) { roots.append(dir) }
        }
        if roots.isEmpty, let accts = try? fm.contentsOfDirectory(atPath: claudeSessionsDir) {
            roots = accts.map { (claudeSessionsDir as NSString).appendingPathComponent($0) }
        }

        var byId: [String: DesktopRecord] = [:]
        var managed = Set<String>()
        for root in roots {
            guard let orgs = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for org in orgs {
                let orgDir = (root as NSString).appendingPathComponent(org)
                guard let files = try? fm.contentsOfDirectory(atPath: orgDir) else { continue }
                for fileName in files where fileName.hasPrefix("local_") && fileName.hasSuffix(".json") {
                    let fullPath = (orgDir as NSString).appendingPathComponent(fileName)
                    guard let json = ClaudeJSONCache.shared.object(at: fullPath) else { continue }

                    let cliSessionId = (json["cliSessionId"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    if let cliSessionId { managed.insert(cliSessionId) }
                    if (json["isArchived"] as? Bool) == true { continue }

                    let localSessionId = (json["sessionId"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? String(fileName.dropLast(5))

                    let lastFocusedSec = normalizeTimestampSeconds(json["lastFocusedAt"])
                    let lastActivitySec = normalizeTimestampSeconds(json["lastActivityAt"])
                    let lastTurnEdgeSec = normalizeTimestampSeconds(json["lastTurnEdgeAt"])
                    let latestUserFrameSec = normalizeTimestampSeconds(json["latestUserFrameAt"])
                    let turnOpenSec = normalizeTimestampSeconds(json["turnOpenAt"])
                    let createdAtSec = normalizeTimestampSeconds(json["createdAt"])
                    if lastActivitySec <= 0 && latestUserFrameSec <= 0 && turnOpenSec <= 0 && createdAtSec <= 0 {
                        continue
                    }

                    let wrap = json["turnWrapUp"] as? [String: Any]
                    let needsUserRaw = wrap?["needsUser"]
                    let needsUser: String?
                    if let s = needsUserRaw as? String {
                        needsUser = s.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    } else if let b = needsUserRaw as? Bool {
                        needsUser = b ? "needsUser" : nil
                    } else if needsUserRaw != nil && !(needsUserRaw is NSNull) {
                        needsUser = "needsUser"
                    } else {
                        needsUser = nil
                    }
                    let iap = json["interruptedAwaitingPerson"]
                    let awaitingPerson: Bool
                    if let b = iap as? Bool { awaitingPerson = b }
                    else if iap == nil || iap is NSNull { awaitingPerson = false }
                    else { awaitingPerson = true }

                    let rec = DesktopRecord(
                        localSessionId: localSessionId,
                        cliSessionId: cliSessionId,
                        title: (json["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                        cwd: (json["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                            ?? (json["originCwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                        lastFocusedSec: lastFocusedSec,
                        lastActivitySec: lastActivitySec,
                        lastTurnEdgeSec: lastTurnEdgeSec,
                        latestUserFrameSec: latestUserFrameSec,
                        turnOpenSec: turnOpenSec,
                        createdAtSec: createdAtSec,
                        needsUser: needsUser,
                        interruptedAwaitingPerson: awaitingPerson,
                        postSummary: json["postTurnSummary"] as? [String: Any],
                        sortRankSec: max(turnOpenSec, lastActivitySec, latestUserFrameSec, createdAtSec)
                    )
                    if let existing = byId[localSessionId], existing.sortRankSec >= rec.sortRankSec { continue }
                    byId[localSessionId] = rec
                }
            }
        }
        return (Array(byId.values).sorted { $0.sortRankSec > $1.sortRankSec }, managed)
    }

    // MARK: - 采集

    func collect(frontmostBundleId: String?, preferences: AppPreferences, includeIdleHistory: Bool) -> [SessionItem]? {
        let fm = FileManager.default
        let hasSessionsDir = fm.fileExists(atPath: claudeSessionsDir)
        let hasProjectsDir = fm.fileExists(atPath: projectsDir)
        let hasRegistryDir = fm.fileExists(atPath: registryDir)
        guard hasSessionsDir || hasProjectsDir || hasRegistryDir else { return [] }

        let isClientFrontmost = (frontmostBundleId == SessionProviderKind.claude.bundleIdentifier)
        let claudeAppAlive = !NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.claude.bundleIdentifier)
            .filter { !$0.isTerminated }.isEmpty
        let liveSnapshot = claudeAppAlive ? scanLiveClaudeWindow() : LiveClaudeSnapshot()

        // 1. 注册表索引（同一会话多个存活进程取最近更新）
        let registry = loadRegistry()
        var regByHost: [String: RegistryEntry] = [:]
        var regBySession: [String: RegistryEntry] = [:]
        for e in registry {
            if let h = e.hostSessionId {
                if let ex = regByHost[h], ex.updatedAtSec >= e.updatedAtSec {} else { regByHost[h] = e }
            }
            if let ex = regBySession[e.sessionId], ex.updatedAtSec >= e.updatedAtSec {} else { regBySession[e.sessionId] = e }
        }

        // 2. jsonl 索引（一级 ~/.claude/projects/<folder>/<sessionId>.jsonl，跳过 subagents）
        struct JsonlFileEntry {
            let folder: String
            let fullPath: String
            let sessionId: String
            let mtimeSec: TimeInterval
        }
        var jsonlBySessionId: [String: JsonlFileEntry] = [:]
        if hasProjectsDir, let projFolders = try? fm.contentsOfDirectory(atPath: projectsDir) {
            for folder in projFolders where !folder.hasPrefix(".") {
                let folderPath = (projectsDir as NSString).appendingPathComponent(folder)
                guard let files = try? fm.contentsOfDirectory(atPath: folderPath) else { continue }
                for fn in files where fn.hasSuffix(".jsonl") && !fn.hasPrefix(".") {
                    let fullPath = (folderPath as NSString).appendingPathComponent(fn)
                    guard let st = FileLockProbe.statInfo(fullPath) else { continue }
                    let sessionId = String(fn.dropLast(6))
                    let entry = JsonlFileEntry(folder: folder, fullPath: fullPath, sessionId: sessionId,
                                               mtimeSec: st.mtime.timeIntervalSince1970)
                    if let existing = jsonlBySessionId[sessionId], existing.mtimeSec >= entry.mtimeSec { continue }
                    jsonlBySessionId[sessionId] = entry
                }
            }
        }

        let account = currentAccountUuid()
        let (records, managedCliIds) = hasSessionsDir ? loadDesktopRecords(accountUuid: account) : ([], [])

        var results: [SessionItem] = []
        var matchedLiveTitles: Set<String> = []
        var consumedRegistrySessions: Set<String> = []
        var idleKept = 0
        let openTurnCount = records.filter { rec in
            let reg = regByHost[rec.localSessionId] ?? rec.cliSessionId.flatMap { regBySession[$0] }
            return reg?.status == "busy" || (reg == nil && rec.turnOpenSec > 0)
        }.count

        // 3. 桌面托管会话
        for rec in records {
            let reg = regByHost[rec.localSessionId] ?? rec.cliSessionId.flatMap { regBySession[$0] }
            if let reg { consumedRegistrySessions.insert(reg.sessionId) }

            let wsName = rec.cwd.flatMap { URL(fileURLWithPath: $0).lastPathComponent.nilIfEmpty }
            let rawTitle = rec.title ?? reg?.name ?? wsName ?? "Claude 会话"
            let normTitle = normalizeTitleForMatch(rawTitle)
            let liveSidebar = liveSnapshot.sidebarByTitle[normTitle]
            if liveSidebar != nil { matchedLiveTitles.insert(normTitle) }

            var reasons: [String] = []
            var running = false
            var waiting = false

            if let reg {
                switch reg.status {
                case "busy":
                    running = true
                    reasons.append("registry pid=\(reg.pid) status=busy")
                case "waiting":
                    waiting = true
                    reasons.append("registry pid=\(reg.pid) status=waiting waitingFor=\(reg.waitingFor ?? "-")")
                default:
                    reasons.append("registry pid=\(reg.pid) status=\(reg.status)")
                }
            } else if rec.turnOpenSec > 0 && claudeAppAlive {
                running = true
                reasons.append("desktop turnOpenAt set + Claude.app alive (no registry)")
            }

            if let needs = rec.needsUser, rec.lastFocusedSec < rec.lastTurnEdgeSec {
                waiting = true
                reasons.append("turnWrapUp.needsUser=\(needs.prefix(24)) & lastFocusedAt<lastTurnEdgeAt")
            }
            if rec.interruptedAwaitingPerson {
                waiting = true
                reasons.append("interruptedAwaitingPerson")
            }
            if liveSidebar?.isWaiting == true {
                waiting = true
                reasons.append("AX sidebar waiting")
            }
            if liveSnapshot.mainPaneHasAuthButtons {
                var onThis = false
                if let activeNorm = liveSnapshot.activeMainTitleNorm, !activeNorm.isEmpty {
                    onThis = (normTitle == activeNorm || normTitle.contains(activeNorm) || activeNorm.contains(normTitle))
                } else {
                    onThis = running && openTurnCount == 1
                }
                if onThis {
                    waiting = true
                    reasons.append("AX main pane allow/deny buttons")
                }
            }
            if !running && reg == nil && liveSidebar?.isRunning == true {
                running = true
                reasons.append("AX sidebar running")
            }

            // 未读（推断，需 P1-5 校准）：回合边沿晚于最后聚焦且非运行
            var unread = false
            if !running && !waiting {
                if rec.lastTurnEdgeSec > 0 && rec.lastTurnEdgeSec > rec.lastFocusedSec {
                    unread = true
                    reasons.append("lastTurnEdgeAt>lastFocusedAt")
                } else if liveSidebar?.isUnread == true {
                    unread = true
                    reasons.append("AX sidebar unread")
                }
            }

            let phase: SessionPhase
            if waiting {
                phase = .waitingInput
            } else if running {
                phase = .running
            } else if unread {
                phase = .completedUnread
            } else if includeIdleHistory && idleKept < 25 {
                idleKept += 1
                phase = .idleRead
            } else {
                continue
            }

            let statusDetail = (rec.postSummary?["status_detail"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let needsAction = (rec.postSummary?["needs_action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var detailPreview: String?
            if let wf = reg?.waitingFor, waiting {
                detailPreview = "等待：\(wf)"
            } else if !needsAction.isEmpty {
                detailPreview = TextSanitizer.cleanPreview(needsAction, maxLength: 85)
            } else if !statusDetail.isEmpty {
                detailPreview = TextSanitizer.cleanPreview(statusDetail, maxLength: 85)
            } else if phase.isActionable, let cli = rec.cliSessionId, let entry = jsonlBySessionId[cli] {
                detailPreview = readTailAndParse(path: entry.fullPath, maxBytes: 32_768)?.preview
            }
            let subtitleParts = [wsName, detailPreview].compactMap { $0 }.filter { !$0.isEmpty }

            let updatedSec = max(rec.turnOpenSec, rec.lastActivitySec, rec.lastTurnEdgeSec, rec.latestUserFrameSec, rec.createdAtSec)
            let lastUsedSec = max(updatedSec, rec.lastFocusedSec)
            let deepLink = phase == .waitingInput
                ? "claude://code/needs-input?session=\(rec.localSessionId)"
                : "claude://code/continue?session=\(rec.localSessionId)&source=spotlight"

            results.append(
                SessionItem(
                    key: "claude:\(rec.localSessionId)",
                    rawId: rec.localSessionId,
                    provider: .claude,
                    title: TextSanitizer.cleanPreview(rawTitle, maxLength: 60),
                    subtitle: subtitleParts.joined(separator: " · "),
                    phase: phase,
                    updatedAt: Date(timeIntervalSince1970: updatedSec),
                    lastUsedAt: Date(timeIntervalSince1970: lastUsedSec),
                    lastUserInputAt: rec.latestUserFrameSec > 0 ? Date(timeIntervalSince1970: rec.latestUserFrameSec) : nil,
                    workspacePath: rec.cwd ?? reg?.cwd,
                    projectId: nil,
                    hostId: nil,
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: isClientFrontmost && phase == .idleRead && rec.lastFocusedSec > 0,
                    isAutomation: false,
                    isMarkedUnread: unread,
                    deepLinkURL: deepLink,
                    filterPageURL: "claude://code/needs-input?source=desktop_action",
                    fallbackWebURL: nil,
                    explain: reasons.isEmpty ? "desktop record idle" : reasons.joined(separator: "; "),
                    hostPid: reg?.pid
                )
            )
        }

        // 4. 侧边栏中未落盘到 local_*.json 的会话（远端 / Web），完全以 Claude.app 自身 UI 为准
        for (normTitle, entry) in liveSnapshot.sidebarByTitle where !matchedLiveTitles.contains(normTitle) {
            let isAuthOnThis = liveSnapshot.mainPaneHasAuthButtons
                && (liveSnapshot.activeMainTitleNorm.map { normTitle == $0 || normTitle.contains($0) || $0.contains(normTitle) } ?? false)
            let isWaiting = entry.isWaiting || isAuthOnThis
            guard isWaiting || entry.isRunning || entry.isUnread else { continue }
            let phase: SessionPhase = isWaiting ? .waitingInput : (entry.isRunning ? .running : .completedUnread)
            let subText = isWaiting ? "Claude Desktop · 等待处理" : (entry.isRunning ? "Claude Desktop · 运行中" : "Claude Desktop · 未读回复")
            let nowDate = Date()
            results.append(
                SessionItem(
                    key: "claude:sidebar:\(normTitle)",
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
                    isCurrentlyFocusedInClient: false,
                    isAutomation: false,
                    isMarkedUnread: entry.isUnread,
                    deepLinkURL: nil,
                    filterPageURL: "claude://code/needs-input?source=desktop_action",
                    fallbackWebURL: nil,
                    explain: "AX sidebar only (no local record)"
                )
            )
        }

        // 5. 纯 CLI 会话：以注册表为主键，只显示运行 / 等待（纯 CLI 无原生未读，不造未读）
        for reg in regBySession.values where !consumedRegistrySessions.contains(reg.sessionId) {
            if reg.entrypoint == "claude-desktop" && managedCliIds.contains(reg.sessionId) { continue }
            let phase: SessionPhase
            switch reg.status {
            case "busy": phase = .running
            case "waiting": phase = .waitingInput
            default:
                guard includeIdleHistory else { continue }
                phase = .idleRead
            }
            let tail = jsonlBySessionId[reg.sessionId].flatMap { readTailAndParse(path: $0.fullPath, maxBytes: 32_768) }
            let cwd = reg.cwd ?? tail?.cwd
            let wsName = cwd.flatMap { URL(fileURLWithPath: $0).lastPathComponent.nilIfEmpty }
            let title = reg.name ?? tail?.title ?? wsName ?? "Claude CLI 会话"
            let detail = phase == .waitingInput ? reg.waitingFor.map { "等待：\($0)" } : tail?.preview
            let updated = max(reg.updatedAtSec, tail?.lastEventSec ?? 0)
            let date = Date(timeIntervalSince1970: updated > 0 ? updated : Date().timeIntervalSince1970)
            results.append(
                SessionItem(
                    key: "claude:\(reg.sessionId)",
                    rawId: reg.sessionId,
                    provider: .claude,
                    title: TextSanitizer.cleanPreview(title, maxLength: 60),
                    subtitle: [wsName, detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                    phase: phase,
                    updatedAt: date,
                    lastUsedAt: date,
                    lastUserInputAt: nil,
                    workspacePath: cwd,
                    projectId: nil,
                    hostId: nil,
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: false,
                    isAutomation: false,
                    isMarkedUnread: false,
                    deepLinkURL: nil,
                    filterPageURL: nil,
                    fallbackWebURL: nil,
                    explain: "CLI registry pid=\(reg.pid) status=\(reg.status) entrypoint=\(reg.entrypoint ?? "-")",
                    hostPid: reg.pid
                )
            )
            consumedRegistrySessions.insert(reg.sessionId)
        }

        // 6. 历史纯 CLI 会话（无存活进程）：只进「最近」列表，不判运行、不造未读
        if includeIdleHistory {
            let history = jsonlBySessionId.values
                .filter { !managedCliIds.contains($0.sessionId) && !consumedRegistrySessions.contains($0.sessionId) }
                .sorted { $0.mtimeSec > $1.mtimeSec }
                .prefix(20)
            for cand in history {
                guard let tail = readTailAndParse(path: cand.fullPath, maxBytes: 32_768), tail.lastEventSec > 0 else { continue }
                let cwd = tail.cwd ?? decodeClaudeProjectFolder(cand.folder)
                let wsName = cwd.flatMap { URL(fileURLWithPath: $0).lastPathComponent.nilIfEmpty }
                let title = tail.title ?? wsName ?? "Claude 会话"
                let date = Date(timeIntervalSince1970: tail.lastEventSec)
                results.append(
                    SessionItem(
                        key: "claude:\(cand.sessionId)",
                        rawId: cand.sessionId,
                        provider: .claude,
                        title: TextSanitizer.cleanPreview(title, maxLength: 60),
                        subtitle: [wsName, tail.preview].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                        phase: .idleRead,
                        updatedAt: date,
                        lastUsedAt: date,
                        lastUserInputAt: nil,
                        workspacePath: cwd,
                        projectId: nil,
                        hostId: nil,
                        stepCount: nil,
                        subagentCount: 0,
                        isCurrentlyFocusedInClient: false,
                        isAutomation: false,
                        isMarkedUnread: false,
                        deepLinkURL: nil,
                        filterPageURL: nil,
                        fallbackWebURL: nil,
                        explain: "CLI jsonl history (no live process)"
                    )
                )
            }
        }

        let actionable = results.filter { $0.phase.isActionable }
        let idle = results.filter { !$0.phase.isActionable }
            .sorted { $0.lastUsedAt > $1.lastUsedAt }
            .prefix(25)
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
        AXUIElementSetMessagingTimeout(appElem, 0.35)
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
            var initHead = 0
            var initBudget = min(80, remainingBudget)
            while initHead < initQueue.count && initBudget > 0 {
                let node = initQueue[initHead]
                initHead += 1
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
            var sbHead = 0
            var sbBudget = min(mainRoot != nil ? 300 : remainingBudget, remainingBudget)
            while sbHead < sbQueue.count && sbBudget > 0 {
                let node = sbQueue[sbHead]
                sbHead += 1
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
                var mainHead = 0
                var hasAllowBtn = false
                var hasDenyBtn = false

                while mainHead < mainQueue.count && remainingBudget > 0 {
                    let node = mainQueue[mainHead]
                    mainHead += 1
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

    // MARK: - JSONL Tail 解析（仅预览 / 标题 / cwd，绝不用于判定运行）

    struct TailInfo {
        var hasAssistantReply = false
        var title: String?
        var preview: String?
        var cwd: String?
        var lastEventSec: TimeInterval = 0
    }

    private static let tailCacheLock = NSLock()
    private static var tailCache: [String: (stat: FileLockProbe.StatInfo, info: TailInfo)] = [:]

    func readTailAndParse(path: String, maxBytes: Int = 32_768) -> TailInfo? {
        guard let st = FileLockProbe.statInfo(path) else { return nil }
        Self.tailCacheLock.lock()
        if let hit = Self.tailCache[path], hit.stat == st {
            Self.tailCacheLock.unlock()
            return hit.info
        }
        Self.tailCacheLock.unlock()

        guard let text = FileLockProbe.readTail(path: path, maxBytes: maxBytes) else { return nil }
        var info = TailInfo()
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if let cwd = obj["cwd"] as? String, !cwd.isEmpty {
                info.cwd = cwd
            }
            let type = obj["type"] as? String ?? ""
            let ts = DateParser.parseTimestamp(obj["timestamp"] as? String)?.timeIntervalSince1970 ?? 0
            switch type {
            case "user":
                if let msg = extractText(from: obj["message"]), info.title == nil, Self.isMeaningfulUserTitle(msg) {
                    info.title = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                info.lastEventSec = max(info.lastEventSec, ts)
            case "assistant":
                info.hasAssistantReply = true
                if let msg = extractText(from: obj["message"]) {
                    let cleaned = TextSanitizer.cleanPreview(msg, maxLength: 85)
                    if !cleaned.isEmpty { info.preview = cleaned }
                }
                info.lastEventSec = max(info.lastEventSec, ts)
            case "system", "api-request":
                info.lastEventSec = max(info.lastEventSec, ts)
            case "custom-title", "summary":
                if let t = (obj["customTitle"] as? String) ?? (obj["summary"] as? String),
                   !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    info.title = t.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            default:
                break
            }
        }
        Self.tailCacheLock.lock()
        if Self.tailCache.count > 400 { Self.tailCache.removeAll(keepingCapacity: true) }
        Self.tailCache[path] = (st, info)
        Self.tailCacheLock.unlock()
        return info
    }

    /// 过滤「[Request interrupted by user]」、命令/系统标签、工具结果等不应充当标题的 user 文本
    static func isMeaningfulUserTitle(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return false }
        if s.hasPrefix("[Request interrupted") { return false }
        if s.hasPrefix("<") { return false } // <command-name> / <local-command-stdout> / <system-reminder> 等
        if s.hasPrefix("Caveat:") { return false }
        return true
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
        } else if let s = value as? String {
            if let d = Double(s) {
                raw = d
            } else if let date = DateParser.parseTimestamp(s) {
                raw = date.timeIntervalSince1970
            } else {
                return 0
            }
        } else {
            return 0
        }
        guard raw > 0 else { return 0 }
        return raw > 1e11 ? (raw / 1000.0) : raw
    }

    /// Claude 把路径中所有非字母数字字符编码为 `-`，无法无损还原；
    /// 这里按文件系统实际存在的目录做受限 DFS 还原（`-` 可能对应 `/`、`-`、空格、`.`、`_`），失败返回 nil
    func decodeClaudeProjectFolder(_ folder: String) -> String? {
        guard folder.hasPrefix("-") else { return nil }
        let tokens = folder.dropFirst().split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard !tokens.isEmpty else { return nil }
        let fm = FileManager.default
        var budget = 400

        func dfs(_ index: Int, _ parent: String, _ current: String) -> String? {
            budget -= 1
            if budget <= 0 { return nil }
            if index == tokens.count {
                let full = parent + "/" + current
                return fm.fileExists(atPath: full) ? full : nil
            }
            let token = tokens[index]
            // 结束当前组件，开启新组件
            if !current.isEmpty {
                var isDir: ObjCBool = false
                let dir = parent + "/" + current
                if fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue,
                   let r = dfs(index + 1, dir, token) {
                    return r
                }
            }
            // 在当前组件内拼接
            let candidates: [String] = current.isEmpty
                ? [token, "." + token]
                : ["-", " ", ".", "_"].map { current + $0 + token }
            for next in candidates {
                if let r = dfs(index + 1, parent, next) { return r }
            }
            return nil
        }
        return dfs(1, "", tokens[0])
    }
}

/// 按 (inode, size, mtime_ns) 缓存 JSON 对象，避免每轮重复解析未变化的桌面会话记录
final class ClaudeJSONCache: @unchecked Sendable {
    static let shared = ClaudeJSONCache()
    private let lock = NSLock()
    private var cache: [String: (stat: FileLockProbe.StatInfo, obj: [String: Any])] = [:]

    func object(at path: String) -> [String: Any]? {
        guard let st = FileLockProbe.statInfo(path) else { return nil }
        lock.lock()
        if let hit = cache[path], hit.stat == st {
            lock.unlock()
            return hit.obj
        }
        lock.unlock()
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        lock.lock()
        if cache.count > 1000 { cache.removeAll(keepingCapacity: true) }
        cache[path] = (st, obj)
        lock.unlock()
        return obj
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
