import AppKit
import ApplicationServices
import Foundation

struct GrokBotProvider: Sendable {
    private let persistenceDir: String
    private let enableLiveAX: Bool

    private static let liveCacheLock = NSLock()
    private static var cachedLiveSidebarMap: [String: LiveSidebarEntry] = [:]
    private static var cachedLiveSidebarAt: TimeInterval = 0
    private static var axObserverActive: Bool = false
    private static let fallbackSidebarCacheTTL: TimeInterval = 4.5
    private static let observerSidebarCacheTTL: TimeInterval = 30.0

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

    init(homeDirectory: String = NSHomeDirectory(), enableLiveAX: Bool = true) {
        self.persistenceDir = (homeDirectory as NSString)
            .appendingPathComponent("Library/Application Support/Grok Bot/sand-client-persistence")
        self.enableLiveAX = enableLiveAX
    }

    var watchPaths: [String] {
        [persistenceDir]
    }

    private static let selectionCache = StatFileCache<String>(maxEntries: 16)
    private static let rosterCache = StatFileCache<[[String: Any]]>(maxEntries: 16)
    private static let replicaCache = StatFileCache<RawReplicaTail>(maxEntries: 256)

    private struct RawReplicaTail {
        var isStreaming = false
        var lastEntryTsSec: TimeInterval = 0
        var isWidgetSendMessage = false
        var isUserRole = false
        var lastText: String?
    }

    private struct LiveSidebarEntry {
        let rawName: String
        var isWorking: Bool
        var isBlocked: Bool
        var isUnread: Bool
        var previewText: String?
    }

