import CoreServices
import Foundation

/// P2-1：基于 FSEvents 的递归文件事件中心
/// - `kFSEventStreamCreateFlagFileEvents | NoDefer | WatchRoot`，latency = 0.15s
/// - 天然覆盖原子替换写（atomic rename）、`-wal` 新建、子目录 `.jsonl` 追加与 `claude-events` 写入
/// - 按路径前缀映射为脏 Provider 集合，驱动增量重采
final class FileEventHub: @unchecked Sendable {
    struct RootMapping {
        let provider: SessionProviderKind
        let path: String
        let normalizedPrefix: String

        init(provider: SessionProviderKind, path: String) {
            self.provider = provider
            let expanded = (path as NSString).expandingTildeInPath
            self.path = expanded
            let resolved = (expanded as NSString).resolvingSymlinksInPath
            self.normalizedPrefix = resolved.hasSuffix("/") ? resolved : resolved + "/"
        }
    }

    private let queue = DispatchQueue(label: "com.sessionisland.fsevents", qos: .utility)
    private let mappings: [RootMapping]
    private let onDirtyProviders: @Sendable (Set<SessionProviderKind>) -> Void

    private var streamRef: FSEventStreamRef?
    private var pendingDirty = Set<SessionProviderKind>()
    private var debounceWork: DispatchWorkItem?
    private let debounceInterval: TimeInterval = 0.35

    init(roots: [(SessionProviderKind, String)], onDirtyProviders: @escaping @Sendable (Set<SessionProviderKind>) -> Void) {
        self.mappings = roots
            .map { RootMapping(provider: $0.0, path: $0.1) }
            .sorted { $0.normalizedPrefix.count > $1.normalizedPrefix.count }
        self.onDirtyProviders = onDirtyProviders
    }

    deinit {
        stop()
    }

    func start() {
        queue.sync {
            guard streamRef == nil else { return }
            let fm = FileManager.default
            var watchDirs: [String] = []
            for m in mappings {
                if fm.fileExists(atPath: m.path) {
                    watchDirs.append(m.path)
                } else {
                    // 若子目录暂不存在，监听已存在的最近父目录（但绝不退到 home 根目录避免噪音）
                    let parent = (m.path as NSString).deletingLastPathComponent
                    if parent != NSHomeDirectory(), parent.count > NSHomeDirectory().count, fm.fileExists(atPath: parent) {
                        watchDirs.append(parent)
                    }
                }
            }
            let uniqueDirs = Array(Set(watchDirs))
            guard !uniqueDirs.isEmpty else { return }

            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )

            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagNoDefer
                    | kFSEventStreamCreateFlagWatchRoot
            )

            let callback: FSEventStreamCallback = { _, info, numEvents, eventPathsPtr, eventFlagsPtr, _ in
                guard let info else { return }
                let hub = Unmanaged<FileEventHub>.fromOpaque(info).takeUnretainedValue()
                let paths = Unmanaged<CFArray>.fromOpaque(eventPathsPtr).takeUnretainedValue() as? [String] ?? []
                let count = min(numEvents, paths.count)
                var dirty = Set<SessionProviderKind>()

                for i in 0..<count {
                    let flags = eventFlagsPtr[i]
                    if (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)) != 0 {
                        for p in SessionProviderKind.allCases { dirty.insert(p) }
                        break
                    }
                    let rawPath = paths[i]
                    if let matched = hub.mapPathToProvider(rawPath) {
                        dirty.insert(matched)
                    }
                }
                if !dirty.isEmpty {
                    hub.enqueueDirtyLocked(dirty)
                }
            }

            guard let stream = FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &context,
                uniqueDirs as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.15,
                flags
            ) else {
                return
            }

            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
            streamRef = stream
            Obs.collectLog.info("FileEventHub started watching \(uniqueDirs.count) root directories")
        }
    }

    func stop() {
        queue.sync {
            debounceWork?.cancel()
            debounceWork = nil
            pendingDirty.removeAll()
            if let stream = streamRef {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                streamRef = nil
            }
        }
    }

    private func mapPathToProvider(_ rawPath: String) -> SessionProviderKind? {
        let resolved = (rawPath as NSString).resolvingSymlinksInPath
        let withSlash = resolved.hasSuffix("/") ? resolved : resolved + "/"
        for m in mappings {
            if withSlash.hasPrefix(m.normalizedPrefix) || rawPath.hasPrefix(m.path) {
                guard isRelevantEventPath(resolved, for: m.provider) else { return nil }
                return m.provider
            }
        }
        return nil
    }

    /// 过滤客户端内部高频非状态文件（如 steps/tasks 日志、浏览器缓存），防止 FSEvents 触发刷新风暴
    private func isRelevantEventPath(_ path: String, for provider: SessionProviderKind) -> Bool {
        switch provider {
        case .antigravity:
            if path.contains("/.system_generated/tasks/") || path.contains("/.system_generated/steps/") {
                return false
            }
            return path.contains("conversation_summaries.db")
                || path.contains("/annotations/")
                || path.contains("/presence/")
                || path.hasSuffix("transcript.jsonl")
                || path.hasSuffix(".metadata.json")
        case .gpt:
            return path.hasSuffix(".sqlite")
                || path.hasSuffix(".sqlite-wal")
                || path.hasSuffix("codex.db")
                || path.hasSuffix("codex.db-wal")
                || path.hasSuffix(".jsonl")
        case .deepseek:
            return path.hasSuffix("workspace.json")
                || path.contains("/session_projcache/sessions/")
                || path.hasSuffix("session.lock")
        case .grokBot:
            return path.hasSuffix(".blob")
        case .claude:
            if path.contains("/Application Support/SessionIsland/") {
                return path.contains("/claude-events/") && path.hasSuffix(".json")
                    || path.hasSuffix("/dispatch-links.jsonl")
            }
            return path.hasSuffix(".json") || path.hasSuffix(".jsonl")
        }
    }

    private func enqueueDirtyLocked(_ dirty: Set<SessionProviderKind>) {
        pendingDirty.formUnion(dirty)
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let snapshot = self.pendingDirty
            self.pendingDirty.removeAll()
            guard !snapshot.isEmpty else { return }
            self.onDirtyProviders(snapshot)
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}
