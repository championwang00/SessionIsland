import Foundation

/// 统一跨平台派发父子关系解析器（任意 Provider 皆可为父，任意 Provider 皆可为子）：
/// 1. 实时显式登记：`~/Library/Application Support/SessionIsland/dispatch-links.jsonl`（优先级最高）
/// 2. 自动日志扫描（均走 StatFileCache 按 (inode, size, mtime) 缓存，文件未变动零磁盘读取）：
///    - Claude：`~/.claude/projects/*/*.jsonl`
///    - Codex / GPT：`~/.codex/sessions/**/rollout-*-<uuid>.jsonl`
///    - Antigravity：`~/.gemini/antigravity/brain/<cid>/.system_generated/logs/transcript.jsonl`
final class DispatchLinkResolver: @unchecked Sendable {
    static let shared = DispatchLinkResolver()

    struct ParentRef: Equatable, Sendable {
        let provider: SessionProviderKind
        let parentId: String
        let timestamp: TimeInterval
        let isExplicit: Bool
    }

    struct DispatchedChild: Hashable, Sendable {
        let provider: SessionProviderKind
        let childId: String
    }

    private struct ExplicitLinkRecord: Decodable {
        let parentProvider: String
        let parentId: String
        let childProvider: String
        let childId: String
        let createdAt: Double?
    }

    private struct LogSourceFile {
        let path: String
        let parentProvider: SessionProviderKind
        let parentId: String
        let mtimeSec: TimeInterval
    }

    private let homeDirectory: String
    private let linksFilePath: String
    private let claudeProjectsDir: String
    private let codexSessionsDir: String
    private let antigravityBrainDir: String
    private let maxRecentFilesPerProvider: Int
    private let maxFileAgeSeconds: TimeInterval

    private let explicitCache = StatFileCache<[String: ParentRef]>(maxEntries: 8)
    private let jsonlCache = StatFileCache<[DispatchedChild]>(maxEntries: 512)

    private let lock = NSLock()
    private var cachedSnapshotAt: TimeInterval = 0
    private var cachedLinks: [String: ParentRef] = [:]
    private let snapshotTTL: TimeInterval

    init(
        homeDirectory: String = NSHomeDirectory(),
        maxRecentFiles: Int = 40,
        maxFileAgeSeconds: TimeInterval = 7 * 86_400,
        snapshotTTL: TimeInterval = 2.0
    ) {
        self.homeDirectory = homeDirectory
        self.linksFilePath = (homeDirectory as NSString)
            .appendingPathComponent("Library/Application Support/SessionIsland/dispatch-links.jsonl")
        self.claudeProjectsDir = (homeDirectory as NSString)
            .appendingPathComponent(".claude/projects")
        self.codexSessionsDir = (homeDirectory as NSString)
            .appendingPathComponent(".codex/sessions")
        self.antigravityBrainDir = (homeDirectory as NSString)
            .appendingPathComponent(".gemini/antigravity/brain")
        self.maxRecentFilesPerProvider = maxRecentFiles
        self.maxFileAgeSeconds = maxFileAgeSeconds
        self.snapshotTTL = snapshotTTL
    }

    /// 返回 childKey（如 "antigravity:<uuid>"、"gpt:<uuid>"、"claude:<id>"）-> ParentRef 的统一映射
    func resolveAllLinks(forceRefresh: Bool = false) -> [String: ParentRef] {
        let now = Date().timeIntervalSince1970
        if !forceRefresh && snapshotTTL > 0 {
            lock.lock()
            if cachedSnapshotAt > 0 && (now - cachedSnapshotAt) <= snapshotTTL {
                let hit = cachedLinks
                lock.unlock()
                return hit
            }
            lock.unlock()
        }

        var merged: [String: ParentRef] = [:]

        // 1. 统一扫描所有支持端的会话转录日志（Claude / Codex GPT / Antigravity）
        let inferred = scanAllProviderLogs(now: now)
        for (childKey, ref) in inferred {
            merged[childKey] = ref
        }

        // 2. 合并显式登记记录（显式登记优先级最高）
        let explicit = loadExplicitLinks()
        for (childKey, ref) in explicit {
            if let existing = merged[childKey], existing.isExplicit && existing.timestamp > ref.timestamp {
                continue
            }
            merged[childKey] = ref
        }

        if snapshotTTL > 0 {
            lock.lock()
            cachedLinks = merged
            cachedSnapshotAt = Date().timeIntervalSince1970
            lock.unlock()
        }
        return merged
    }

