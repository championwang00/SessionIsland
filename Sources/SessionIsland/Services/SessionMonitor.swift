import AppKit
import ApplicationServices
import Combine
import Foundation
@preconcurrency import UserNotifications

enum IslandPresentationMode: Equatable {
    case compact
    case expanded
}

struct PillUpdateBanner: Equatable {
    let id: UUID
    let item: SessionItem
    let statusSummary: String
}

/// C8：独立轻量汇总模型，仅在计数或横幅变化时发送通知，避免 `lastUpdated` / `allRecentItems` 触发根外壳重算
@MainActor
final class IslandSummaryState: ObservableObject {
    @Published var runningCount: Int = 0
    @Published var waitingInputCount: Int = 0
    @Published var unreadCount: Int = 0
    @Published var activeUpdateBanner: PillUpdateBanner? = nil

    func update(running: Int, waiting: Int, unread: Int) {
        if runningCount != running { runningCount = running }
        if waitingInputCount != waiting { waitingInputCount = waiting }
        if unreadCount != unread { unreadCount = unread }
    }
}

final class CollectorCache: @unchecked Sendable {
    private let lock = NSLock()
    private var lastByProvider: [SessionProviderKind: [SessionItem]] = [:]

    func merge(provider: SessionProviderKind, newItems: [SessionItem]?) -> [SessionItem] {
        lock.lock()
        defer { lock.unlock() }
        if let newItems {
            lastByProvider[provider] = newItems
            return newItems
        }
        return lastByProvider[provider] ?? []
    }
    func cached(provider: SessionProviderKind) -> [SessionItem]? {
        lock.lock()
        defer { lock.unlock() }
        return lastByProvider[provider]
    }
}

struct SessionCollector: Sendable {
    let antigravityProvider = AntigravityProvider()
    let codexProvider = CodexGPTProvider()
    let grokBotProvider = GrokBotProvider()
    let deepseekProvider = DeepSeekProvider()
    let claudeProvider = ClaudeProvider()

    var providers: [any SessionProvider] {
        [antigravityProvider, codexProvider, grokBotProvider, deepseekProvider, claudeProvider]
    }

    /// P2-1 / P2-3：聚合所有 SessionProvider 声明的根目录（供 FileEventHub 递归监听）
    var watchRootMappings: [(SessionProviderKind, String)] {
        providers.flatMap { p in p.watchRoots.map { (p.kind, $0) } }
    }

    private static let collectQueue = DispatchQueue(
        label: "com.sessionisland.collector.providers",
        qos: .utility,
        attributes: .concurrent
    )
    private static let inFlightLock = NSLock()
    private static var inFlightProviders: Set<SessionProviderKind> = []

    /// P2-3：并发采集所有脏 Provider，单 Provider 超时即不阻塞返回并复用 CollectorCache 上一帧；
    /// 后台同步采集脱离 Swift Concurrency 协作线程池，超时后完成时仍将真实结果回填至 cache，避免永远卡在旧帧
    func collectAllAsync(
        frontmostBundleId: String?,
        preferences: AppPreferences,
        includeIdleHistory: Bool,
        cache: CollectorCache? = nil,
        dirtyProviders: Set<SessionProviderKind>? = nil,
        timeoutMs: UInt64 = 2000,
        onLateCompletion: (@Sendable (SessionProviderKind) -> Void)? = nil
    ) async -> (items: [SessionItem], diagnostics: [ProviderDiagnostics]) {
        let totalState = Obs.collectSignpost.beginInterval("collectAllAsync")
        defer { Obs.collectSignpost.endInterval("collectAllAsync", totalState) }

        let context = ProviderCollectContext(
            frontmostBundleId: frontmostBundleId,
            preferences: preferences,
            includeIdleHistory: includeIdleHistory
        )

        var toRun: [any SessionProvider] = []
        var cachedByKind: [SessionProviderKind: [SessionItem]] = [:]
        for p in providers {
            let needsRun: Bool
            if let dirtyProviders {
                needsRun = dirtyProviders.contains(p.kind) || cache?.cached(provider: p.kind) == nil
            } else {
                needsRun = true
            }
            if needsRun {
                toRun.append(p)
            } else {
                cachedByKind[p.kind] = cache?.cached(provider: p.kind) ?? []
            }
        }

        var resultsByKind = cachedByKind
        var diags: [ProviderDiagnostics] = []

        await withTaskGroup(of: ProviderResult.self) { group in
            for provider in toRun {
                group.addTask {
                    await Self.runWithTimeout(
                        provider: provider,
                        context: context,
                        timeoutMs: timeoutMs,
                        cache: cache,
                        onLateCompletion: onLateCompletion
                    )
                }
            }
            for await res in group {
                diags.append(res.diagnostics)
                let merged = cache?.merge(provider: res.kind, newItems: res.items) ?? (res.items ?? [])
                resultsByKind[res.kind] = merged
            }
        }

        var all: [SessionItem] = []
        for p in providers {
            all.append(contentsOf: resultsByKind[p.kind] ?? [])
        }
        return (finalizeCollectedItems(all), diags)
    }