    func collect(frontmostBundleId: String?, preferences: AppPreferences, includeIdleHistory: Bool) -> [SessionItem]? {
        let fm = FileManager.default
        let liveSidebarMap = enableLiveAX ? scanLiveSidebarStates() : [:]

        if !fm.fileExists(atPath: persistenceDir) {
            return buildFallbackLiveOnlyItems(from: liveSidebarMap, matchedKeys: [], isClientFrontmost: frontmostBundleId == SessionProviderKind.grokBot.bundleIdentifier)
        }

        guard let files = try? fm.contentsOfDirectory(atPath: persistenceDir) else {
            return nil
        }

        var rosterCandidates: [(prefix: String, path: String, mtime: TimeInterval)] = []
        var decodedEntries: [(key: String, path: String)] = []

        for fn in files where fn.hasSuffix(".blob") {
            guard let key = decodeBase32Key(fn) else { continue }
            let fullPath = (persistenceDir as NSString).appendingPathComponent(fn)
            decodedEntries.append((key: key, path: fullPath))
            if let range = key.range(of: ".roster.last-roster") {
                let prefix = String(key[..<range.lowerBound])
                let mtime = FileLockProbe.modificationDate(of: fullPath)?.timeIntervalSince1970 ?? 0
                rosterCandidates.append((prefix: prefix, path: fullPath, mtime: mtime))
            }
        }

        guard let activeRoster = rosterCandidates.max(by: { $0.mtime < $1.mtime }) else {
            return buildFallbackLiveOnlyItems(from: liveSidebarMap, matchedKeys: [], isClientFrontmost: frontmostBundleId == SessionProviderKind.grokBot.bundleIdentifier)
        }

        let accountPrefix = activeRoster.prefix
        var selectedAgentId: String?
        var replicaPaths: [String: String] = [:]

        let selectionSuffix = "\(accountPrefix).selection.last-agent"
        let replicaPrefix = "\(accountPrefix).transcript.replicas."

        for item in decodedEntries {
            if item.key == selectionSuffix {
                selectedAgentId = Self.selectionCache.getOrParse(path: item.path) {
                    guard let data = try? Data(contentsOf: URL(fileURLWithPath: item.path)),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let val = obj["value"] as? [String: Any],
                          let aid = val["agentId"] as? String, !aid.isEmpty else {
                        return nil
                    }
                    return aid
                }
            } else if item.key.hasPrefix(replicaPrefix) {
                let agentId = String(item.key.dropFirst(replicaPrefix.count))
                if !agentId.isEmpty {
                    replicaPaths[agentId] = item.path
                }
            }
        }

        guard let rows = Self.rosterCache.getOrParse(path: activeRoster.path, parse: {
            guard let rosterData = try? Data(contentsOf: URL(fileURLWithPath: activeRoster.path)),
                  let rosterObj = try? JSONSerialization.jsonObject(with: rosterData) as? [String: Any],
                  let rosterVal = rosterObj["value"] as? [String: Any],
                  let rows = rosterVal["rows"] as? [[String: Any]] else {
                return nil
            }
            return rows
        }) else {
            return nil
        }

        struct CandidateRow {
            let id: String
            let rawName: String
            let normKey: String
            let row: [String: Any]
            let activitySec: TimeInterval
            let viewedSec: TimeInterval
            let lastUsedSec: TimeInterval
            let hasNativeUnread: Bool
        }

        var candidates: [CandidateRow] = []
        for row in rows {
            if (row["isHiddenFromSidebar"] as? Bool) == true { continue }
            if (row["isRemovedFromSidebar"] as? Bool) == true { continue }
            guard let id = row["id"] as? String, !id.isEmpty else { continue }

            let lastActivityMs = (row["lastActivityAt"] as? Double) ?? 0
            let updatedMs = (row["updatedAt"] as? Double) ?? 0
            let lastViewedMs = (row["lastViewedAt"] as? Double) ?? 0
            let hasLastEntry = row["lastEntry"] != nil && !(row["lastEntry"] is NSNull)
            if lastActivityMs <= 0 && !hasLastEntry { continue }

            let nameStr = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let titleStr = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawName = !nameStr.isEmpty ? nameStr : (!titleStr.isEmpty ? titleStr : "Grok Bot 会话")

            let activitySec = normalizeEpochSeconds(lastActivityMs > 0 ? lastActivityMs : updatedMs)
            let viewedSec = normalizeEpochSeconds(lastViewedMs)
            let lastUsedSec = max(activitySec, viewedSec)
            let hasNativeUnread = (row["hasUnread"] as? Bool == true)
                || ((row["unreadCount"] as? Int ?? 0) > 0)
                || ((row["unreadThreadCount"] as? Int ?? 0) > 0)

            candidates.append(
                CandidateRow(
                    id: id,
                    rawName: rawName,
                    normKey: normalizeBotKey(rawName),
                    row: row,
                    activitySec: activitySec,
                    viewedSec: viewedSec,
                    lastUsedSec: lastUsedSec,
                    hasNativeUnread: hasNativeUnread
                )
            )
        }

        candidates.sort { $0.lastUsedSec > $1.lastUsedSec }

        let now = Date().timeIntervalSince1970
        let receiptStore = ViewReceiptStore.shared
        let isClientFrontmost = (frontmostBundleId == SessionProviderKind.grokBot.bundleIdentifier)
        let rosterMtime = FileLockProbe.modificationDate(of: activeRoster.path)?.timeIntervalSince1970 ?? 0

        var results: [SessionItem] = []
        var matchedLiveKeys = Set<String>()
        var idleCount = 0

        for (index, cand) in candidates.enumerated() {
            let id = cand.id
            let key = "grokBot:\(id)"

            let liveEntry = liveSidebarMap[cand.normKey]
            if liveEntry != nil {
                matchedLiveKeys.insert(cand.normKey)
            }

            let row = cand.row
            let awaitingObj = row["awaitingUserResponse"]
            let hasAwaiting = (awaitingObj != nil && !(awaitingObj is NSNull))
            let hasLiveAttention = (liveEntry?.isWorking == true)
                || (liveEntry?.isBlocked == true)
                || (liveEntry?.isUnread == true)

            if index >= 25 && !hasLiveAttention && !cand.hasNativeUnread && !hasAwaiting {
                continue
            }

            let replicaInfo = inspectReplicaTail(
                path: replicaPaths[id],
                now: now,
                ackAnchor: cand.viewedSec
            )

            let rowRunning = (row["isRunning"] as? Bool == true)
                || (row["isRunningTurn"] as? Bool == true)
                || (row["isComposingMessage"] as? Bool == true)
            let fallbackJustSent = liveSidebarMap.isEmpty && replicaInfo.justSentByUser
            let rawRunning = (liveEntry?.isWorking == true) || rowRunning || replicaInfo.isStreaming || fallbackJustSent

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

            var effectiveActivitySec = cand.activitySec
            if liveEntry?.isWorking == true {
                let replicaMtime = replicaPaths[id].flatMap { FileLockProbe.modificationDate(of: $0)?.timeIntervalSince1970 } ?? 0
                effectiveActivitySec = max(cand.activitySec, replicaMtime, rosterMtime)
            }
            let effectiveLastUsedSec = max(cand.lastUsedSec, effectiveActivitySec)

            let isActivelyFocused = isClientFrontmost && (selectedAgentId == id)
            let isBlockedInApp = (liveEntry != nil)
                ? (liveEntry!.isBlocked || hasAwaiting)
                : (hasAwaiting || (replicaInfo.isWidgetPending && cand.hasNativeUnread))
            let isUnreadInApp = (liveEntry != nil)
                ? liveEntry!.isUnread
                : cand.hasNativeUnread

            let phase: SessionPhase
            if isBlockedInApp {
                phase = .waitingInput
            } else if effectiveRunning {
                phase = .running
            } else if isUnreadInApp {
                phase = .completedUnread
            } else if includeIdleHistory && idleCount < 25 {
                idleCount += 1
                phase = .idleRead
            } else {
                continue
            }

            let title = TextSanitizer.cleanPreview(cand.rawName, maxLength: 60)
            let previewText = liveEntry?.previewText
                ?? extractRowPreview(row: row)
                ?? replicaInfo.lastText
                ?? (row["description"] as? String)
            let cleanPreview = TextSanitizer.cleanPreview(previewText, maxLength: 85)
            let subtitle = (!cleanPreview.isEmpty && cleanPreview != title) ? cleanPreview : "Grok Bot 代理"

            results.append(
                SessionItem(
                    key: key,
                    rawId: id,
                    provider: .grokBot,
                    title: title,
                    subtitle: subtitle,
                    phase: phase,
                    updatedAt: Date(timeIntervalSince1970: effectiveActivitySec),
                    lastUsedAt: Date(timeIntervalSince1970: effectiveLastUsedSec),
                    lastUserInputAt: nil,
                    workspacePath: nil,
                    projectId: nil,
                    hostId: nil,
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: isActivelyFocused,
                    isAutomation: false,
                    isMarkedUnread: false,
                    deepLinkURL: "grokbot://app/v1/agent?id=\(id)",
                    filterPageURL: "grokbot://app/v1/sidebar?tab=overview",
                    fallbackWebURL: nil,
                    explain: "roster+replica phase=\(phase.rawValue) awaiting=\(hasAwaiting) live=\(liveEntry != nil)"
                )
            )
        }

        results.append(
            contentsOf: buildFallbackLiveOnlyItems(
                from: liveSidebarMap,
                matchedKeys: matchedLiveKeys,
                isClientFrontmost: isClientFrontmost
            )
        )

        return results
    }