    /// 返回当前已知派发过子任务的某端父会话 ID 集合
    func knownParentIds(for provider: SessionProviderKind) -> Set<String> {
        let links = resolveAllLinks()
        var ids = Set<String>()
        for ref in links.values where ref.provider == provider {
            ids.insert(ref.parentId)
        }
        return ids
    }

    /// 将解析出的跨端父子关系写回到采集结果中的 `parentKey` 字段
    func applyParentLinks(to items: [SessionItem], forceRefresh: Bool = false) -> [SessionItem] {
        let links = resolveAllLinks(forceRefresh: forceRefresh)
        guard !links.isEmpty else { return items }

        // 建立 (provider, rawId/aliasId) -> item.key 索引（同一 alias 若重复则优先活跃度更高或更新时间更新的项）
        struct Candidate {
            let key: String
            let sortPriority: Int
            let updatedAt: Date
        }
        var lookup: [String: Candidate] = [:]
        func register(provider: SessionProviderKind, id: String, item: SessionItem) {
            let token = "\(provider.rawValue)::\(id)"
            let cand = Candidate(key: item.key, sortPriority: item.phase.sortPriority, updatedAt: item.updatedAt)
            if let prev = lookup[token] {
                if cand.sortPriority < prev.sortPriority
                    || (cand.sortPriority == prev.sortPriority && cand.updatedAt > prev.updatedAt) {
                    lookup[token] = cand
                }
            } else {
                lookup[token] = cand
            }
        }

        for item in items {
            register(provider: item.provider, id: item.rawId, item: item)
            if let aliases = item.aliasIds {
                for alias in aliases where !alias.isEmpty {
                    register(provider: item.provider, id: alias, item: item)
                }
            }
        }

        return items.map { item in
            var copy = item
            guard copy.parentKey == nil else { return copy }

            var matchedRef = links[item.key]
            if matchedRef == nil {
                matchedRef = links["\(item.provider.rawValue):\(item.rawId)"]
            }
            if matchedRef == nil, let aliases = item.aliasIds {
                for alias in aliases where !alias.isEmpty {
                    if let ref = links["\(item.provider.rawValue):\(alias)"] {
                        matchedRef = ref
                        break
                    }
                }
            }
            guard let ref = matchedRef else { return copy }

            let token = "\(ref.provider.rawValue)::\(ref.parentId)"
            if let parentCand = lookup[token], parentCand.key != item.key {
                copy.parentKey = parentCand.key
            } else {
                // 父会话可能因 includeIdleHistory == false 尚未出现在当前帧，先写入规范 parentKey 交由 SessionCollector 补齐上下文父节点
                let canonicalParentKey = "\(ref.provider.rawValue):\(ref.parentId)"
                if canonicalParentKey != item.key {
                    copy.parentKey = canonicalParentKey
                }
            }
            return copy
        }
    }

    // MARK: - 1. 显式登记文件

