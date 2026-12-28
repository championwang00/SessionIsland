import Foundation

/// 跨平台派发父子关系解析器（当前支持 Claude -> Antigravity，模型可扩展至任意跨端派发）：
/// 1. 实时显式登记：`~/Library/Application Support/SessionIsland/dispatch-links.jsonl`（由 anti-dispatch.sh 追加）
/// 2. 历史/兜底日志扫描：`~/.claude/projects/*/*.jsonl` 中高置信度的派发/监控/收尾命令参数与返回会话 ID
/// 所有文件均通过 StatFileCache 按 (inode, size, mtime) 缓存，文件未变动时零磁盘读取。
final class DispatchLinkResolver: @unchecked Sendable {
    static let shared = DispatchLinkResolver()

    struct ParentRef: Equatable, Sendable {
        let provider: SessionProviderKind
        let parentId: String
        let timestamp: TimeInterval
        let isExplicit: Bool
    }

    private struct ExplicitLinkRecord: Decodable {
        let parentProvider: String
        let parentId: String
        let childProvider: String
        let childId: String
        let createdAt: Double?
    }

    private let homeDirectory: String
    private let linksFilePath: String
    private let claudeProjectsDir: String
    private let maxRecentFiles: Int
    private let maxFileAgeSeconds: TimeInterval

    private let explicitCache = StatFileCache<[String: ParentRef]>(maxEntries: 8)
    private let jsonlCache = StatFileCache<[String]>(maxEntries: 256)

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
        self.maxRecentFiles = maxRecentFiles
        self.maxFileAgeSeconds = maxFileAgeSeconds
        self.snapshotTTL = snapshotTTL
    }

    /// 返回 childKey（如 "antigravity:<uuid>"）-> ParentRef 的映射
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

        // 1. 扫描 Claude 项目转录日志（按 mtime 倒序，只看近期有派发痕迹的会话）
        let inferred = scanClaudeProjectLogs(now: now)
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

    /// 返回当前已知派发过子任务的 Claude 父会话 ID 集合（含 cliSessionId 与 localSessionId）
    func knownParentIds(for provider: SessionProviderKind) -> Set<String> {
        let links = resolveAllLinks()
        var ids = Set<String>()
        for ref in links.values where ref.provider == provider {
            ids.insert(ref.parentId)
        }
        return ids
    }

    /// 将解析出的父子关系写回到采集结果中的 `parentKey` 字段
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
            guard let ref = links[item.key] else { return copy }
            let token = "\(ref.provider.rawValue)::\(ref.parentId)"
            guard let parentCand = lookup[token], parentCand.key != item.key else {
                return copy
            }
            copy.parentKey = parentCand.key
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

    // MARK: - 2. Claude .jsonl 转录日志扫描

    private func scanClaudeProjectLogs(now: TimeInterval) -> [String: ParentRef] {
        let fm = FileManager.default
        guard let projFolders = try? fm.contentsOfDirectory(atPath: claudeProjectsDir) else {
            return [:]
        }

        struct CandidateFile {
            let path: String
            let claudeSessionId: String
            let mtimeSec: TimeInterval
        }

        var files: [CandidateFile] = []
        let minMtime = now - maxFileAgeSeconds
        for folder in projFolders where !folder.hasPrefix(".") {
            let folderPath = (claudeProjectsDir as NSString).appendingPathComponent(folder)
            guard let names = try? fm.contentsOfDirectory(atPath: folderPath) else { continue }
            for fn in names where fn.hasSuffix(".jsonl") && !fn.hasPrefix(".") {
                let fullPath = (folderPath as NSString).appendingPathComponent(fn)
                guard let st = FileLockProbe.statInfo(fullPath) else { continue }
                let mtimeSec = st.mtime.timeIntervalSince1970
                guard mtimeSec >= minMtime else { continue }
                files.append(CandidateFile(
                    path: fullPath,
                    claudeSessionId: String(fn.dropLast(6)),
                    mtimeSec: mtimeSec
                ))
            }
        }

        files.sort { $0.mtimeSec > $1.mtimeSec }
        let limited = files.prefix(maxRecentFiles)

        var out: [String: ParentRef] = [:]
        for cand in limited {
            let childIds = extractDispatchedAntigravityIds(from: cand.path)
            guard !childIds.isEmpty else { continue }
            for cid in childIds {
                let childKey = "\(SessionProviderKind.antigravity.rawValue):\(cid)"
                let ref = ParentRef(
                    provider: .claude,
                    parentId: cand.claudeSessionId,
                    timestamp: cand.mtimeSec,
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

    private static let uuidRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#,
            options: [.caseInsensitive]
        )
    }()

    /// 高置信度派发锚点（命中后仅在锚点后 180 字符窗口内提取 UUID，避免对大日志做全文正则回溯）
    private static let dispatchAnchors: [String] = [
        "anti-watch.sh watch",
        "anti-mark-read.sh",
        "anti-dispatch.sh send",
        "Created conversation",
        "send-message ",
        "get-conversation "
    ]

    /// 单文件最多读取末尾 1.5 MB（兼顾 200MB+ 大日志的毫秒级性能与近期派发覆盖）
    private static let maxTailBytes: Int = 1_500_000

    private func extractDispatchedAntigravityIds(from jsonlPath: String) -> [String] {
        jsonlCache.getOrParse(path: jsonlPath) {
            guard let text = FileLockProbe.readTail(path: jsonlPath, maxBytes: Self.maxTailBytes),
                  !text.isEmpty else {
                return []
            }
            // 快速预检：无任何派发关键字直接 O(n) 返回
            guard text.contains("anti-watch")
                    || text.contains("anti-dispatch")
                    || text.contains("anti-mark-read")
                    || text.contains("agentapi")
                    || text.contains("Created conversation") else {
                return []
            }

            let nsText = text as NSString
            let totalLen = nsText.length
            var matched = Set<String>()

            for anchor in Self.dispatchAnchors {
                var searchLoc = 0
                while searchLoc < totalLen {
                    let found = nsText.range(
                        of: anchor,
                        options: [],
                        range: NSRange(location: searchLoc, length: totalLen - searchLoc)
                    )
                    if found.location == NSNotFound { break }
                    let winStart = found.location + found.length
                    let winLen = min(180, totalLen - winStart)
                    if winLen >= 36 {
                        let snippet = nsText.substring(with: NSRange(location: winStart, length: winLen))
                        let snippetLen = (snippet as NSString).length
                        for m in Self.uuidRegex.matches(
                            in: snippet,
                            options: [],
                            range: NSRange(location: 0, length: snippetLen)
                        ) {
                            let cid = (snippet as NSString).substring(with: m.range).lowercased()
                            matched.insert(cid)
                        }
                    }
                    searchLoc = found.location + found.length
                }
            }
            return Array(matched)
        } ?? []
    }
}
