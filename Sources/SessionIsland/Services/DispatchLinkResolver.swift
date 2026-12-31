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
        // 派发给 Codex / GPT（支持 resume、新建 codex exec 启动输出的 `session id: <uuid>` 以及深链）
        .init(anchor: "codex exec resume ", targetProvider: .gpt, useClaudeIdRegex: false, lookBehind: 120, lookAhead: 600),
        .init(anchor: "exec resume ", targetProvider: .gpt, useClaudeIdRegex: false, lookBehind: 120, lookAhead: 600),
        .init(anchor: "session id: ", targetProvider: .gpt, useClaudeIdRegex: false, lookBehind: 0, lookAhead: 48),
        .init(anchor: "codex://threads/", targetProvider: .gpt, useClaudeIdRegex: false, lookBehind: 0, lookAhead: 80),
        // 派发给 Claude
        .init(anchor: "claude --resume ", targetProvider: .claude, useClaudeIdRegex: true, lookBehind: 120, lookAhead: 300),
        .init(anchor: "claude -r ", targetProvider: .claude, useClaudeIdRegex: true, lookBehind: 120, lookAhead: 300),
        .init(anchor: "claude://code/continue?session=", targetProvider: .claude, useClaudeIdRegex: true, lookBehind: 0, lookAhead: 96)
    ]

    /// 单文件最多读取末尾 16 MB（配合 C 级 memmem 纯字节扫描耗时仅毫秒级，避免长对话把早前派发出的子会话挤出窗口）
    private static let maxTailBytes: Int = 16_000_000

    private static let dispatchRulesUTF8: [(rule: DispatchAnchorRule, bytes: [UInt8])] = {
        dispatchRules.map { ($0, Array($0.anchor.utf8)) }
    }()

    private static let embeddedClaudeLogMarkers: [[UInt8]] = [
        Array("toolUseResult".utf8),
        Array("tool_use_id".utf8)
    ]

    /// 判断 `offset` 所在行附近（±2KB）是否包含 Claude 原始 JSONL 字段，避免调试会话打印 Claude 日志时误抢父权
    private static func lineContainsEmbeddedClaudeLog(base: UnsafePointer<UInt8>, offset: Int, totalLen: Int) -> Bool {
        let start = max(0, offset - 2048)
        let end = min(totalLen, offset + 2048)
        let len = end - start
        guard len > 0 else { return false }
        for marker in embeddedClaudeLogMarkers {
            if marker.withUnsafeBufferPointer({ mBuf in
                memmem(base + start, len, mBuf.baseAddress, marker.count)
            }) != nil {
                return true
            }
        }
        return false
    }

    private static func readTailBytes(path: String, maxBytes: Int) -> Data? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        let fileSize = (try? fh.seekToEnd()) ?? 0
        guard fileSize > 0 else { return nil }
        let startOffset: UInt64 = fileSize > UInt64(maxBytes) ? (fileSize - UInt64(maxBytes)) : 0
        try? fh.seek(toOffset: startOffset)
        return try? fh.readToEnd()
    }

    private func extractDispatchedChildren(from jsonlPath: String) -> [DispatchedChild] {
        jsonlCache.getOrParse(path: jsonlPath) {
            guard let data = Self.readTailBytes(path: jsonlPath, maxBytes: Self.maxTailBytes),
                  !data.isEmpty else {
                return []
            }
            var matched = Set<DispatchedChild>()
            let totalLen = data.count

            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

                for (rule, needle) in Self.dispatchRulesUTF8 {
                    let needleLen = needle.count
                    guard needleLen > 0, needleLen <= totalLen else { continue }
                    var searchOffset = 0

                    while searchOffset <= totalLen - needleLen {
                        guard let foundPtr = needle.withUnsafeBufferPointer({ nBuf in
                            memmem(base + searchOffset, totalLen - searchOffset, nBuf.baseAddress, needleLen)
                        }) else {
                            break
                        }
                        let foundOffset = UnsafePointer(foundPtr.assumingMemoryBound(to: UInt8.self)) - base
                        let anchorEnd = foundOffset + needleLen

                        var winStart = max(0, foundOffset - rule.lookBehind)
                        if rule.lookBehind > 0 && winStart < foundOffset {
                            // 向前窗口限制在同一行内，避免误跨到上一条无关日志
                            var p = foundOffset - 1
                            while p >= winStart {
                                if base[p] == 0x0A { // '\n'
                                    winStart = p + 1
                                    break
                                }
                                if p == 0 { break }
                                p -= 1
                            }
                        }

                        var winEnd = min(totalLen, anchorEnd + rule.lookAhead)
                        if winEnd > anchorEnd {
                            // 向后窗口同样限制在同一行内，避免扩大 lookAhead 后跨行误匹配到下一条日志里的无关 UUID
                            if let nlPtr = memchr(base + anchorEnd, 0x0A, winEnd - anchorEnd) {
                                winEnd = UnsafePointer(nlPtr.assumingMemoryBound(to: UInt8.self)) - base
                            }
                        }

                        let winLen = winEnd - winStart
                        if winLen >= 36 {
                            let slice = Data(bytes: base + winStart, count: winLen)
                            if let snippet = String(data: slice, encoding: .utf8) ?? String(decoding: slice, as: UTF8.self) as String? {
                                // 防止跨端调试会话读取/打印 Claude 原始 JSONL 日志时误抢 `session id:` 的父权
                                if rule.anchor == "session id: ",
                                   !jsonlPath.contains("/.claude/projects/"),
                                   Self.lineContainsEmbeddedClaudeLog(base: base, offset: foundOffset, totalLen: totalLen) {
                                    searchOffset = anchorEnd
                                    continue
                                }
                                let nsSnippet = snippet as NSString
                                let regex = rule.useClaudeIdRegex ? Self.claudeSessionIdRegex : Self.uuidRegex
                                for m in regex.matches(
                                    in: snippet,
                                    options: [],
                                    range: NSRange(location: 0, length: nsSnippet.length)
                                ) {
                                    let cid = nsSnippet.substring(with: m.range).lowercased()
                                    matched.insert(DispatchedChild(provider: rule.targetProvider, childId: cid))
                                }
                            }
                        }
                        searchOffset = anchorEnd
                    }
                }
            }
            return Array(matched)
        } ?? []
    }
}
