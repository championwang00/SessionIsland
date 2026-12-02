import Foundation

struct DeepSeekProvider {
    private let dshDir: String
    private let workspaceJSONPath: String
    private let projCacheSessionsDir: String
    private let rawSessionsDir: String

    init(homeDirectory: String = NSHomeDirectory()) {
        self.dshDir = (homeDirectory as NSString).appendingPathComponent(".dsh")
        self.workspaceJSONPath = (dshDir as NSString).appendingPathComponent("storages/workspace.json")
        self.projCacheSessionsDir = (dshDir as NSString).appendingPathComponent("storages/session_projcache/sessions")
        self.rawSessionsDir = (dshDir as NSString).appendingPathComponent("sessions")
    }

    var watchPaths: [String] {
        [workspaceJSONPath, projCacheSessionsDir]
    }

    func collect(frontmostBundleId: String?, preferences: AppPreferences, includeIdleHistory: Bool) -> [SessionItem]? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: projCacheSessionsDir) else { return [] }

        let wsMeta = parseWorkspaceMetadata()
        let lockMap = buildSessionLockMap()

        guard let files = try? fm.contentsOfDirectory(atPath: projCacheSessionsDir) else {
            return nil
        }

        let now = Date().timeIntervalSince1970
        let receiptStore = ViewReceiptStore.shared
        let isClientFrontmost = (frontmostBundleId == SessionProviderKind.deepseek.bundleIdentifier)

        var results: [SessionItem] = []

        for fileName in files where fileName.hasSuffix(".json") {
            let sessionId = String(fileName.dropLast(5))
            if wsMeta.archivedSessionIds.contains(sessionId) { continue }

            let fullPath = (projCacheSessionsDir as NSString).appendingPathComponent(fileName)
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: fullPath)),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let record = root["record"] as? [String: Any],
                  let rows = record["rows"] as? [String: Any] else {
                continue
            }

            let isBlank = ((rows["sessionListMetadata"] as? [String: Any])?["val"] as? [String: Any])?["blank"] as? Bool ?? false
            if isBlank { continue }

            let titleVal = (rows["title"] as? [String: Any])?["val"] as? String
            let firstInputText = (((rows["titleInput"] as? [String: Any])?["val"] as? [String: Any])?["first"] as? [String: Any])?["text"] as? String
            let rawTitle = (titleVal?.isEmpty == false ? titleVal : nil) ?? firstInputText ?? "DeepSeek 会话"
            let title = TextSanitizer.cleanPreview(rawTitle, maxLength: 60)

            let cwd = (rows["workingDirectory"] as? [String: Any])?["val"] as? String
                ?? wsMeta.sessionToWorkspacePath[sessionId]

            let turnVal = (rows["turnBoundary"] as? [String: Any])?["val"] as? [String: Any]
            let openTurnSeq = turnVal?["openTurnStartSeq"]
            let hasOpenTurn = openTurnSeq != nil && !(openTurnSeq is NSNull)
            let lastStepKind = (turnVal?["lastStepBoundary"] as? [String: Any])?["kind"] as? String
            let planVal = (rows["plan"] as? [String: Any])?["val"] as? [String: Any]
            let planRunning = planVal?["running"]
            let planWanted = planVal?["wanted"]
            let isPlanRunning = planRunning != nil && !(planRunning is NSNull)
            let isPlanWanted = planWanted != nil && !(planWanted is NSNull)

            let activeQuestions = ((((rows["userQuestions"] as? [String: Any])?["val"] as? [String: Any])?["questions"] as? [String: Any])?["active"] as? [Any]) ?? []
            let isWaitingInput = !activeQuestions.isEmpty || isPlanWanted

            let isLocked = lockMap[sessionId] ?? false
            let rawRunning = hasOpenTurn || (lastStepKind == "start") || isPlanRunning

            let timeVal = (rows["timeContext"] as? [String: Any])?["val"] as? [String: Any]
            let lastMsgMs = (timeVal?["lastMessageTime"] as? Double)
                ?? (FileLockProbe.modificationDate(of: fullPath)?.timeIntervalSince1970 ?? 0) * 1000.0
            let lastPromptMs = ((rows["sessionListMetadata"] as? [String: Any])?["val"] as? [String: Any])?["lastPromptAt"] as? Double ?? 0

            let lastMsgSec = lastMsgMs > 100_000_000_000 ? lastMsgMs / 1000.0 : lastMsgMs
            let lastPromptSec = lastPromptMs > 100_000_000_000 ? lastPromptMs / 1000.0 : lastPromptMs
            let age = now - lastMsgSec

            let key = "deepseek:\(sessionId)"
            if isClientFrontmost && isLocked && !isWaitingInput && !rawRunning {
                receiptStore.markAcknowledged(key: key, at: lastMsgSec)
            }

            let localAck = receiptStore.localAckTime(for: key)
            let baseline = receiptStore.registerBaselineIfNeeded(key: key, updatedAt: lastMsgSec, autoAckIfOlderThan: 7200)
            let effectiveAck = max(localAck, baseline)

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

            let withinLookback = age <= preferences.lookbackSeconds
            let hasNewResponse = lastMsgSec > lastPromptSec + 1.0

            let phase: SessionPhase
            if isWaitingInput {
                phase = .waitingInput
            } else if effectiveRunning {
                phase = .running
            } else if withinLookback && age <= 7200 && hasNewResponse && lastMsgSec > effectiveAck + 2.0 && !(isClientFrontmost && isLocked) {
                phase = .completedUnread
            } else if includeIdleHistory {
                phase = .idleRead
            } else {
                continue
            }

            var metaParts: [String] = []
            if let wsTitle = wsMeta.sessionToWorkspaceTitle[sessionId] ?? (cwd.map { URL(fileURLWithPath: $0).lastPathComponent }) {
                metaParts.append(wsTitle)
            }
            if let turns = ((rows["turnOutline"] as? [String: Any])?["val"] as? [String: Any])?["turns"] as? [[String: Any]],
               let lastTurn = turns.last {
                let resp = (lastTurn["response"] as? String) ?? (lastTurn["prompt"] as? String) ?? ""
                let cleanResp = TextSanitizer.cleanPreview(resp, maxLength: 85)
                if !cleanResp.isEmpty && cleanResp != title {
                    metaParts.append(cleanResp)
                }
            }

            let lastUsedSec = max(lastMsgSec, lastPromptSec)

            results.append(
                SessionItem(
                    key: key,
                    rawId: sessionId,
                    provider: .deepseek,
                    title: title,
                    subtitle: metaParts.isEmpty ? "DeepSeek Harness" : metaParts.joined(separator: " · "),
                    phase: phase,
                    updatedAt: Date(timeIntervalSince1970: lastMsgSec),
                    lastUsedAt: Date(timeIntervalSince1970: lastUsedSec),
                    lastUserInputAt: lastPromptSec > 0 ? Date(timeIntervalSince1970: lastPromptSec) : nil,
                    workspacePath: cwd,
                    projectId: nil,
                    hostId: nil,
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: isClientFrontmost && isLocked,
                    isAutomation: false,
                    isMarkedUnread: false,
                    deepLinkURL: "dsh://open",
                    filterPageURL: "dsh://open",
                    fallbackWebURL: nil
                )
            )
        }

        let actionable = results.filter { $0.phase.isActionable }
        let idle = results.filter { !$0.phase.isActionable }.sorted { $0.lastUsedAt > $1.lastUsedAt }.prefix(20)
        return actionable + idle
    }

    private struct WorkspaceMeta {
        var archivedSessionIds = Set<String>()
        var sessionToWorkspacePath: [String: String] = [:]
        var sessionToWorkspaceTitle: [String: String] = [:]
    }

    private func parseWorkspaceMetadata() -> WorkspaceMeta {
        var meta = WorkspaceMeta()
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: workspaceJSONPath)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return meta
        }

        if let global = json["global"] as? [String: Any],
           let archived = global["archivedSessionIds"] as? [String] {
            meta.archivedSessionIds = Set(archived)
        }

        if let tables = json["tables"] as? [String: Any],
           let workspaces = tables["workspaces"] as? [String: Any] {
            for (_, wsObj) in workspaces {
                guard let ws = wsObj as? [String: Any] else { continue }
                let path = ws["path"] as? String
                let title = ws["title"] as? String
                let sids = (ws["sessionIds"] as? [String]) ?? []
                for sid in sids {
                    if let path { meta.sessionToWorkspacePath[sid] = path }
                    if let title { meta.sessionToWorkspaceTitle[sid] = title }
                }
            }
        }
        return meta
    }

    /// R5：不再对 session.lock 做 flock 探测；改用 libproc 读取 DeepSeek 进程当前打开的 session.lock 路径
    /// 目录名形如 `session-<uuid>`，projcache 文件名为 `<uuid>.json`，两种 key 都登记
    private func buildSessionLockMap() -> [String: Bool] {
        let open = ProcessFDScanner.openFiles(
            bundleIdentifier: SessionProviderKind.deepseek.bundleIdentifier,
            fallbackAppPath: SessionProviderKind.deepseek.appPath,
            underDirectory: rawSessionsDir,
            suffix: "/session.lock"
        )
        var map: [String: Bool] = [:]
        for path in open {
            let dirName = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            map[dirName] = true
            if dirName.hasPrefix("session-") {
                map[String(dirName.dropFirst("session-".count))] = true
            }
        }
        return map
    }
}