    private func buildFallbackLiveOnlyItems(
        from liveMap: [String: LiveSidebarEntry],
        matchedKeys: Set<String>,
        isClientFrontmost: Bool
    ) -> [SessionItem] {
        let receiptStore = ViewReceiptStore.shared
        let now = Date()
        var extras: [SessionItem] = []

        for (normKey, entry) in liveMap where !matchedKeys.contains(normKey) {
            guard entry.isWorking || entry.isBlocked || entry.isUnread else { continue }
            let key = "grokBot:live-\(normKey)"

            let phase: SessionPhase
            if entry.isBlocked {
                receiptStore.clearRunning(key: key)
                phase = .waitingInput
            } else if entry.isWorking {
                receiptStore.recordRunningNow(key: key)
                phase = .running
            } else {
                receiptStore.clearRunning(key: key)
                phase = .completedUnread
            }

            let title = TextSanitizer.cleanPreview(entry.rawName, maxLength: 60)
            let preview = TextSanitizer.cleanPreview(entry.previewText, maxLength: 85)
            let subtitle = (!preview.isEmpty && preview != title) ? preview : "Grok Bot 实时会话"

            extras.append(
                SessionItem(
                    key: key,
                    rawId: entry.rawName,
                    provider: .grokBot,
                    title: title,
                    subtitle: subtitle,
                    phase: phase,
                    updatedAt: now,
                    lastUsedAt: now,
                    lastUserInputAt: nil,
                    workspacePath: nil,
                    projectId: nil,
                    hostId: nil,
                    stepCount: nil,
                    subagentCount: 0,
                    isCurrentlyFocusedInClient: isClientFrontmost,
                    isAutomation: false,
                    isMarkedUnread: false,
                    deepLinkURL: nil,
                    filterPageURL: "grokbot://app/v1/sidebar?tab=overview",
                    fallbackWebURL: nil,
                    explain: "AX sidebar live working=\(entry.isWorking) blocked=\(entry.isBlocked) unread=\(entry.isUnread)"
                )
            )
        }
        return extras
    }