    /// 绑定跨端派发父子关系，并按统一协议为任意 Provider 补齐缺失的空闲上下文父节点（支持多级父子链）
    func finalizeCollectedItems(_ rawItems: [SessionItem], resolver: DispatchLinkResolver = .shared) -> [SessionItem] {
        var result = resolver.applyParentLinks(to: rawItems)
        let providerByKind: [SessionProviderKind: any SessionProvider] = Dictionary(
            uniqueKeysWithValues: providers.map { ($0.kind, $0) }
        )
        var presentKeys = Set(result.map(\.key))
        var queriedTokens = Set<String>()

        // 最多补齐 3 层祖先（如 Claude -> GPT -> Antigravity），避免循环
        for _ in 0..<3 {
            var missingIdsByProvider: [SessionProviderKind: Set<String>] = [:]
            for item in result {
                guard let pKey = item.parentKey, !presentKeys.contains(pKey) else { continue }
                guard let (prov, rawId) = Self.parseParentKey(pKey) else { continue }
                let token = "\(prov.rawValue)::\(rawId)"
                guard queriedTokens.insert(token).inserted else { continue }
                missingIdsByProvider[prov, default: []].insert(rawId)
            }
            guard !missingIdsByProvider.isEmpty else { break }

            var newlyAdded: [SessionItem] = []
            for (prov, ids) in missingIdsByProvider {
                guard let provider = providerByKind[prov] else { continue }
                let parents = provider.loadContextParentItems(forIds: ids)
                for p in parents where !presentKeys.contains(p.key) {
                    presentKeys.insert(p.key)
                    newlyAdded.append(p)
                }
            }
            guard !newlyAdded.isEmpty else { break }
            result.append(contentsOf: newlyAdded)
            // 对新补齐的父节点再应用一次派发关系，以便发现其自身的父节点（多级链）
            result = resolver.applyParentLinks(to: result)
            presentKeys = Set(result.map(\.key))
        }
        return result
    }

    private static func parseParentKey(_ parentKey: String) -> (SessionProviderKind, String)? {
        guard let colonIdx = parentKey.firstIndex(of: ":") else { return nil }
        let prefix = String(parentKey[..<colonIdx])
        var rest = String(parentKey[parentKey.index(after: colonIdx)...])
        guard let prov = SessionProviderKind(rawValue: prefix), !rest.isEmpty else { return nil }
        if prov == .claude && rest.hasPrefix("cowork:") { return nil }
        if prov == .gpt && rest.hasPrefix("exec:") {
            rest = String(rest.dropFirst("exec:".count))
        }
        return rest.isEmpty ? nil : (prov, rest)
    }

