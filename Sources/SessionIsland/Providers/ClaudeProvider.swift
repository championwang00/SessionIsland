import AppKit
import ApplicationServices
import Foundation

/// Claude 三源合并（R2 合规）：
/// 1. 进程注册表 `~/.claude/sessions/<pid>.json`：运行 / 等待的唯一真相源（busy / waiting + waitingFor），kill(pid,0)+procStart 防 PID 复用
/// 2. 桌面会话记录 `claude-code-sessions/<当前账号>/<org>/local_*.json`：标题、归档、turnOpenAt、lastTurnEdgeAt/lastFocusedAt（未读推断）、turnWrapUp.needsUser
/// 3. CLI 转录 `~/.claude/projects/**/<sessionId>.jsonl`：仅作预览文本与纯 CLI 会话标题兜底，绝不用于判定运行
/// 另：Claude.app 侧栏 AX（只读）作为待处理 / 未读的兜底（P1-3 c）
struct ClaudeProvider: Sendable {
    private let home: String
    private let projectsDir: String
    private let claudeSessionsDir: String
    private let coworkSessionsDir: String
    private let registryDir: String
    private let configPath: String
    private let claudeEventsDir: String
    private let tmpTasksBaseDir: String
    private let enableLiveAX: Bool
    private let assumeDesktopAppAliveForTesting: Bool?

    private static let liveCacheLock = NSLock()
    private static var cachedLiveSnapshot = LiveClaudeSnapshot()
    private static var cachedLiveAt: TimeInterval = 0
    private static let liveCacheTTL: TimeInterval = 3.0
    private static let bgTasksCache = StatFileCache<[String]>(maxEntries: 256)

    init(
        homeDirectory: String = NSHomeDirectory(),
        enableLiveAX: Bool = true,
        assumeDesktopAppAliveForTesting: Bool? = nil,
        tmpTasksBaseDir: String? = nil
    ) {
        self.home = homeDirectory
        self.projectsDir = (homeDirectory as NSString).appendingPathComponent(".claude/projects")
        self.registryDir = (homeDirectory as NSString).appendingPathComponent(".claude/sessions")
        self.claudeSessionsDir = (homeDirectory as NSString).appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        self.coworkSessionsDir = (homeDirectory as NSString).appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions")
        self.configPath = (homeDirectory as NSString).appendingPathComponent("Library/Application Support/Claude/config.json")
        self.claudeEventsDir = (homeDirectory as NSString).appendingPathComponent("Library/Application Support/SessionIsland/claude-events")
        self.tmpTasksBaseDir = tmpTasksBaseDir ?? "/private/tmp/claude-\(getuid())"
        self.enableLiveAX = enableLiveAX
        self.assumeDesktopAppAliveForTesting = assumeDesktopAppAliveForTesting
    }