    // MARK: - 实时扫描 Grok Bot 侧边栏 AX 树（获取未落盘的真实「工作中 / 需要关注 / 未读动态」）

    private func scanLiveSidebarStates() -> [String: LiveSidebarEntry] {
        guard AXIsProcessTrusted() else { return [:] }

        let now = Date().timeIntervalSince1970
        Self.liveCacheLock.lock()
        let activeTTL = Self.axObserverActive ? Self.observerSidebarCacheTTL : Self.fallbackSidebarCacheTTL
        if Self.cachedLiveSidebarAt > 0 && now - Self.cachedLiveSidebarAt <= activeTTL {
            let cached = Self.cachedLiveSidebarMap
            Self.liveCacheLock.unlock()
            return cached
        }
        Self.liveCacheLock.unlock()

        func storeCache(_ map: [String: LiveSidebarEntry]) -> [String: LiveSidebarEntry] {
            Self.liveCacheLock.lock()
            Self.cachedLiveSidebarMap = map
            Self.cachedLiveSidebarAt = Date().timeIntervalSince1970
            Self.liveCacheLock.unlock()
            return map
        }

        let currentPid = ProcessInfo.processInfo.processIdentifier
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.grokBot.bundleIdentifier)
            .first(where: { $0.processIdentifier != currentPid && !$0.isTerminated }) else {
            return storeCache([:])
        }