    /// 单 Provider 超时保护（真正可脱离的并发采集：
    /// 1) 同步采集在独立 GCD 并发队列执行，不占满 Swift Concurrency 协作线程池；
    /// 2) 超过 timeoutMs 立即返回 items=nil 复用上一帧，不再被同步任务拖死；
    /// 3) 同 Provider 单飞去重，慢任务最终完成时自动回填 cache 并触发轻刷新，绝不丢弃新状态）
    private static func runWithTimeout(
        provider: any SessionProvider,
        context: ProviderCollectContext,
        timeoutMs: UInt64,
        cache: CollectorCache?,
        onLateCompletion: (@Sendable (SessionProviderKind) -> Void)?
    ) async -> ProviderResult {
        let kind = provider.kind
        let alreadyRunning: Bool = {
            inFlightLock.lock()
            defer { inFlightLock.unlock() }
            if inFlightProviders.contains(kind) {
                return true
            }
            inFlightProviders.insert(kind)
            return false
        }()

        if alreadyRunning {
            return ProviderResult(
                kind: kind,
                items: nil,
                diagnostics: ProviderDiagnostics(
                    kind: kind,
                    durationMs: 0,
                    itemCount: 0,
                    source: "in_flight_reuse_cache",
                    degradedReason: "in_flight_reuse_cache"
                )
            )
        }

        return await withCheckedContinuation { continuation in
            let stateLock = NSLock()
            var finished = false

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + .milliseconds(Int(timeoutMs)))
            timer.setEventHandler {
                stateLock.lock()
                if finished {
                    stateLock.unlock()
                    return
                }
                finished = true
                stateLock.unlock()
                timer.cancel()

                continuation.resume(returning: ProviderResult(
                    kind: kind,
                    items: nil,
                    diagnostics: ProviderDiagnostics(
                        kind: kind,
                        durationMs: Int(timeoutMs),
                        itemCount: 0,
                        source: "timeout",
                        degradedReason: "timeout>\(timeoutMs)ms"
                    )
                ))
            }
            timer.resume()

            collectQueue.async {
                let res = provider.collectSync(context: context)

                inFlightLock.lock()
                inFlightProviders.remove(kind)
                inFlightLock.unlock()

                stateLock.lock()
                let wasTimedOut = finished
                finished = true
                stateLock.unlock()
                timer.cancel()

                if wasTimedOut {
                    if let items = res.items {
                        _ = cache?.merge(provider: kind, newItems: items)
                        onLateCompletion?(kind)
                    }
                } else {
                    continuation.resume(returning: res)
                }
            }
        }
    }

    func collectAll(
        frontmostBundleId: String?,
        preferences: AppPreferences,
        includeIdleHistory: Bool,
        cache: CollectorCache? = nil,
        dirtyProviders: Set<SessionProviderKind>? = nil
    ) -> [SessionItem] {
        var all: [SessionItem] = []
        let totalState = Obs.collectSignpost.beginInterval("collectAll")
        defer { Obs.collectSignpost.endInterval("collectAll", totalState) }

        func shouldCollect(_ kind: SessionProviderKind) -> Bool {
            guard let dirtyProviders else { return true }
            if dirtyProviders.contains(kind) { return true }
            return cache?.cached(provider: kind) == nil
        }

        if shouldCollect(.antigravity) {
            let s = Obs.collectSignpost.beginInterval("provider", "antigravity")
            let agy = antigravityProvider.collect(frontmostBundleId: frontmostBundleId, preferences: preferences, includeIdleHistory: includeIdleHistory)
            Obs.collectSignpost.endInterval("provider", s)
            all.append(contentsOf: cache?.merge(provider: .antigravity, newItems: agy) ?? (agy ?? []))
        } else {
            all.append(contentsOf: cache?.cached(provider: .antigravity) ?? [])
        }

        if shouldCollect(.gpt) {
            let s = Obs.collectSignpost.beginInterval("provider", "gpt")
            let codex = codexProvider.collect(frontmostBundleId: frontmostBundleId, preferences: preferences, includeIdleHistory: includeIdleHistory)
            Obs.collectSignpost.endInterval("provider", s)
            all.append(contentsOf: cache?.merge(provider: .gpt, newItems: codex) ?? (codex ?? []))
        } else {
            all.append(contentsOf: cache?.cached(provider: .gpt) ?? [])
        }

        if shouldCollect(.grokBot) {
            let s = Obs.collectSignpost.beginInterval("provider", "grokBot")
            let grok = grokBotProvider.collect(frontmostBundleId: frontmostBundleId, preferences: preferences, includeIdleHistory: includeIdleHistory)
            Obs.collectSignpost.endInterval("provider", s)
            all.append(contentsOf: cache?.merge(provider: .grokBot, newItems: grok) ?? (grok ?? []))
        } else {
            all.append(contentsOf: cache?.cached(provider: .grokBot) ?? [])
        }

        if shouldCollect(.deepseek) {
            let s = Obs.collectSignpost.beginInterval("provider", "deepseek")
            let dsh = deepseekProvider.collect(frontmostBundleId: frontmostBundleId, preferences: preferences, includeIdleHistory: includeIdleHistory)
            Obs.collectSignpost.endInterval("provider", s)
            all.append(contentsOf: cache?.merge(provider: .deepseek, newItems: dsh) ?? (dsh ?? []))
        } else {
            all.append(contentsOf: cache?.cached(provider: .deepseek) ?? [])
        }

        if shouldCollect(.claude) {
            let s = Obs.collectSignpost.beginInterval("provider", "claude")
            let claude = claudeProvider.collect(frontmostBundleId: frontmostBundleId, preferences: preferences, includeIdleHistory: includeIdleHistory)
            Obs.collectSignpost.endInterval("provider", s)
            all.append(contentsOf: cache?.merge(provider: .claude, newItems: claude) ?? (claude ?? []))
        } else {
            all.append(contentsOf: cache?.cached(provider: .claude) ?? [])
        }

        return finalizeCollectedItems(all)
    }
}

@MainActor
final class SessionMonitor: ObservableObject {
    static let shared = SessionMonitor()

    let summaryState = IslandSummaryState()