    private func loadExplicitLinks() -> [String: ParentRef] {
        explicitCache.getOrParse(path: linksFilePath) {
            guard let text = try? String(contentsOfFile: linksFilePath, encoding: .utf8), !text.isEmpty else {
                return [:]
            }
            let decoder = JSONDecoder()
            var out: [String: ParentRef] = [:]
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let data = line.data(using: .utf8),
                      let rec = try? decoder.decode(ExplicitLinkRecord.self, from: data),
                      let parentProv = SessionProviderKind(rawValue: rec.parentProvider),
                      let childProv = SessionProviderKind(rawValue: rec.childProvider),
                      !rec.parentId.isEmpty,
                      !rec.childId.isEmpty else {
                    continue
                }
                let childKey = "\(childProv.rawValue):\(rec.childId)"
                let ts = rec.createdAt ?? 0
                let ref = ParentRef(provider: parentProv, parentId: rec.parentId, timestamp: ts, isExplicit: true)
                if let prev = out[childKey], prev.timestamp > ts {
                    continue
                }
                out[childKey] = ref
            }
            return out
        } ?? [:]
    }

    // MARK: - 2. 统一多端转录日志扫描（Claude / Codex GPT / Antigravity）

    private func scanAllProviderLogs(now: TimeInterval) -> [String: ParentRef] {
        let minMtime = now - maxFileAgeSeconds
        var sources: [LogSourceFile] = []
        sources.append(contentsOf: collectClaudeLogFiles(minMtime: minMtime))
        sources.append(contentsOf: collectCodexRolloutFiles(minMtime: minMtime))
        sources.append(contentsOf: collectAntigravityTranscriptFiles(minMtime: minMtime))

        var out: [String: ParentRef] = [:]
        for src in sources {
            let children = extractDispatchedChildren(from: src.path)
            guard !children.isEmpty else { continue }
            for child in children {
                // 日志锚点仅用于跨端派发（同端父子由各端原生元数据维护，同时防止同端调试会话读取日志时误抢父权）
                if child.provider == src.parentProvider {
                    continue
                }
                let childKey = "\(child.provider.rawValue):\(child.childId)"
                let ref = ParentRef(
                    provider: src.parentProvider,
                    parentId: src.parentId,
                    timestamp: src.mtimeSec,
                    isExplicit: false
                )
                if let prev = out[childKey], prev.timestamp >= ref.timestamp {
                    continue
                }
                out[childKey] = ref
            }
        }
        return out
    }

    private func collectClaudeLogFiles(minMtime: TimeInterval) -> [LogSourceFile] {
        let fm = FileManager.default
        guard let projFolders = try? fm.contentsOfDirectory(atPath: claudeProjectsDir) else {
            return []
        }
        var files: [LogSourceFile] = []
        for folder in projFolders where !folder.hasPrefix(".") {
            let folderPath = (claudeProjectsDir as NSString).appendingPathComponent(folder)
            guard let names = try? fm.contentsOfDirectory(atPath: folderPath) else { continue }
            for fn in names where fn.hasSuffix(".jsonl") && !fn.hasPrefix(".") {
                let fullPath = (folderPath as NSString).appendingPathComponent(fn)
                guard let st = FileLockProbe.statInfo(fullPath) else { continue }
                let mtimeSec = st.mtime.timeIntervalSince1970
                guard mtimeSec >= minMtime else { continue }
                files.append(LogSourceFile(
                    path: fullPath,
                    parentProvider: .claude,
                    parentId: String(fn.dropLast(6)),
                    mtimeSec: mtimeSec
                ))
            }
        }
        files.sort { $0.mtimeSec > $1.mtimeSec }
        return Array(files.prefix(maxRecentFilesPerProvider))
    }

    private func collectCodexRolloutFiles(minMtime: TimeInterval) -> [LogSourceFile] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: codexSessionsDir),
              let enumerator = fm.enumerator(
                  at: URL(fileURLWithPath: codexSessionsDir),
                  includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        var files: [LogSourceFile] = []
        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { continue }
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  vals.isRegularFile == true,
                  let mtime = vals.contentModificationDate else { continue }
            let mtimeSec = mtime.timeIntervalSince1970
            guard mtimeSec >= minMtime else { continue }
            guard let threadId = Self.extractTrailingUUID(from: name) else { continue }
            files.append(LogSourceFile(
                path: fileURL.path,
                parentProvider: .gpt,
                parentId: threadId,
                mtimeSec: mtimeSec
            ))
        }
        files.sort { $0.mtimeSec > $1.mtimeSec }
        return Array(files.prefix(maxRecentFilesPerProvider))
    }

    private func collectAntigravityTranscriptFiles(minMtime: TimeInterval) -> [LogSourceFile] {
        let fm = FileManager.default
        guard let convIds = try? fm.contentsOfDirectory(atPath: antigravityBrainDir) else {
            return []
        }
        var files: [LogSourceFile] = []
        for cid in convIds where !cid.hasPrefix(".") {
            let fullPath = (antigravityBrainDir as NSString)
                .appendingPathComponent("\(cid)/.system_generated/logs/transcript.jsonl")
            guard let st = FileLockProbe.statInfo(fullPath) else { continue }
            let mtimeSec = st.mtime.timeIntervalSince1970
            guard mtimeSec >= minMtime else { continue }
            files.append(LogSourceFile(
                path: fullPath,
                parentProvider: .antigravity,
                parentId: cid,
                mtimeSec: mtimeSec
            ))
        }
        files.sort { $0.mtimeSec > $1.mtimeSec }
        return Array(files.prefix(maxRecentFilesPerProvider))
    }

    private static let uuidRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#,
            options: [.caseInsensitive]
        )
    }()

    private static let claudeSessionIdRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?:local_)?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#,
            options: [.caseInsensitive]
        )
    }()

    private static func extractTrailingUUID(from fileName: String) -> String? {
        let ns = fileName as NSString
        let matches = uuidRegex.matches(in: fileName, options: [], range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { return nil }
        return ns.substring(with: last.range).lowercased()
    }

    private struct DispatchAnchorRule {
        let anchor: String
        let targetProvider: SessionProviderKind
        let useClaudeIdRegex: Bool
        let lookBehind: Int
        let lookAhead: Int
    }

    /// 跨端高置信度派发锚点（命中后在受限局部窗口内提取目标会话 ID，避免大日志全文回溯）
    /// 对 shell 脚本类锚点允许同行向前最多 160 字符（兼容 `C=<uuid>; ... anti-watch.sh watch $C` 变量写法）
    private static let dispatchRules: [DispatchAnchorRule] = [
        // 派发给 Antigravity
        .init(anchor: "anti-watch.sh watch", targetProvider: .antigravity, useClaudeIdRegex: false, lookBehind: 160, lookAhead: 180),
        .init(anchor: "anti-mark-read.sh", targetProvider: .antigravity, useClaudeIdRegex: false, lookBehind: 160, lookAhead: 180),
        .init(anchor: "anti-dispatch.sh send", targetProvider: .antigravity, useClaudeIdRegex: false, lookBehind: 160, lookAhead: 180),
        .init(anchor: "Created conversation", targetProvider: .antigravity, useClaudeIdRegex: false, lookBehind: 0, lookAhead: 180),
        .init(anchor: "\"conversationId\"", targetProvider: .antigravity, useClaudeIdRegex: false, lookBehind: 0, lookAhead: 80),
        .init(anchor: "\\\"conversationId\\\"", targetProvider: .antigravity, useClaudeIdRegex: false, lookBehind: 0, lookAhead: 80),
        .init(anchor: "send-message ", targetProvider: .antigravity, useClaudeIdRegex: false, lookBehind: 120, lookAhead: 180),
        .init(anchor: "get-conversation ", targetProvider: .antigravity, useClaudeIdRegex: false, lookBehind: 120, lookAhead: 180),
        // 派发给 Codex / GPT（支持带多组 -m/-i/-o 选项的长命令与 `$C exec resume` 变量写法）
        .init(anchor: "codex exec resume ", targetProvider: .gpt, useClaudeIdRegex: false, lookBehind: 120, lookAhead: 600),
        .init(anchor: "exec resume ", targetProvider: .gpt, useClaudeIdRegex: false, lookBehind: 120, lookAhead: 600),
        .init(anchor: "codex://threads/", targetProvider: .gpt, useClaudeIdRegex: false, lookBehind: 0, lookAhead: 80),
        // 派发给 Claude
        .init(anchor: "claude --resume ", targetProvider: .claude, useClaudeIdRegex: true, lookBehind: 120, lookAhead: 300),
        .init(anchor: "claude -r ", targetProvider: .claude, useClaudeIdRegex: true, lookBehind: 120, lookAhead: 300),
        .init(anchor: "claude://code/continue?session=", targetProvider: .claude, useClaudeIdRegex: true, lookBehind: 0, lookAhead: 96)
    ]

    /// 单文件最多读取末尾 1.5 MB（兼顾 200MB+ 大日志的毫秒级性能与近期派发覆盖）
    private static let maxTailBytes: Int = 1_500_000

    private func extractDispatchedChildren(from jsonlPath: String) -> [DispatchedChild] {
        jsonlCache.getOrParse(path: jsonlPath) {
            guard let text = FileLockProbe.readTail(path: jsonlPath, maxBytes: Self.maxTailBytes),
                  !text.isEmpty else {
                return []
            }
            // 快速预检：无任何派发关键字直接 O(n) 返回
            let hasAnyHint = text.contains("anti-watch")
                || text.contains("anti-dispatch")
                || text.contains("anti-mark-read")
                || text.contains("agentapi")
                || text.contains("Created conversation")
                || text.contains("conversationId")
                || text.contains("send-message ")
                || text.contains("get-conversation ")
                || text.contains("codex exec resume ")
                || text.contains("exec resume ")
                || text.contains("codex://threads/")
                || text.contains("claude --resume ")
                || text.contains("claude -r ")
                || text.contains("claude://code/continue?session=")
            guard hasAnyHint else { return [] }

            let nsText = text as NSString
            let totalLen = nsText.length
            var matched = Set<DispatchedChild>()

            for rule in Self.dispatchRules {
                var searchLoc = 0
                while searchLoc < totalLen {
                    let found = nsText.range(
                        of: rule.anchor,
                        options: [],
                        range: NSRange(location: searchLoc, length: totalLen - searchLoc)
                    )
                    if found.location == NSNotFound { break }
                    let anchorEnd = found.location + found.length
                    var winStart = max(0, found.location - rule.lookBehind)
                    if rule.lookBehind > 0 && winStart < found.location {
                        // 向前窗口限制在同一行内，避免误跨到上一条无关日志
                        let nlRange = nsText.range(
                            of: "\n",
                            options: .backwards,
                            range: NSRange(location: winStart, length: found.location - winStart)
                        )
                        if nlRange.location != NSNotFound {
                            winStart = nlRange.location + 1
                        }
                    }
                    var winEnd = min(totalLen, anchorEnd + rule.lookAhead)
                    if winEnd > anchorEnd {
                        // 向后窗口同样限制在同一行内，避免扩大 lookAhead 后跨行误匹配到下一条日志里的无关 UUID
                        let nlAfter = nsText.range(
                            of: "\n",
                            options: [],
                            range: NSRange(location: anchorEnd, length: winEnd - anchorEnd)
                        )
                        if nlAfter.location != NSNotFound {
                            winEnd = nlAfter.location
                        }
                    }
                    let winLen = winEnd - winStart
                    if winLen >= 36 {
                        let snippet = nsText.substring(with: NSRange(location: winStart, length: winLen))
                        let snippetLen = (snippet as NSString).length
                        let regex = rule.useClaudeIdRegex ? Self.claudeSessionIdRegex : Self.uuidRegex
                        for m in regex.matches(
                            in: snippet,
                            options: [],
                            range: NSRange(location: 0, length: snippetLen)
                        ) {
                            let cid = (snippet as NSString).substring(with: m.range).lowercased()
                            matched.insert(DispatchedChild(provider: rule.targetProvider, childId: cid))
                        }
                    }
                    searchLoc = anchorEnd
                }
            }
            return Array(matched)
        } ?? []
    }
}