        let appElem = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElem, 0.35)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else {
            return storeCache([:])
        }

        var sidebarRoots: [AXUIElement] = []
        for win in windows {
            var q: [AXUIElement] = [win]
            var qHead = 0
            var visited = 0
            while qHead < q.count && visited < 400 {
                let node = q[qHead]
                qHead += 1
                visited += 1
                let desc = axStringAttr(node, kAXDescriptionAttribute as CFString) ?? ""
                let subrole = axStringAttr(node, kAXSubroleAttribute as CFString) ?? ""
                if desc == "Bot" || desc == "Bot 列表" || desc == "Bots"
                    || (subrole == "AXLandmarkComplementary" && desc != "对话详情") {
                    sidebarRoots.append(node)
                    continue
                }
                if let children = axChildren(node), !children.isEmpty {
                    q.append(contentsOf: children.prefix(200))
                }
            }
        }

        let searchRoots = sidebarRoots.isEmpty ? windows : sidebarRoots
        let maxNodesPerRoot = sidebarRoots.isEmpty ? 400 : 260

        let workingTokens: Set<String> = ["工作中", "Working", "作業中", "작업 중"]
        let blockedTokens: Set<String> = ["需要关注", "需要注意", "Needs attention"]
        let unreadTokens: Set<String> = ["未读动态", "未讀動態", "Unread activity"]
        let metaTokens: Set<String> = ["主 Bot", "主要 Bot", "Main Bot", "Main bot"]
        let ignoredToolbarDescs: Set<String> = [
            "切换紧凑侧边栏", "搜索", "新建 Bot", "连接应用", "隐藏", "关闭", "分享", "编辑 Bot 头像",
            "Toggle compact sidebar", "Search", "New Bot", "Connect apps", "Hide", "Close"
        ]

        var result: [String: LiveSidebarEntry] = [:]

        for root in searchRoots {
            var queue: [AXUIElement] = [root]
            var head = 0
            var visited = 0
            while head < queue.count && visited < maxNodesPerRoot {
                let node = queue[head]
                head += 1
                visited += 1

                let role = axStringAttr(node, kAXRoleAttribute as CFString) ?? ""
                if role == (kAXButtonRole as String),
                   let desc = axStringAttr(node, kAXDescriptionAttribute as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !desc.isEmpty,
                   !ignoredToolbarDescs.contains(desc),
                   !desc.hasPrefix("更新：") {

                    var parts = desc.components(separatedBy: ", ")
                    var isWorking = false
                    var isBlocked = false
                    var isUnread = false

                    while parts.count >= 2 {
                        let tail = parts.last!.trimmingCharacters(in: .whitespacesAndNewlines)
                        if workingTokens.contains(tail) {
                            isWorking = true
                            parts.removeLast()
                        } else if blockedTokens.contains(tail) {
                            isBlocked = true
                            parts.removeLast()
                        } else if unreadTokens.contains(tail) {
                            isUnread = true
                            parts.removeLast()
                        } else if metaTokens.contains(tail) {
                            parts.removeLast()
                        } else {
                            break
                        }
                    }

                    let botName = parts.joined(separator: ", ").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !botName.isEmpty {
                        let preview = extractButtonPreviewText(node, botName: botName)
                        let normKey = normalizeBotKey(botName)
                        if var existing = result[normKey] {
                            existing.isWorking = existing.isWorking || isWorking
                            existing.isBlocked = existing.isBlocked || isBlocked
                            existing.isUnread = existing.isUnread || isUnread
                            if existing.previewText == nil { existing.previewText = preview }
                            result[normKey] = existing
                        } else {
                            result[normKey] = LiveSidebarEntry(
                                rawName: botName,
                                isWorking: isWorking,
                                isBlocked: isBlocked,
                                isUnread: isUnread,
                                previewText: preview
                            )
                        }
                    }
                }

                if let children = axChildren(node), !children.isEmpty {
                    queue.append(contentsOf: children.prefix(250))
                }
            }
        }

        return storeCache(result)
    }

    private func extractButtonPreviewText(_ button: AXUIElement, botName: String) -> String? {
        guard let direct = axChildren(button), !direct.isEmpty else { return nil }
        var texts: [String] = []
        for child in direct.prefix(12) {
            let role = axStringAttr(child, kAXRoleAttribute as CFString) ?? ""
            if role == (kAXStaticTextRole as String),
               let val = axStringAttr(child, kAXValueAttribute as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                texts.append(val)
            }
        }
        guard texts.count >= 2 else { return nil }
        let normBot = normalizeBotKey(botName)
        return texts.reversed().first { normalizeBotKey($0) != normBot }
    }

    private func axChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? [AXUIElement]
    }

    private func axStringAttr(_ element: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success else { return nil }
        return ref as? String
    }

    private func normalizeBotKey(_ s: String) -> String {
        s.lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: - 磁盘副本尾部检查

    private struct ReplicaTailInfo {
        var isWidgetPending = false
        var isStreaming = false
        var justSentByUser = false
        var lastText: String?
    }

    private func inspectReplicaTail(path: String?, now: TimeInterval, ackAnchor: TimeInterval) -> ReplicaTailInfo {
        guard let path,
              let raw = Self.replicaCache.getOrParse(path: path, parse: {
                  guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                        let val = root["value"] as? [String: Any],
                        let entries = val["entries"] as? [[String: Any]],
                        let lastEntry = entries.last else {
                      return nil
                  }
                  var r = RawReplicaTail()
                  for entry in entries.suffix(3) {
                      if (entry["isStreaming"] as? Bool) == true {
                          r.isStreaming = true
                      }
                  }
                  let entryTsRaw = (lastEntry["timestampMs"] as? Double) ?? 0
                  r.lastEntryTsSec = normalizeEpochSeconds(entryTsRaw)
                  let kind = lastEntry["kind"] as? String ?? ""
                  let role = lastEntry["role"] as? String ?? ""
                  let msg = lastEntry["message"] as? [String: Any]
                  let msgType = msg?["type"] as? String ?? ""
                  r.isWidgetSendMessage = (kind == "send-message" && msgType == "widget")
                  r.isUserRole = (role == "user")
                  if let content = msg?["content"] as? String, !content.isEmpty {
                      r.lastText = content
                  } else if let content = lastEntry["content"] as? String, !content.isEmpty {
                      r.lastText = content
                  }
                  return r
              }) else {
            return ReplicaTailInfo()
        }

        var info = ReplicaTailInfo()
        info.isStreaming = raw.isStreaming
        if raw.isWidgetSendMessage && raw.lastEntryTsSec > ackAnchor - 2.0 {
            info.isWidgetPending = true
        }
        if raw.isUserRole && raw.lastEntryTsSec > 0 && (now - raw.lastEntryTsSec) <= 25 {
            info.justSentByUser = true
        }
        info.lastText = raw.lastText
        return info
    }

    private func extractRowPreview(row: [String: Any]) -> String? {
        guard let lastEntry = row["lastEntry"] as? [String: Any] else { return nil }
        if let sp = lastEntry["sessionPreview"] as? [String: Any],
           let text = sp["text"] as? String, !text.isEmpty {
            return text
        }
        if let text = lastEntry["text"] as? String, !text.isEmpty {
            return text
        }
        return nil
    }

    private func normalizeEpochSeconds(_ value: Double) -> TimeInterval {
        if value <= 0 { return 0 }
        return value > 100_000_000_000 ? value / 1000.0 : value
    }

    /// 无填充小写 RFC 4648 Base32 解码（用于解析 sand-client-persistence/*.blob 键名）
    private func decodeBase32Key(_ rawFilename: String) -> String? {
        guard rawFilename.hasSuffix(".blob") else { return nil }
        let stem = rawFilename.dropLast(5).lowercased()
        var buffer = 0
        var bitsLeft = 0
        var bytes: [UInt8] = []
        bytes.reserveCapacity(stem.count * 5 / 8)

        for scalar in stem.unicodeScalars {
            let val: Int
            switch scalar.value {
            case 97...122: // 'a'...'z'
                val = Int(scalar.value - 97)
            case 50...55:  // '2'...'7'
                val = Int(scalar.value - 50) + 26
            default:
                continue
            }
            buffer = (buffer << 5) | val
            bitsLeft += 5
            if bitsLeft >= 8 {
                bitsLeft -= 8
                bytes.append(UInt8((buffer >> bitsLeft) & 0xFF))
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }
}