    @Published private(set) var items: [SessionItem] = []
    @Published private(set) var allRecentItems: [SessionItem] = []
    @Published private(set) var allContextItems: [SessionItem] = []
    @Published var expandedParentKeys: Set<String> = []
    @Published private(set) var lastUpdated: Date = Date()
    @Published var presentationMode: IslandPresentationMode = .compact
    @Published var activeUpdateBanner: PillUpdateBanner? = nil {
        didSet {
            if summaryState.activeUpdateBanner != activeUpdateBanner {
                summaryState.activeUpdateBanner = activeUpdateBanner
            }
        }
    }
    @Published var isPinned: Bool = false
    @Published var showSettings: Bool = false
    @Published var statusFilter: StatusFilter = .allAttention {
        didSet {
            if statusFilter != oldValue {
                scrollToTopToken &+= 1
            }
            if statusFilter == .recent && oldValue != .recent {
                refreshNow(includeHistoryOverride: true)
            }
        }
    }
    @Published var providerFilter: SessionProviderKind? = nil {
        didSet {
            if providerFilter != oldValue {
                scrollToTopToken &+= 1
            }
        }
    }
    @Published private(set) var scrollToTopToken: Int = 0
    @Published private(set) var axPermissionHintVisible: Bool = false
    @Published private(set) var isAXTrusted: Bool = true

    private var hasLoadedInitialRecent = false

    private let preferences = AppPreferences.shared
    private let workerQueue = DispatchQueue(label: "com.sessionisland.monitor", qos: .utility)
    private let collector = SessionCollector()
    private let collectorCache = CollectorCache()
    private var lastAXCheckAt: Date = .distantPast
    private var lastPrewarmAt: Date = .distantPast
    private var lastWrittenAXDiag: AXAccessDiagnostics?

    private struct SessionSignature: Equatable {
        let phase: SessionPhase
        let stepCount: Int
        let updatedSec: Int64
    }

    private var previousSignatures: [String: SessionSignature] = [:]
    private var hasCompletedInitialScan = false

    private var pollTimer: Timer?
    private var bannerDismissTask: Task<Void, Never>?
    private var fileEventHub: FileEventHub?
    private var queuedDirtyProviders: Set<SessionProviderKind> = []
    private var queuedFullRefresh = false
    private var queuedCacheOnlyRefresh = false
    private var isScanning = false
    private var jumpRunningCursor = 0
    private var workspaceObservers: [NSObjectProtocol] = []

    var runningCount: Int {
        items.filter { $0.phase == .running }.count
    }

    var waitingInputCount: Int {
        items.filter { $0.phase == .waitingInput }.count
    }

    var unreadCount: Int {
        items.filter { $0.phase == .completedUnread }.count
    }

    var totalAttentionCount: Int {
        items.count
    }

    var runningItems: [SessionItem] {
        items.filter { $0.phase == .running || $0.phase == .waitingInput }
    }

    var filteredDisplayItems: [SessionItem] {
        if statusFilter == .recent {
            return allRecentItems.filter { item in
                (providerFilter == nil) || (item.provider == providerFilter)
            }
        }
        return items.filter { item in
            let matchesStatus = statusFilter.matches(item.phase)
            let matchesProvider = (providerFilter == nil) || (item.provider == providerFilter)
            return matchesStatus && matchesProvider
        }
    }

    /// 树状展示节点：全平台视图同时展示跨端与同端父子层级；单平台筛选时保留同端父子层级、不混入其他平台父节点
    var filteredTreeNodes: [SessionTreeNode] {
        let display = filteredDisplayItems
        let rawPool = statusFilter == .recent ? allRecentItems : allContextItems
        let pool: [SessionItem]
        if let providerFilter {
            pool = rawPool.filter { $0.provider == providerFilter }
        } else {
            pool = rawPool
        }
        return SessionTreeBuilder.build(
            displayItems: display,
            contextPool: pool,
            enableHierarchy: true,
            sortByLastUsed: statusFilter == .recent,
            expandedParentKeys: expandedParentKeys
        )
    }

    func toggleParentExpanded(_ key: String) {
        if expandedParentKeys.contains(key) {
            expandedParentKeys.remove(key)
        } else {
            expandedParentKeys.insert(key)
        }
    }

    var availableProviders: [SessionProviderKind] {
        let present = Set((statusFilter == .recent ? allRecentItems : items).map { $0.provider })
        var base: [SessionProviderKind] = [.antigravity, .gpt, .grokBot, .deepseek]
        if present.contains(.claude) || FileManager.default.fileExists(atPath: SessionProviderKind.claude.appPath) {
            base.append(.claude)
        }
        return base
    }

    func count(for status: StatusFilter) -> Int {
        if status == .recent {
            return allRecentItems.count
        }
        return items.filter { status.matches($0.phase) }.count
    }

    func count(for provider: SessionProviderKind?) -> Int {
        let statusMatched: [SessionItem]
        if statusFilter == .recent {
            statusMatched = allRecentItems
        } else {
            statusMatched = items.filter { statusFilter.matches($0.phase) }
        }
        guard let provider else { return statusMatched.count }
        return statusMatched.filter { $0.provider == provider }.count
    }

    private init() {}