    var watchPaths: [String] {
        var paths: [String] = [projectsDir, registryDir, claudeEventsDir]
        let fm = FileManager.default
        for base in [claudeSessionsDir, coworkSessionsDir] where fm.fileExists(atPath: base) {
            paths.append(base)
            if let subpaths = try? fm.subpathsOfDirectory(atPath: base) {
                for rel in subpaths {
                    let full = (base as NSString).appendingPathComponent(rel)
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

    private static let procStartFormatterUTC: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return f
    }()
    private static let procStartFormatterLocal: DateFormatter = {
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

            // PID 复用防护：实测 Claude 写入的 procStart 为 UTC 时间，同时兼容本地时区与 startedAt，与内核 pbi_start_tvsec 比对
            var verified: Bool?
            if let bsd = ProcessFDScanner.bsdInfo(pid: pidNum) {
                let bsdSec = TimeInterval(bsd.startSeconds)
                if let raw = json["procStart"] as? String {
                    let collapsed = raw.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
                    Self.procStartLock.lock()
                    let dateUTC = Self.procStartFormatterUTC.date(from: collapsed)
                    let dateLocal = Self.procStartFormatterLocal.date(from: collapsed)
                    Self.procStartLock.unlock()
                    let matchUTC = dateUTC.map { abs($0.timeIntervalSince1970 - bsdSec) <= 3.0 } ?? false
                    let matchLocal = dateLocal.map { abs($0.timeIntervalSince1970 - bsdSec) <= 3.0 } ?? false
                    if dateUTC != nil || dateLocal != nil {
                        verified = matchUTC || matchLocal
                    }
                }
                if verified == nil {
                    let startedSec = normalizeTimestampSeconds(json["startedAt"])
                    if startedSec > 0 {
                        verified = abs(startedSec - bsdSec) <= 10.0
                    }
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

    /// 当 `includeIdleHistory == false` 时，为活跃跨端/脱离进程子任务补齐其缺失的 Claude 空闲主会话上下文节点
    func loadContextParentItems(forIds targetIds: Set<String>) -> [SessionItem] {
        guard !targetIds.isEmpty else { return [] }
        let fm = FileManager.default
        let registry = loadRegistry()
        var regByHost: [String: RegistryEntry] = [:]
        var regBySession: [String: RegistryEntry] = [:]
        for entry in registry {
            regBySession[entry.sessionId] = entry
            if let h = entry.hostSessionId { regByHost[h] = entry }
        }

        var items: [SessionItem] = []
        var matchedIds = Set<String>()

        if fm.fileExists(atPath: claudeSessionsDir) {
            let (records, _) = loadDesktopRecords(accountUuid: currentAccountUuid())
            for rec in records {
                let hitLocal = targetIds.contains(rec.localSessionId)
                let hitCli = rec.cliSessionId.map { targetIds.contains($0) } ?? false
                guard hitLocal || hitCli else { continue }
                let reg = regByHost[rec.localSessionId] ?? rec.cliSessionId.flatMap { regBySession[$0] }
                let wsPath = rec.cwd ?? reg?.cwd
                let wsName = wsPath.flatMap { URL(fileURLWithPath: $0).lastPathComponent.nilIfEmpty }
                let rawTitle = rec.title ?? reg?.name ?? wsName ?? "Claude 会话"
                let updatedSec = max(rec.turnOpenSec, rec.lastActivitySec, rec.lastTurnEdgeSec, rec.latestUserFrameSec, rec.createdAtSec)
                let lastUsedSec = max(updatedSec, rec.lastFocusedSec)
                let deepLink = "claude://code/continue?session=\(rec.localSessionId)&source=spotlight"
                items.append(
                    SessionItem(
                        key: "claude:\(rec.localSessionId)",
                        rawId: rec.localSessionId,
                        provider: .claude,
                        title: TextSanitizer.cleanPreview(rawTitle, maxLength: 60),
                        subtitle: wsName ?? "Claude",
                        phase: .idleRead,
                        updatedAt: Date(timeIntervalSince1970: updatedSec),
                        lastUsedAt: Date(timeIntervalSince1970: lastUsedSec),
                        lastUserInputAt: rec.latestUserFrameSec > 0 ? Date(timeIntervalSince1970: rec.latestUserFrameSec) : nil,
                        workspacePath: wsPath,
                        projectId: nil,
                        hostId: nil,
                        stepCount: nil,
                        subagentCount: 0,
                        isCurrentlyFocusedInClient: false,
                        isAutomation: false,
                        isMarkedUnread: false,
                        deepLinkURL: deepLink,
                        filterPageURL: "claude://code/main-window?source=desktop_action",
                        fallbackWebURL: nil,
                        explain: "context parent for active child",
                        hostPid: reg?.pid,
                        parentKey: rec.parentLocalSessionId.map { "claude:\($0)" },
                        aliasIds: rec.cliSessionId.map { [$0] }
                    )
                )
                matchedIds.insert(rec.localSessionId)
                if let cli = rec.cliSessionId { matchedIds.insert(cli) }
            }
        }

        // 兜底：若目标 ID 仅存在于存活注册表（无桌面记录）
        for entry in registry {
            let keyId = entry.hostSessionId ?? entry.sessionId
            guard targetIds.contains(keyId) || targetIds.contains(entry.sessionId),
                  !matchedIds.contains(keyId),
                  !matchedIds.contains(entry.sessionId) else { continue }
            let wsName = entry.cwd.flatMap { URL(fileURLWithPath: $0).lastPathComponent.nilIfEmpty }
            let rawTitle = entry.name ?? wsName ?? "Claude 会话"
            let updatedAt = Date(timeIntervalSince1970: entry.updatedAtSec > 0 ? entry.updatedAtSec : Date().timeIntervalSince1970)
            let deepLink = entry.hostSessionId.map { "claude://code/continue?session=\($0)&source=spotlight" }
            items.append(
                SessionItem(
                    key: "claude:\(keyId)",
                    rawId: keyId,
                    provider: .claude,
                    title: TextSanitizer.cleanPreview(rawTitle, maxLength: 60),
                    subtitle: wsName ?? "Claude",
                    phase: .idleRead,
                    updatedAt: updatedAt,
                    lastUsedAt: updatedAt,
                    lastUserInputAt: nil,
                    workspacePath: entry.cwd,
                    projectId: nil,
                    hostId: nil,
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: false,
                    isAutomation: false,
                    isMarkedUnread: false,
                    deepLinkURL: deepLink,
                    filterPageURL: "claude://code/main-window?source=desktop_action",
                    fallbackWebURL: nil,
                    explain: "context parent from registry",
                    hostPid: entry.pid,
                    parentKey: nil,
                    aliasIds: entry.hostSessionId == nil ? nil : [entry.sessionId]
                )
            )
            matchedIds.insert(keyId)
            matchedIds.insert(entry.sessionId)
        }
        return items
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
        let parentLocalSessionId: String?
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

                    let spawnedFrom = json["spawnedFrom"] as? [String: Any]
                    let startChain = json["startChain"] as? [String: Any]
                    let spawnedParentId = (spawnedFrom?["sessionId"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    let chainParentId: String?
                    if let depth = (startChain?["depth"] as? NSNumber)?.intValue, depth > 0 {
                        chainParentId = (startChain?["firstSessionId"] as? String)?
                            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    } else {
                        chainParentId = nil
                    }
                    let rawParentId = spawnedParentId ?? chainParentId
                    let parentLocalSessionId = (rawParentId != nil && rawParentId != localSessionId) ? rawParentId : nil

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
                        sortRankSec: max(turnOpenSec, lastActivitySec, latestUserFrameSec, createdAtSec),
                        parentLocalSessionId: parentLocalSessionId
                    )
                    if let existing = byId[localSessionId], existing.sortRankSec >= rec.sortRankSec { continue }
                    byId[localSessionId] = rec
                }
            }
        }
        return (Array(byId.values).sorted { $0.sortRankSec > $1.sortRankSec }, managed)
    }

    // MARK: - P1-3b Hook 事件（~/Library/Application Support/SessionIsland/claude-events/<session_id>.json）

    struct HookEvent {
        let sessionId: String
        let event: String
        let waiting: Bool
        let waitingFor: String?
        let toolName: String?
        let ts: TimeInterval
    }

    func loadHookEvents() -> [String: HookEvent] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: claudeEventsDir) else { return [:] }
        var map: [String: HookEvent] = [:]
        for fn in files where fn.hasSuffix(".json") {
            let full = (claudeEventsDir as NSString).appendingPathComponent(fn)
            guard let json = ClaudeJSONCache.shared.object(at: full),
                  let sid = (json["session_id"] as? String)?.nilIfEmpty,
                  let event = (json["event"] as? String)?.nilIfEmpty else { continue }
            let ts = normalizeTimestampSeconds(json["ts"])
            let waiting = (json["waiting"] as? Bool) ?? false
            let waitingFor = (json["waiting_for"] as? String)?.nilIfEmpty
            let toolName = (json["tool_name"] as? String)?.nilIfEmpty
            let entry = HookEvent(sessionId: sid, event: event, waiting: waiting, waitingFor: waitingFor, toolName: toolName, ts: ts)
            if let prev = map[sid], prev.ts >= entry.ts { continue }
            map[sid] = entry
        }
        return map
    }

    /// 校验 Hook waiting 事件是否仍然有效（R2：不靠时间窗口，而与真相源注册表/回合边沿交叉核对）
    private func isHookWaitingActive(_ hook: HookEvent?, reg: RegistryEntry?, turnOpenSec: TimeInterval, lastTurnEdgeSec: TimeInterval) -> Bool {
        guard let hook, hook.waiting else { return false }
        // 若回合已在 hook 之后结束（lastTurnEdgeSec 晚于 hook），等待态已消除
        if lastTurnEdgeSec > hook.ts + 1.0 { return false }
        if let reg {
            // 注册表进程存活：只要非 idle，或状态更新时间不晚于 hook 即有效
            if reg.status != "idle" { return true }
            return reg.updatedAtSec <= hook.ts + 1.0
        }
        // 无注册表时仅当桌面回合打开且 hook 在本回合内触发
        return turnOpenSec > 0 && hook.ts >= turnOpenSec - 1.0
    }

    // MARK: - P1-6 Cowork 会话（local-agent-mode-sessions/<当前账号>/<org>/local_*.json）

    struct CoworkRecord {
        let sessionId: String
        let cliSessionId: String?
        let title: String?
        let cwd: String?
        let lastActivitySec: TimeInterval
        let createdAtSec: TimeInterval
        let isAgentCompleted: Bool
        let turnOpenSec: TimeInterval
        let lastTurnEdgeSec: TimeInterval
        let lastFocusedSec: TimeInterval
        let hasPendingPerms: Bool
        let parentSessionId: String?
    }

    func loadCoworkRecords(accountUuid: String?) -> [CoworkRecord] {
        let fm = FileManager.default
        // 严格按当前账号过滤，避免混入其他旧账号的历史记录
        guard let accountUuid else { return [] }
        let acctDir = (coworkSessionsDir as NSString).appendingPathComponent(accountUuid)
        guard let orgs = try? fm.contentsOfDirectory(atPath: acctDir) else { return [] }

        var byId: [String: CoworkRecord] = [:]
        for org in orgs {
            let orgDir = (acctDir as NSString).appendingPathComponent(org)
            guard let files = try? fm.contentsOfDirectory(atPath: orgDir) else { continue }
            for fileName in files where fileName.hasPrefix("local_") && fileName.hasSuffix(".json") {
                let fullPath = (orgDir as NSString).appendingPathComponent(fileName)
                guard let json = ClaudeJSONCache.shared.object(at: fullPath) else { continue }
                if (json["isArchived"] as? Bool) == true { continue }
                // P1-6：排除 sessionType == "agent"（对齐主进程 bka() 的 cowork 分支）
                if (json["sessionType"] as? String) == "agent" { continue }

                let sid = (json["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    ?? String(fileName.dropLast(5))
                let cwSpawned = (json["spawnedFrom"] as? [String: Any])?["sessionId"] as? String
                let cwParentId = cwSpawned?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                let rec = CoworkRecord(
                    sessionId: sid,
                    cliSessionId: (json["cliSessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                    title: (json["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                    cwd: (json["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                    lastActivitySec: normalizeTimestampSeconds(json["lastActivityAt"]),
                    createdAtSec: normalizeTimestampSeconds(json["createdAt"]),
                    isAgentCompleted: (json["isAgentCompleted"] as? Bool) ?? true,
                    turnOpenSec: normalizeTimestampSeconds(json["turnOpenAt"]),
                    lastTurnEdgeSec: normalizeTimestampSeconds(json["lastTurnEdgeAt"]),
                    lastFocusedSec: normalizeTimestampSeconds(json["lastFocusedAt"]),
                    hasPendingPerms: ((json["pendingToolPermissions"] as? [Any])?.isEmpty == false),
                    parentSessionId: (cwParentId != nil && cwParentId != sid) ? cwParentId : nil
                )
                if let prev = byId[sid], prev.lastActivitySec >= rec.lastActivitySec { continue }
                byId[sid] = rec
            }
        }
        return Array(byId.values).sorted { $0.lastActivitySec > $1.lastActivitySec }
    }

    // MARK: - 采集

    func collect(frontmostBundleId: String?, preferences: AppPreferences, includeIdleHistory: Bool) -> [SessionItem]? {
        let fm = FileManager.default
        let hasSessionsDir = fm.fileExists(atPath: claudeSessionsDir)
        let hasProjectsDir = fm.fileExists(atPath: projectsDir)
        let hasRegistryDir = fm.fileExists(atPath: registryDir)
        guard hasSessionsDir || hasProjectsDir || hasRegistryDir else { return [] }

        let receiptStore = ViewReceiptStore.shared
        let isClientFrontmost = (frontmostBundleId == SessionProviderKind.claude.bundleIdentifier)
        let claudeAppAlive = assumeDesktopAppAliveForTesting ?? !NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.claude.bundleIdentifier)
            .filter { !$0.isTerminated }.isEmpty
        let liveSnapshot = (enableLiveAX && claudeAppAlive) ? scanLiveClaudeWindow() : LiveClaudeSnapshot()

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
        let coworkRecords = fm.fileExists(atPath: coworkSessionsDir) ? loadCoworkRecords(accountUuid: account) : []
        let hookEvents = loadHookEvents()
        let linkResolver = (home == NSHomeDirectory())
            ? DispatchLinkResolver.shared
            : DispatchLinkResolver(homeDirectory: home, snapshotTTL: 0)
        var pinnedParentIds = linkResolver.knownParentIds(for: .claude)
        // 同端原生主副关系（spawnedFrom / startChain）：将所有被引用的父会话 ID 纳入保留集，避免主会话空闲时副会话变孤儿
        for rec in records {
            if let pid = rec.parentLocalSessionId {
                pinnedParentIds.insert(pid)
            }
        }
        for cw in coworkRecords {
            if let pid = cw.parentSessionId {
                pinnedParentIds.insert(pid)
            }
        }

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

            let hook = rec.cliSessionId.flatMap { hookEvents[$0] }
                ?? hookEvents[rec.localSessionId]
                ?? reg.flatMap { hookEvents[$0.sessionId] }

            let wsName = rec.cwd.flatMap { URL(fileURLWithPath: $0).lastPathComponent.nilIfEmpty }
            let rawTitle = rec.title ?? reg?.name ?? wsName ?? "Claude 会话"
            let normTitle = Self.normalizeTitleForMatch(rawTitle)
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

            if isHookWaitingActive(hook, reg: reg, turnOpenSec: rec.turnOpenSec, lastTurnEdgeSec: rec.lastTurnEdgeSec), let hook {
                waiting = true
                reasons.append("hook event=\(hook.event) waitingFor=\(hook.waitingFor ?? "-")")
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

            let key = "claude:\(rec.localSessionId)"
            // 状态 2：回合已结束（非 busy、非 waiting），但会话进程仍存活且存在未完成的后台任务 / 子代理
            var activeBgTasks: [String] = []
            if !running && !waiting, let reg {
                let bgEntry = rec.cliSessionId.flatMap { jsonlBySessionId[$0] } ?? jsonlBySessionId[reg.sessionId]
                if let bgEntry {
                    let tasksDir = (tmpTasksBaseDir as NSString).appendingPathComponent("\(bgEntry.folder)/\(bgEntry.sessionId)/tasks")
                    activeBgTasks = Self.detectActiveBackgroundTasks(jsonlPath: bgEntry.fullPath, tasksDir: tasksDir)
                }
            }
            let isBackgroundRunning = !running && !waiting && !activeBgTasks.isEmpty
            if isBackgroundRunning {
                reasons.append("background tasks active (\(activeBgTasks.count)): \(activeBgTasks.prefix(3).joined(separator: ","))")
            }

            let effectiveRunning: Bool
            if running || isBackgroundRunning {
                receiptStore.recordRunningNow(key: key)
                effectiveRunning = true
            } else if !waiting && receiptStore.isWithinRunningGracePeriod(key: key, graceSeconds: 3.5) {
                effectiveRunning = true
                reasons.append("running grace")
            } else {
                receiptStore.clearRunning(key: key)
                effectiveRunning = false
            }

            // 未读（推断，经 P1-5 校准）：回合边沿晚于最后聚焦且非运行
            var unread = false
            if !effectiveRunning && !waiting {
                if rec.lastTurnEdgeSec > 0 && rec.lastTurnEdgeSec > rec.lastFocusedSec {
                    unread = true
                    reasons.append("lastTurnEdgeAt>lastFocusedAt")
                } else if liveSidebar?.isUnread == true {
                    unread = true
                    reasons.append("AX sidebar unread")
                }
            }

            let isPinnedParent = pinnedParentIds.contains(rec.localSessionId)
                || (rec.cliSessionId.map { pinnedParentIds.contains($0) } ?? false)
            let phase: SessionPhase
            if waiting {
                phase = .waitingInput
            } else if effectiveRunning {
                phase = .running
            } else if unread {
                phase = .completedUnread
            } else if isPinnedParent || (includeIdleHistory && idleKept < 25) {
                if !isPinnedParent { idleKept += 1 }
                phase = .idleRead
            } else {
                continue
            }

            let statusDetail = (rec.postSummary?["status_detail"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let needsAction = (rec.postSummary?["needs_action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var detailPreview: String?
            if waiting, let wf = reg?.waitingFor ?? hook?.waitingFor {
                detailPreview = "等待：\(wf)"
            } else if isBackgroundRunning {
                detailPreview = "后台任务运行中 (\(activeBgTasks.count))"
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
            // 统一使用 /code/continue?session=：Claude.app 的 /code/needs-input 仅检索 pendingToolPermissions 列表，
            // 对 AskUserQuestion / turnWrapUp.needsUser / Hook 等待处理会话会查不到并回退到 /new 新对话；
            // /code/continue 直接查全量未归档会话并支持独立窗口直聚焦，全状态均可精准命中。
            let deepLink = "claude://code/continue?session=\(rec.localSessionId)&source=spotlight"

            results.append(
                SessionItem(
                    key: key,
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
                    filterPageURL: "claude://code/main-window?source=desktop_action",
                    fallbackWebURL: nil,
                    explain: reasons.isEmpty ? "desktop record idle" : reasons.joined(separator: "; "),
                    hostPid: reg?.pid,
                    parentKey: rec.parentLocalSessionId.map { "claude:\($0)" },
                    aliasIds: rec.cliSessionId.map { [$0] },
                    statusLabelOverride: isBackgroundRunning ? "后台进行中" : nil
                )
            )
        }

        // 3b. P1-6 Cowork 会话（当前账号下 local-agent-mode-sessions，已过滤归档与 sessionType == "agent"）
        for cw in coworkRecords {
            let reg = regByHost[cw.sessionId] ?? cw.cliSessionId.flatMap { regBySession[$0] }
            if let reg { consumedRegistrySessions.insert(reg.sessionId) }
            let hook = cw.cliSessionId.flatMap { hookEvents[$0] } ?? hookEvents[cw.sessionId]

            var reasons: [String] = ["cowork"]
            var running = false
            var waiting = false

            if let reg {
                switch reg.status {
                case "busy":
                    running = true
                    reasons.append("registry pid=\(reg.pid) status=busy")
                case "waiting":
                    waiting = true
                    reasons.append("registry pid=\(reg.pid) status=waiting")
                default:
                    reasons.append("registry pid=\(reg.pid) status=\(reg.status)")
                }
            } else if claudeAppAlive && (cw.turnOpenSec > 0 || !cw.isAgentCompleted) {
                running = true
                reasons.append(cw.turnOpenSec > 0 ? "cowork turnOpenAt set" : "cowork isAgentCompleted=false")
            }
            if cw.hasPendingPerms {
                waiting = true
                reasons.append("cowork pendingToolPermissions")
            }
            if isHookWaitingActive(hook, reg: reg, turnOpenSec: cw.turnOpenSec, lastTurnEdgeSec: cw.lastTurnEdgeSec), let hook {
                waiting = true
                reasons.append("hook event=\(hook.event)")
            }

            let cwKey = "claude:cowork:\(cw.sessionId)"
            let effectiveCwRunning: Bool
            if running {
                receiptStore.recordRunningNow(key: cwKey)
                effectiveCwRunning = true
            } else if !waiting && receiptStore.isWithinRunningGracePeriod(key: cwKey, graceSeconds: 3.5) {
                effectiveCwRunning = true
                reasons.append("running grace")
            } else {
                receiptStore.clearRunning(key: cwKey)
                effectiveCwRunning = false
            }

            var unread = false
            if !effectiveCwRunning && !waiting && cw.lastTurnEdgeSec > 0 && cw.lastTurnEdgeSec > cw.lastFocusedSec {
                unread = true
                reasons.append("cowork lastTurnEdgeAt>lastFocusedAt")
            }

            let isPinnedCwParent = pinnedParentIds.contains(cw.sessionId)
                || (cw.cliSessionId.map { pinnedParentIds.contains($0) } ?? false)
            let phase: SessionPhase
            if waiting {
                phase = .waitingInput
            } else if effectiveCwRunning {
                phase = .running
            } else if unread {
                phase = .completedUnread
            } else if isPinnedCwParent || (includeIdleHistory && idleKept < 25) {
                if !isPinnedCwParent { idleKept += 1 }
                phase = .idleRead
            } else {
                continue
            }

            let wsName = cw.cwd.flatMap { URL(fileURLWithPath: $0).lastPathComponent.nilIfEmpty }
            let rawTitle = cw.title ?? reg?.name ?? wsName ?? "Claude Cowork"
            let updatedSec = max(cw.turnOpenSec, cw.lastActivitySec, cw.lastTurnEdgeSec, cw.createdAtSec)
            let lastUsedSec = max(updatedSec, cw.lastFocusedSec)
            results.append(
                SessionItem(
                    key: cwKey,
                    rawId: cw.sessionId,
                    provider: .claude,
                    title: TextSanitizer.cleanPreview(rawTitle, maxLength: 60),
                    subtitle: ["Cowork", wsName].compactMap { $0 }.joined(separator: " · "),
                    phase: phase,
                    updatedAt: Date(timeIntervalSince1970: updatedSec),
                    lastUsedAt: Date(timeIntervalSince1970: lastUsedSec),
                    lastUserInputAt: nil,
                    workspacePath: cw.cwd ?? reg?.cwd,
                    projectId: nil,
                    hostId: "cowork",
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: false,
                    isAutomation: false,
                    isMarkedUnread: unread,
                    deepLinkURL: nil,
                    filterPageURL: "claude://code/main-window?source=desktop_action",
                    fallbackWebURL: nil,
                    explain: reasons.joined(separator: "; "),
                    hostPid: reg?.pid,
                    parentKey: cw.parentSessionId.map { "claude:cowork:\($0)" },
                    aliasIds: cw.cliSessionId.map { [$0] }
                )
            )
        }

        // 4. 侧边栏中未落盘到 local_*.json 的会话（远端 / Web），完全以 Claude.app 自身 UI 为准
        var emittedKeyByNormTitle: [String: String] = [:]
        for item in results {
            let norm = Self.normalizeTitleForMatch(item.title)
            if !norm.isEmpty && emittedKeyByNormTitle[norm] == nil {
                emittedKeyByNormTitle[norm] = item.key
            }
        }
        for (normTitle, entry) in liveSnapshot.sidebarByTitle where !matchedLiveTitles.contains(normTitle) {
            let isAuthOnThis = liveSnapshot.mainPaneHasAuthButtons
                && (liveSnapshot.activeMainTitleNorm.map { normTitle == $0 || normTitle.contains($0) || $0.contains(normTitle) } ?? false)
            let isWaiting = entry.isWaiting || isAuthOnThis
            guard isWaiting || entry.isRunning || entry.isUnread else { continue }
            let phase: SessionPhase = isWaiting ? .waitingInput : (entry.isRunning ? .running : .completedUnread)
            let subText = isWaiting ? "Claude Desktop · 等待处理" : (entry.isRunning ? "Claude Desktop · 运行中" : "Claude Desktop · 未读回复")
            let resolvedParentKey: String? = entry.spawnedFromTitle.flatMap { parentRaw in
                let parentNorm = Self.normalizeTitleForMatch(parentRaw)
                return parentNorm.isEmpty ? nil : emittedKeyByNormTitle[parentNorm]
            }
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
                    filterPageURL: "claude://code/main-window?source=desktop_action",
                    fallbackWebURL: nil,
                    explain: "AX sidebar only (no local record)",
                    parentKey: resolvedParentKey
                )
            )
        }

        // 5. 纯 CLI 会话：以注册表为主键，只显示运行 / 后台进行中 / 等待（纯 CLI 无原生未读，不造未读）
        for reg in regBySession.values where !consumedRegistrySessions.contains(reg.sessionId) {
            if reg.entrypoint == "claude-desktop" && managedCliIds.contains(reg.sessionId) { continue }
            let hook = hookEvents[reg.sessionId]
            let hookWaiting = isHookWaitingActive(hook, reg: reg, turnOpenSec: 0, lastTurnEdgeSec: 0)
            let phase: SessionPhase
            var cliExplain = "CLI registry pid=\(reg.pid) status=\(reg.status) entrypoint=\(reg.entrypoint ?? "-")"
            var activeBgTasks: [String] = []
            var isCliBgRunning = false
            if hookWaiting || reg.status == "waiting" {
                phase = .waitingInput
                if let hook, hookWaiting { cliExplain += "; hook=\(hook.event)" }
            } else if reg.status == "busy" {
                phase = .running
            } else {
                if let entry = jsonlBySessionId[reg.sessionId] {
                    let tasksDir = (tmpTasksBaseDir as NSString).appendingPathComponent("\(entry.folder)/\(entry.sessionId)/tasks")
                    activeBgTasks = Self.detectActiveBackgroundTasks(jsonlPath: entry.fullPath, tasksDir: tasksDir)
                }
                if !activeBgTasks.isEmpty {
                    phase = .running
                    isCliBgRunning = true
                    cliExplain += "; background tasks active (\(activeBgTasks.count)): \(activeBgTasks.prefix(3).joined(separator: ","))"
                } else {
                    let isPinnedReg = pinnedParentIds.contains(reg.sessionId)
                        || (reg.hostSessionId.map { pinnedParentIds.contains($0) } ?? false)
                    guard includeIdleHistory || isPinnedReg else { continue }
                    phase = .idleRead
                }
            }
            let tail = jsonlBySessionId[reg.sessionId].flatMap { readTailAndParse(path: $0.fullPath, maxBytes: 32_768) }
            let cwd = reg.cwd ?? tail?.cwd
            let wsName = cwd.flatMap { URL(fileURLWithPath: $0).lastPathComponent.nilIfEmpty }
            let title = reg.name ?? tail?.title ?? wsName ?? "Claude CLI 会话"
            let detail: String?
            if phase == .waitingInput {
                detail = (reg.waitingFor ?? hook?.waitingFor).map { "等待：\($0)" }
            } else if isCliBgRunning {
                detail = "后台任务运行中 (\(activeBgTasks.count))"
            } else {
                detail = tail?.preview
            }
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
                    explain: cliExplain,
                    hostPid: reg.pid,
                    statusLabelOverride: isCliBgRunning ? "后台进行中" : nil
                )
            )
            consumedRegistrySessions.insert(reg.sessionId)
        }

        // 6. 历史纯 CLI 会话（无存活进程）：只进「最近」列表，或作为已知派发父节点保留
        let historyCandidates = jsonlBySessionId.values
            .filter { !managedCliIds.contains($0.sessionId) && !consumedRegistrySessions.contains($0.sessionId) }
            .sorted { $0.mtimeSec > $1.mtimeSec }
        let selectedHistory: [JsonlFileEntry]
        if includeIdleHistory {
            let top20 = Array(historyCandidates.prefix(20))
            let topIds = Set(top20.map(\.sessionId))
            let extraPinned = historyCandidates.filter { pinnedParentIds.contains($0.sessionId) && !topIds.contains($0.sessionId) }
            selectedHistory = top20 + extraPinned
        } else if !pinnedParentIds.isEmpty {
            selectedHistory = historyCandidates.filter { pinnedParentIds.contains($0.sessionId) }
        } else {
            selectedHistory = []
        }
        for cand in selectedHistory {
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

        let actionable = results.filter { $0.phase.isActionable }
        let idleAll = results.filter { !$0.phase.isActionable }
            .sorted { $0.lastUsedAt > $1.lastUsedAt }
        let idleTop = Array(idleAll.prefix(25))
        let idleTopKeys = Set(idleTop.map(\.key))
        let extraPinnedIdle = idleAll.filter { item in
            guard !idleTopKeys.contains(item.key) else { return false }
            if pinnedParentIds.contains(item.rawId) { return true }
            return item.aliasIds?.contains(where: { pinnedParentIds.contains($0) }) ?? false
        }
        return actionable + idleTop + extraPinnedIdle
    }

    // MARK: - 实时 Claude.app 侧边栏 AXLink 与命令授权按钮检测（3.0s TTL 缓存，单次最多扫 450 节点）

    struct LiveSidebarEntry: Equatable {
        let pureTitle: String
        var isWaiting = false
        var isRunning = false
        var isUnread = false
        var spawnedFromTitle: String? = nil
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
                        snapshot.activeMainTitleNorm = Self.normalizeTitleForMatch(cleaned)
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
                        let parsed = Self.parseSidebarLinkTitle(rawTitle)
                        if !parsed.pureTitle.isEmpty {
                            let norm = Self.normalizeTitleForMatch(parsed.pureTitle)
                            if var existing = snapshot.sidebarByTitle[norm] {
                                existing.isWaiting = existing.isWaiting || parsed.isWaiting
                                existing.isRunning = existing.isRunning || parsed.isRunning
                                existing.isUnread = existing.isUnread || parsed.isUnread
                                if existing.spawnedFromTitle == nil {
                                    existing.spawnedFromTitle = parsed.spawnedFromTitle
                                }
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
                            snapshot.activeMainTitleNorm = Self.normalizeTitleForMatch(headingText)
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

    private static let sidebarWaitingSuffixes = [
        "需要您的输入", "需要用户输入", "需要输入", "等待批准", "等待授权", "请求权限",
        "Needs your input", "Needs user input", "Needs input", "Waiting for you", "Approval required"
    ]
    private static let sidebarRunningSuffixes = ["运行中", "思考中", "Running", "Thinking"]
    private static let sidebarUnreadSuffixes = ["未读回复", "未读", "Unread reply", "Unread"]

    /// 解析 Claude Desktop 侧边栏 AXLink 标题：
    /// 1) 剥离末尾状态标签（未读回复 / 需要您的输入 / 运行中 等）
    /// 2) 剥离同端副会话来源标签（如 `由 Claude 从 <父标题> 发起`、`Started by Claude from <parent>`），
    ///    确保纯标题可与本地 `local_*.json` 精确对齐，避免副会话被误判为无本地记录的顶级会话。
    static func parseSidebarLinkTitle(_ raw: String) -> LiveSidebarEntry {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var isWaiting = false
        var isRunning = false
        var isUnread = false

        var stripped = true
        while stripped {
            stripped = false
            for suffix in sidebarWaitingSuffixes {
                if let next = stripStatusSuffix(text, suffix: suffix) {
                    text = next
                    isWaiting = true
                    stripped = true
                    break
                }
            }
            if stripped { continue }
            for suffix in sidebarRunningSuffixes {
                if let next = stripStatusSuffix(text, suffix: suffix) {
                    text = next
                    isRunning = true
                    stripped = true
                    break
                }
            }
            if stripped { continue }
            for suffix in sidebarUnreadSuffixes {
                if let next = stripStatusSuffix(text, suffix: suffix) {
                    text = next
                    isUnread = true
                    stripped = true
                    break
                }
            }
        }

        let (pureTitle, spawnedFrom) = stripSpawnedFromSuffix(text)
        return LiveSidebarEntry(
            pureTitle: pureTitle,
            isWaiting: isWaiting,
            isRunning: isRunning,
            isUnread: isUnread,
            spawnedFromTitle: spawnedFrom
        )
    }

    /// 剥离末尾的副会话来源描述：
    /// - 中文：` 由 Claude 从 <父会话名> 发起`（兼容繁中 `發起`）
    /// - 英文：` Started by Claude from <parent>` / ` Spawned by Claude from <parent>` / ` Created by Claude from <parent>`
    private static func stripSpawnedFromSuffix(_ text: String) -> (pureTitle: String, parentTitle: String?) {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·,，"))
        // 1. 中文格式：`<标题> 由 Claude 从 <父标题> 发起`
        if text.hasSuffix("发起") || text.hasSuffix("發起") {
            let markers = [" 由 Claude 从 ", " 由 Claude 從 ", " 由 claude 从 ", " 由 claude 從 "]
            for marker in markers {
                if let range = text.range(of: marker, options: [.backwards, .caseInsensitive]) {
                    let prefix = String(text[..<range.lowerBound]).trimmingCharacters(in: trimChars)
                    if !prefix.isEmpty {
                        let parentPart = String(text[range.upperBound..<text.index(text.endIndex, offsetBy: -2)])
                            .trimmingCharacters(in: trimChars)
                        return (prefix, parentPart.isEmpty ? nil : parentPart)
                    }
                }
            }
        }
        // 2. 英文格式：`<title> Started by Claude from <parent>` 等
        let enMarkers = [
            " started by claude from ",
            " spawned by claude from ",
            " created by claude from "
        ]
        for marker in enMarkers {
            if let range = text.range(of: marker, options: [.backwards, .caseInsensitive]) {
                let prefix = String(text[..<range.lowerBound]).trimmingCharacters(in: trimChars)
                if !prefix.isEmpty {
                    let parentPart = String(text[range.upperBound...]).trimmingCharacters(in: trimChars)
                    return (prefix, parentPart.isEmpty ? nil : parentPart)
                }
            }
        }
        return (text, nil)
    }

    private static func stripStatusSuffix(_ text: String, suffix: String) -> String? {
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

    private static func normalizeTitleForMatch(_ raw: String) -> String {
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

    // MARK: - 后台任务 / 异步子代理活跃检测（区分「回合结束但后台进行中」与「真正完成」）

    private static let bgCmdIdRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"Command running in background with ID:\s*([A-Za-z0-9_-]+)"#, options: [])
    }()
    private static let bgAgentIdRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"agentId:\s*([A-Za-z0-9_-]+)"#, options: [])
    }()
    private static let taskNotifIdRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"<task-id>([A-Za-z0-9_-]+)</task-id>"#, options: [])
    }()
    private static let taskNotifStatusRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"<status>([A-Za-z0-9_-]+)</status>"#, options: [])
    }()
    private static let taskStoppedIdRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"(?:Successfully stopped task|No task found with ID):\s*([A-Za-z0-9_-]+)"#, options: [.caseInsensitive])
    }()

    /// 解析会话 jsonl 尾部（StatFileCache 缓存）并与 `/private/tmp/claude-<uid>/<proj>/<sid>/tasks/*.output` 交叉核对，
    /// 返回当前已启动但尚未收到 `<task-notification>` 或 `TaskStop` 结束信号的后台任务 ID 列表。
    static func detectActiveBackgroundTasks(jsonlPath: String, tasksDir: String?) -> [String] {
        let openFromLog = bgTasksCache.getOrParse(path: jsonlPath) {
            parseOpenBackgroundTasksFromLog(path: jsonlPath)
        } ?? []
        guard !openFromLog.isEmpty else { return [] }

        guard let tasksDir, !tasksDir.isEmpty else {
            return openFromLog
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: tasksDir, isDirectory: &isDir), isDir.boolValue else {
            return openFromLog
        }
        // 当 tasks 目录存在时，确认对应的 <taskId>.output 文件存在（允许软链接）
        let fm = FileManager.default
        return openFromLog.filter { taskId in
            let outPath = (tasksDir as NSString).appendingPathComponent("\(taskId).output")
            return fm.fileExists(atPath: outPath) || (try? fm.attributesOfItem(atPath: outPath)) != nil
        }
    }

    private static func parseOpenBackgroundTasksFromLog(path: String) -> [String] {
        guard let text = FileLockProbe.readTail(path: path, maxBytes: 1_500_000), !text.isEmpty else {
            return []
        }
        guard text.contains("backgroundTaskId")
                || text.contains("Command running in background with ID:")
                || text.contains("Async agent launched successfully") else {
            return []
        }

        var openOrder: [String] = []
        var openSet = Set<String>()

        func markStarted(_ id: String) {
            guard !id.isEmpty else { return }
            if openSet.insert(id).inserted {
                openOrder.append(id)
            }
        }
        func markFinished(_ id: String) {
            guard !id.isEmpty else { return }
            if openSet.remove(id) != nil {
                openOrder.removeAll { $0 == id }
            }
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            let hasStartHint = line.contains("backgroundTaskId")
                || line.contains("Command running in background with ID:")
                || line.contains("Async agent launched successfully")
            let hasNotifHint = line.contains("<task-notification>") && line.contains("<task-id>")
            let hasStopHint = line.contains("Successfully stopped task:")
                || line.contains("No task found with ID:")
                || (line.contains("\"toolUseResult\"") && line.contains("\"task_id\""))
            guard hasStartHint || hasNotifHint || hasStopHint else { continue }

            // 1. 优先处理 JSON 结构化字段 toolUseResult（启动 backgroundTaskId / 终止 TaskStop task_id）
            if (hasStartHint || hasStopHint),
               let data = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tur = obj["toolUseResult"] as? [String: Any] {
                if hasStartHint,
                   let bgId = (tur["backgroundTaskId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !bgId.isEmpty {
                    markStarted(bgId)
                }
                if hasStopHint,
                   let stopId = (tur["task_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !stopId.isEmpty {
                    let msg = ((tur["message"] as? String) ?? "").lowercased()
                    let status = ((tur["status"] as? String) ?? "").lowercased()
                    let isStopped = msg.contains("successfully stopped")
                        || msg.contains("stopped task")
                        || msg.contains("not running")
                        || msg.contains("already stopped")
                        || msg.contains("already completed")
                        || status == "stopped"
                        || status == "killed"
                        || status == "completed"
                        || status == "failed"
                    if isStopped {
                        markFinished(stopId)
                    }
                }
            }

            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)

            if line.contains("Command running in background with ID:") {
                for m in bgCmdIdRegex.matches(in: line, options: [], range: fullRange) where m.numberOfRanges >= 2 {
                    markStarted(nsLine.substring(with: m.range(at: 1)))
                }
            }
            if line.contains("Async agent launched successfully") {
                for m in bgAgentIdRegex.matches(in: line, options: [], range: fullRange) where m.numberOfRanges >= 2 {
                    markStarted(nsLine.substring(with: m.range(at: 1)))
                }
            }
            if hasStopHint {
                for m in taskStoppedIdRegex.matches(in: line, options: [], range: fullRange) where m.numberOfRanges >= 2 {
                    markFinished(nsLine.substring(with: m.range(at: 1)))
                }
            }
            if hasNotifHint {
                var isStillRunning = false
                if let sm = taskNotifStatusRegex.firstMatch(in: line, options: [], range: fullRange), sm.numberOfRanges >= 2 {
                    let status = nsLine.substring(with: sm.range(at: 1)).lowercased()
                    if status == "running" || status == "in_progress" {
                        isStillRunning = true
                    }
                }
                if !isStillRunning {
                    for m in taskNotifIdRegex.matches(in: line, options: [], range: fullRange) where m.numberOfRanges >= 2 {
                        markFinished(nsLine.substring(with: m.range(at: 1)))
                    }
                }
            }
        }
        return openOrder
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

    // MARK: - P1-5 校准工具（输出三源原始字段 + 推断 phase，供对照 Claude 侧栏验证）

    func calibrateReport() -> String {
        let account = currentAccountUuid()
        let registry = loadRegistry()
        var regByHost: [String: RegistryEntry] = [:]
        var regBySession: [String: RegistryEntry] = [:]
        for e in registry {
            if let h = e.hostSessionId { regByHost[h] = e }
            regBySession[e.sessionId] = e
        }
        let (records, _) = loadDesktopRecords(accountUuid: account)
        let cowork = loadCoworkRecords(accountUuid: account)
        let hooks = loadHookEvents()
        let live = scanLiveClaudeWindow()
        let collected = collect(frontmostBundleId: nil, preferences: AppPreferences.shared, includeIdleHistory: true) ?? []
        let byRawId = Dictionary(uniqueKeysWithValues: collected.map { ($0.rawId, $0) })

        let df = ISO8601DateFormatter()
        func fmt(_ sec: TimeInterval) -> String {
            sec > 0 ? df.string(from: Date(timeIntervalSince1970: sec)) : "-"
        }

        var lines: [String] = []
        lines.append("=== SessionIsland --calibrate-claude ===")
        lines.append("accountUuid (lastKnownAccountUuid only): \(account ?? "<none>")")
        lines.append("registry(alive interactive): \(registry.count) | desktop(unarchived): \(records.count) | cowork: \(cowork.count) | hooks: \(hooks.count) | axSidebarRows: \(live.sidebarByTitle.count) | axMainAuth: \(live.mainPaneHasAuthButtons)")
        lines.append("")

        lines.append("--- Desktop Sessions (top 20) ---")
        for rec in records.prefix(20) {
            let reg = regByHost[rec.localSessionId] ?? rec.cliSessionId.flatMap { regBySession[$0] }
            let hook = rec.cliSessionId.flatMap { hooks[$0] } ?? hooks[rec.localSessionId] ?? reg.flatMap { hooks[$0.sessionId] }
            let rawTitle = rec.title ?? reg?.name ?? "<untitled>"
            let norm = Self.normalizeTitleForMatch(rawTitle)
            let sb = live.sidebarByTitle[norm]
            let item = byRawId[rec.localSessionId]
            let phaseStr = item?.phase.rawValue ?? "filtered"
            let explain = item?.explain ?? "-"
            let regStr = reg.map { "pid=\($0.pid) \($0.status)/\($0.waitingFor ?? "-")" } ?? "none"
            let hookStr = hook.map { "\($0.event)(waiting=\($0.waiting))" } ?? "none"
            let axStr = sb.map { "w=\($0.isWaiting) r=\($0.isRunning) u=\($0.isUnread)" } ?? "none"
            lines.append("[\(phaseStr.padding(toLength: 15, withPad: " ", startingAt: 0))] \(rec.localSessionId) | \(rawTitle.prefix(36))")
            lines.append("    reg=\(regStr) | hook=\(hookStr) | ax=\(axStr)")
            lines.append("    turnOpen=\(fmt(rec.turnOpenSec)) | turnEdge=\(fmt(rec.lastTurnEdgeSec)) | focused=\(fmt(rec.lastFocusedSec)) | needsUser=\(rec.needsUser ?? "-") | awaiting=\(rec.interruptedAwaitingPerson)")
            lines.append("    explain: \(explain)")
        }

        if !cowork.isEmpty {
            lines.append("")
            lines.append("--- Cowork Sessions (\(cowork.count)) ---")
            for cw in cowork.prefix(10) {
                let item = byRawId[cw.sessionId]
                lines.append("[\((item?.phase.rawValue ?? "filtered").padding(toLength: 15, withPad: " ", startingAt: 0))] \(cw.sessionId) | \((cw.title ?? "<untitled>").prefix(36)) | agentDone=\(cw.isAgentCompleted) | turnOpen=\(fmt(cw.turnOpenSec)) | explain=\(item?.explain ?? "-")")
            }
        }

        let cliOnly = registry.filter { reg in
            !records.contains(where: { $0.localSessionId == reg.hostSessionId || $0.cliSessionId == reg.sessionId })
        }
        if !cliOnly.isEmpty {
            lines.append("")
            lines.append("--- Pure CLI Sessions (\(cliOnly.count)) ---")
            for reg in cliOnly {
                let item = byRawId[reg.sessionId]
                lines.append("[\((item?.phase.rawValue ?? "idleRead").padding(toLength: 15, withPad: " ", startingAt: 0))] \(reg.sessionId) | pid=\(reg.pid) status=\(reg.status) waitingFor=\(reg.waitingFor ?? "-") entrypoint=\(reg.entrypoint ?? "-")")
            }
        }

        return lines.joined(separator: "\n")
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