    func start() {
        setupFileWatchers()
        setupWorkspaceObservers()
        GrokAXObserver.shared.start { [weak self] in
            self?.refreshNow(dirtyProviders: [.grokBot])
        }
        ChatGPTAXObserver.shared.start { [weak self] in
            self?.refreshNow(dirtyProviders: [.gpt])
        }

        // P2-1：事件驱动为主，兜底轮询降至 15s
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
        if let pollTimer {
            RunLoop.main.add(pollTimer, forMode: .common)
        }
        refreshNow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.refreshAXTrustState(forceWriteSnapshot: true)
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        fileEventHub?.stop()
        fileEventHub = nil
        GrokAXObserver.shared.stop()
        ChatGPTAXObserver.shared.stop()
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
    }

    func setAXPermissionHint(_ visible: Bool) {
        axPermissionHintVisible = visible
    }

    func refreshAXTrustState(forceWriteSnapshot: Bool = false, allowPrewarm: Bool = false) {
        let now = Date()
        if !forceWriteSnapshot && isAXTrusted && now.timeIntervalSince(lastAXCheckAt) < 30.0 {
            return
        }
        lastAXCheckAt = now

        // B1：主线程绝不做跨进程 AX 探测；先读本地 AXIsProcessTrusted()，跨进程 live probe 移至后台队列并缓存 30s
        let localTrusted = AXIsProcessTrusted()
        if localTrusted && !isAXTrusted {
            isAXTrusted = true
            axPermissionHintVisible = false
        }

        SessionNavigator.shared.checkEffectiveAccessibilityAccessAsync(
            includeLinkCount: forceWriteSnapshot,
            force: forceWriteSnapshot
        ) { [weak self] diag in
            DispatchQueue.main.async {
                guard let self else { return }
                let trusted = diag.effectiveAXTrusted
                if self.isAXTrusted != trusted {
                    self.isAXTrusted = trusted
                }
                if trusted {
                    if self.axPermissionHintVisible {
                        self.axPermissionHintVisible = false
                    }
                    if !GrokAXObserver.shared.isObserving {
                        GrokAXObserver.shared.attachIfRunning()
                    }
                    if !ChatGPTAXObserver.shared.isObserving {
                        ChatGPTAXObserver.shared.attachIfRunning()
                    }
                    let checkNow = Date()
                    if forceWriteSnapshot || allowPrewarm || checkNow.timeIntervalSince(self.lastPrewarmAt) >= 30.0 {
                        self.lastPrewarmAt = checkNow
                        self.workerQueue.async {
                            SessionNavigator.shared.prewarmElectronAccessibility()
                        }
                    }
                }

                let shouldWrite = forceWriteSnapshot
                    || self.lastWrittenAXDiag?.effectiveAXTrusted != diag.effectiveAXTrusted
                    || self.lastWrittenAXDiag?.liveProbeErrorCode != diag.liveProbeErrorCode

                if shouldWrite {
                    self.lastWrittenAXDiag = diag
                    self.writeRuntimeStatusSnapshot(diag)
                }
            }
        }
    }

    private func writeRuntimeStatusSnapshot(_ diag: AXAccessDiagnostics) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport.appendingPathComponent("SessionIsland", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("runtime_status.json")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(diag) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func refreshNow(includeHistoryOverride: Bool? = nil, dirtyProviders: Set<SessionProviderKind>? = nil) {
        refreshAXTrustState()
        if isScanning {
            if let dirtyProviders {
                if dirtyProviders.isEmpty {
                    queuedCacheOnlyRefresh = true
                } else {
                    queuedDirtyProviders.formUnion(dirtyProviders)
                }
            } else {
                queuedFullRefresh = true
            }
            return
        }
        isScanning = true

        // C5：面板收起且不在「最近」页时跳过全部历史计算；仅首次启动或展开在「最近」页时补算
        let includeIdleHistory = includeHistoryOverride
            ?? (!hasLoadedInitialRecent || (presentationMode == .expanded && statusFilter == .recent))
        let effectiveDirty: Set<SessionProviderKind>? = (dirtyProviders?.isEmpty == true)
            ? []
            : (includeIdleHistory ? nil : dirtyProviders)
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let prefs = preferences
        let localCollector = collector
        let cache = collectorCache

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let (collected, diags) = await localCollector.collectAllAsync(
                frontmostBundleId: frontBundle,
                preferences: prefs,
                includeIdleHistory: includeIdleHistory,
                cache: cache,
                dirtyProviders: effectiveDirty,
                timeoutMs: 2000,
                onLateCompletion: { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.refreshNow(dirtyProviders: [])
                    }
                }
            )
            for d in diags where d.degradedReason != nil {
                Obs.collectLog.warning("provider=\(d.kind.rawValue, privacy: .public) degraded=\(d.degradedReason ?? "", privacy: .public) ms=\(d.durationMs)")
            }
            let refreshedProviders = Set(diags.filter { $0.degradedReason == nil }.map(\.kind))
            let reconciled = ViewReceiptStore.shared.reconcileAndFilterDismissedUnread(
                items: collected,
                refreshedProviders: refreshedProviders
            )
            let attentionOnly = reconciled
                .filter { $0.phase.isActionable }
                .sorted { lhs, rhs in
                    if lhs.phase.sortPriority != rhs.phase.sortPriority {
                        return lhs.phase.sortPriority < rhs.phase.sortPriority
                    }
                    return lhs.updatedAt > rhs.updatedAt
                }
            let recentAll: [SessionItem]? = includeIdleHistory ? Self.buildSortedRecentList(from: reconciled) : nil

            let newlyCompleted = ViewReceiptStore.shared.consumeNewlyCompletedItems(from: attentionOnly)

            await MainActor.run {
                let itemsChanged = (self.items != attentionOnly)
                let contextChanged = (self.allContextItems != reconciled)
                let recentChanged = (recentAll != nil && self.allRecentItems != recentAll!)
                if contextChanged {
                    self.allContextItems = reconciled
                }
                if itemsChanged {
                    self.items = attentionOnly
                    self.summaryState.update(
                        running: attentionOnly.filter { $0.phase == .running }.count,
                        waiting: attentionOnly.filter { $0.phase == .waitingInput }.count,
                        unread: attentionOnly.filter { $0.phase == .completedUnread }.count
                    )
                }
                if let recentAll {
                    self.hasLoadedInitialRecent = true
                    if recentChanged {
                        self.allRecentItems = recentAll
                    }
                }
                if itemsChanged || recentChanged {
                    self.lastUpdated = Date()
                }
                self.isScanning = false

                self.detectPillUpdates(from: attentionOnly)
                if let firstDone = newlyCompleted.first {
                    self.handleNewlyCompletedNotification(firstDone)
                }

                // 若扫描期间有 FSEvents 新脏事件或慢 Provider 迟到回填缓存，立刻补刷
                if self.queuedFullRefresh {
                    self.queuedFullRefresh = false
                    self.queuedDirtyProviders.removeAll()
                    self.queuedCacheOnlyRefresh = false
                    self.refreshNow()
                } else if !self.queuedDirtyProviders.isEmpty {
                    let nextDirty = self.queuedDirtyProviders
                    self.queuedDirtyProviders.removeAll()
                    self.queuedCacheOnlyRefresh = false
                    self.refreshNow(dirtyProviders: nextDirty)
                } else if self.queuedCacheOnlyRefresh {
                    self.queuedCacheOnlyRefresh = false
                    self.refreshNow(dirtyProviders: [])
                }
            }
        }
    }

    nonisolated private static func buildSortedRecentList(from collected: [SessionItem]) -> [SessionItem] {
        var perProviderRecent: [SessionItem] = []
        for kind in SessionProviderKind.allCases {
            let sliced = collected
                .filter { $0.provider == kind }
                .sorted { $0.lastUsedAt > $1.lastUsedAt }
                .prefix(20)
            perProviderRecent.append(contentsOf: sliced)
        }
        return perProviderRecent.sorted { $0.lastUsedAt > $1.lastUsedAt }
    }

    /// 供 `--dump-sessions` CLI 诊断直接调用
    nonisolated static func dumpSessionsSync() -> [SessionItem] {
        let localCollector = SessionCollector()
        let prefs = AppPreferences.shared
        return localCollector.collectAll(frontmostBundleId: nil, preferences: prefs, includeIdleHistory: false)
            .filter { $0.phase.isActionable }
            .sorted {
                if $0.phase.sortPriority != $1.phase.sortPriority {
                    return $0.phase.sortPriority < $1.phase.sortPriority
                }
                return $0.updatedAt > $1.updatedAt
            }
    }

    /// 供 `--dump-recent` CLI 诊断直接调用
    nonisolated static func dumpRecentSessionsSync() -> [SessionItem] {
        let localCollector = SessionCollector()
        let prefs = AppPreferences.shared
        let collected = localCollector.collectAll(frontmostBundleId: nil, preferences: prefs, includeIdleHistory: true)
        return buildSortedRecentList(from: collected)
    }

    // MARK: - 哪个 Session 更新，顶部胶囊就变长播报哪个

    private func detectPillUpdates(from currentItems: [SessionItem]) {
        var nextSignatures: [String: SessionSignature] = [:]
        var changedItems: [SessionItem] = []

        for item in currentItems {
            let sig = SessionSignature(
                phase: item.phase,
                stepCount: item.stepCount ?? 0,
                updatedSec: Int64(item.updatedAt.timeIntervalSince1970)
            )
            nextSignatures[item.key] = sig

            if hasCompletedInitialScan {
                if let prev = previousSignatures[item.key] {
                    let stepAdvanced = sig.stepCount > prev.stepCount
                    let phaseChanged = sig.phase != prev.phase
                    let timeAdvanced = sig.updatedSec > prev.updatedSec + 1
                    if stepAdvanced || phaseChanged || timeAdvanced {
                        changedItems.append(item)
                    }
                } else {
                    changedItems.append(item)
                }
            }
        }

        previousSignatures = nextSignatures

        if !hasCompletedInitialScan {
            hasCompletedInitialScan = true
            if let first = currentItems.first, preferences.showToastOnCompletion {
                triggerPillBanner(for: first, duration: 3.2)
            }
            return
        }

        if let priorityItem = changedItems.sorted(by: {
            if $0.phase == .completedUnread && $1.phase != .completedUnread { return true }
            if $0.phase != .completedUnread && $1.phase == .completedUnread { return false }
            return $0.updatedAt > $1.updatedAt
        }).first {
            if preferences.showToastOnCompletion || priorityItem.phase == .running || priorityItem.phase == .waitingInput {
                triggerPillBanner(for: priorityItem, duration: 4.2)
            }
        }
    }

    private func triggerPillBanner(for item: SessionItem, duration: TimeInterval) {
        let summary: String
        if let custom = item.statusLabelOverride, !custom.isEmpty {
            summary = custom
        } else {
            switch item.phase {
            case .running:
                if let steps = item.stepCount, steps > 0 {
                    summary = "\(steps)步 进行中"
                } else {
                    summary = "进行中"
                }
            case .waitingInput:
                summary = "待处理"
            case .completedUnread:
                summary = "未读"
            case .idleRead:
                summary = "已读"
            }
        }

        activeUpdateBanner = PillUpdateBanner(id: UUID(), item: item, statusSummary: summary)

        bannerDismissTask?.cancel()
        bannerDismissTask = Task { [weak self] in
            let ns = UInt64(duration * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self else { return }
            self.activeUpdateBanner = nil
        }
    }

    // MARK: - User Actions & Island Transitions

    func toggleExpanded() {
        showSettings = false
        switch presentationMode {
        case .expanded:
            if !isPinned {
                presentationMode = .compact
            }
        case .compact:
            presentationMode = .expanded
            refreshNow()
        }
    }

    func expand() {
        if presentationMode != .expanded {
            presentationMode = .expanded
            refreshNow()
        }
    }

    func collapse(force: Bool = false) {
        if isPinned && !force { return }
        showSettings = false
        presentationMode = .compact
    }

    func sessionItem(forKey key: String) -> SessionItem? {
        allContextItems.first { $0.key == key }
            ?? items.first { $0.key == key }
            ?? allRecentItems.first { $0.key == key }
    }

    func openSession(_ item: SessionItem) {
        if activeUpdateBanner?.item.key == item.key {
            activeUpdateBanner = nil
        }
        let parentItem = item.parentKey.flatMap { sessionItem(forKey: $0) }
        let needsAX = (item.provider == .antigravity || item.provider == .deepseek)
        if needsAX && !SessionNavigator.shared.isAccessibilityTrusted() {
            refreshAXTrustState(forceWriteSnapshot: true)
            setAXPermissionHint(true)
            SessionNavigator.shared.openSession(item, parentItem: parentItem)
            // 保持面板展开（若原为紧凑播报点击则展开面板），方便用户直接看到「加入辅助功能」指引，绝不弹系统框
            expand()
            return
        }
        // 仅无原生已读回执的客户端在 .completedUnread 时写入本地已读，绝不压制原生客户端或 waitingInput
        if Self.supportsLocalAcknowledge(item) {
            if item.provider == .gpt {
                CodexGPTProvider.markSessionViewed(title: item.title, rawId: item.rawId)
            } else {
                ViewReceiptStore.shared.markCardClicked(for: item)
            }
        }
        SessionNavigator.shared.openSession(item, parentItem: parentItem)
        if !isPinned {
            collapse()
        }
        refreshNow()
        for delay in [0.45, 1.1, 2.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.refreshNow()
            }
        }
    }

    func openFilterPage(for provider: SessionProviderKind) {
        let sample = (statusFilter == .recent ? allRecentItems : items).first { $0.provider == provider }
        SessionNavigator.shared.openFilterPage(for: provider, sampleItem: sample)
        if !isPinned {
            collapse()
        }
    }

    func jumpToNextRunningSession() {
        let running = runningItems
        guard !running.isEmpty else {
            expand()
            return
        }
        let idx = jumpRunningCursor % running.count
        jumpRunningCursor = (idx + 1) % running.count
        let target = running[idx]
        openSession(target)
    }

    /// A7：本地回执只对「无原生已读状态」的端生效（DeepSeek 与后台完成的云端 ChatGPT 对话）
    nonisolated static func supportsLocalAcknowledge(_ item: SessionItem) -> Bool {
        if item.provider == .deepseek && item.phase == .completedUnread {
            return true
        }
        if item.provider == .gpt && item.phase == .completedUnread {
            return item.explain?.contains("unseen completion") == true
        }
        return false
    }

    /// 当前筛选条件下的未读条目（用于「一键已读」；不含进行中/待处理及运行防抖期会话，「最近」页不触发）
    var filteredUnreadItems: [SessionItem] {
        guard statusFilter != .recent else { return [] }
        let store = ViewReceiptStore.shared
        return filteredDisplayItems.filter { item in
            item.phase == .completedUnread && !store.isWithinRunningGracePeriod(key: item.key)
        }
    }

    var filteredUnreadCount: Int {
        filteredUnreadItems.count
    }

    /// 「全部标为已看」可作用的条目数（保留兼容）
    var locallyAcknowledgeableCount: Int {
        filteredUnreadCount
    }

    func acknowledge(_ item: SessionItem) {
        if activeUpdateBanner?.item.key == item.key {
            activeUpdateBanner = nil
        }
        guard item.phase == .completedUnread else { return }
        if item.provider == .gpt {
            CodexGPTProvider.markSessionViewed(title: item.title, rawId: item.rawId)
        }
        ViewReceiptStore.shared.markUnreadItemsDismissed([item])
        items.removeAll { $0.key == item.key && $0.phase == .completedUnread }
        summaryState.update(
            running: items.filter { $0.phase == .running }.count,
            waiting: items.filter { $0.phase == .waitingInput }.count,
            unread: items.filter { $0.phase == .completedUnread }.count
        )
        previousSignatures.removeValue(forKey: item.key)
        refreshNow()
    }

    /// 一键已读：仅将当前筛选出的未读内容标记为已读，进行中与待处理会话始终保留并直接展示；后续有新进度变化时自动再次出现
    func markFilteredUnreadAsRead() {
        let targets = filteredUnreadItems
        guard !targets.isEmpty else { return }

        for item in targets where item.provider == .gpt {
            CodexGPTProvider.markSessionViewed(title: item.title, rawId: item.rawId)
        }
        ViewReceiptStore.shared.markUnreadItemsDismissed(targets)

        let targetKeys = Set(targets.map(\.key))
        // 严格仅移除处于 completedUnread 的目标，绝不误删任何进行中 / 待输入会话
        items.removeAll { $0.phase == .completedUnread && targetKeys.contains($0.key) }
        summaryState.update(
            running: items.filter { $0.phase == .running }.count,
            waiting: items.filter { $0.phase == .waitingInput }.count,
            unread: items.filter { $0.phase == .completedUnread }.count
        )
        if !allRecentItems.isEmpty {
            allRecentItems = allRecentItems.map { item in
                (targetKeys.contains(item.key) && item.phase == .completedUnread)
                    ? item.markedLocallyRead()
                    : item
            }
        }
        for key in targetKeys {
            previousSignatures.removeValue(forKey: key)
        }
        if let banner = activeUpdateBanner, targetKeys.contains(banner.item.key) {
            activeUpdateBanner = nil
        }

        // 若用户在「待处理」标签或单平台筛选下点击一键已读，清完未读后绝不能停留在空视图把进行中的会话隐藏起来
        if filteredDisplayItems.isEmpty && !items.isEmpty {
            if statusFilter == .waitingInput {
                statusFilter = .allAttention
            }
            if filteredDisplayItems.isEmpty && providerFilter != nil {
                providerFilter = nil
            }
        }
        scrollToTopToken &+= 1
        lastUpdated = Date()
        refreshNow()
    }

    func acknowledgeAllUnread() {
        markFilteredUnreadAsRead()
    }

    private func handleNewlyCompletedNotification(_ item: SessionItem) {
        guard preferences.sendSystemNotification else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "\(item.provider.displayName) 任务已完成"
            content.body = item.title
            content.sound = .default
            let req = UNNotificationRequest(identifier: "done-\(item.key)", content: content, trigger: nil)
            center.add(req, withCompletionHandler: nil)
        }
    }

    // MARK: - File Watchers & App Activation Observers

    private func setupWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let obs = nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                CodexGPTProvider.invalidateLiveSidebarCache()
                self?.refreshAXTrustState(forceWriteSnapshot: false, allowPrewarm: true)
                self?.refreshNow()
            }
        }
        workspaceObservers.append(obs)
    }

    private func setupFileWatchers() {
        fileEventHub?.stop()
        // 确保 claude-events 目录存在，以便 FSEvents 直接监听
        let eventsDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/SessionIsland/claude-events")
        try? FileManager.default.createDirectory(atPath: eventsDir, withIntermediateDirectories: true)

        let hub = FileEventHub(roots: collector.watchRootMappings) { [weak self] dirty in
            DispatchQueue.main.async {
                self?.refreshNow(dirtyProviders: dirty)
            }
        }
        hub.start()
        fileEventHub = hub
    }
}
