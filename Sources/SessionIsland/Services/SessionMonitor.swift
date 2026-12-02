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

    /// P2-3：withTaskGroup 并发采集所有脏 Provider，单 Provider 300ms 超时即复用 CollectorCache 上一帧
    func collectAllAsync(
        frontmostBundleId: String?,
        preferences: AppPreferences,
        includeIdleHistory: Bool,
        cache: CollectorCache? = nil,
        dirtyProviders: Set<SessionProviderKind>? = nil,
        timeoutMs: UInt64 = 300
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
                    await Self.runWithTimeout(provider: provider, context: context, timeoutMs: timeoutMs)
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
        return (all, diags)
    }

    /// 单 Provider 超时保护（非阻塞竞速：超时即返回 items=nil + degradedReason，外层复用上一帧）
    private static func runWithTimeout(
        provider: any SessionProvider,
        context: ProviderCollectContext,
        timeoutMs: UInt64
    ) async -> ProviderResult {
        await withTaskGroup(of: ProviderResult.self) { group in
            group.addTask(priority: .utility) {
                await provider.collect(context: context)
            }
            group.addTask(priority: .utility) {
                try? await Task.sleep(nanoseconds: timeoutMs * 1_000_000)
                return ProviderResult(
                    kind: provider.kind,
                    items: nil,
                    diagnostics: ProviderDiagnostics(
                        kind: provider.kind,
                        durationMs: Int(timeoutMs),
                        itemCount: 0,
                        source: "timeout",
                        degradedReason: "timeout>\(timeoutMs)ms"
                    )
                )
            }
            let first = await group.next()!
            group.cancelAll()
            return first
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

        return all
    }
}

@MainActor
final class SessionMonitor: ObservableObject {
    static let shared = SessionMonitor()

    let summaryState = IslandSummaryState()

    @Published private(set) var items: [SessionItem] = []
    @Published private(set) var allRecentItems: [SessionItem] = []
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
    @Published var isHoveringIsland: Bool = false
    @Published var showSettings: Bool = false
    @Published var statusFilter: StatusFilter = .allAttention {
        didSet {
            if statusFilter == .recent && oldValue != .recent {
                refreshNow(includeHistoryOverride: true)
            }
        }
    }
    @Published var providerFilter: SessionProviderKind? = nil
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
    private var hoverExpandTask: Task<Void, Never>?
    private var hoverCollapseTask: Task<Void, Never>?
    private var fileEventHub: FileEventHub?
    private var queuedDirtyProviders: Set<SessionProviderKind> = []
    private var queuedFullRefresh = false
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
                queuedDirtyProviders.formUnion(dirtyProviders)
            } else {
                queuedFullRefresh = true
            }
            return
        }
        isScanning = true

        // C5：面板收起且不在「最近」页时跳过全部历史计算；仅首次启动或展开在「最近」页时补算
        let includeIdleHistory = includeHistoryOverride
            ?? (!hasLoadedInitialRecent || (presentationMode == .expanded && statusFilter == .recent))
        let effectiveDirty: Set<SessionProviderKind>? = includeIdleHistory ? nil : dirtyProviders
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
                timeoutMs: 300
            )
            for d in diags where d.degradedReason != nil {
                Obs.collectLog.warning("provider=\(d.kind.rawValue, privacy: .public) degraded=\(d.degradedReason ?? "", privacy: .public) ms=\(d.durationMs)")
            }
            let attentionOnly = collected
                .filter { $0.phase.isActionable }
                .sorted { lhs, rhs in
                    if lhs.phase.sortPriority != rhs.phase.sortPriority {
                        return lhs.phase.sortPriority < rhs.phase.sortPriority
                    }
                    return lhs.updatedAt > rhs.updatedAt
                }
            let recentAll: [SessionItem]? = includeIdleHistory ? Self.buildSortedRecentList(from: collected) : nil

            let newlyCompleted = ViewReceiptStore.shared.consumeNewlyCompletedItems(from: attentionOnly)

            await MainActor.run {
                let itemsChanged = (self.items != attentionOnly)
                let recentChanged = (recentAll != nil && self.allRecentItems != recentAll!)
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

                // 若扫描期间有 FSEvents 新脏事件，立刻补采
                if self.queuedFullRefresh {
                    self.queuedFullRefresh = false
                    self.queuedDirtyProviders.removeAll()
                    self.refreshNow()
                } else if !self.queuedDirtyProviders.isEmpty {
                    let nextDirty = self.queuedDirtyProviders
                    self.queuedDirtyProviders.removeAll()
                    self.refreshNow(dirtyProviders: nextDirty)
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
        hoverCollapseTask?.cancel()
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

    func setHovering(_ hovering: Bool) {
        isHoveringIsland = hovering
        if hovering {
            hoverCollapseTask?.cancel()
            guard preferences.expandOnHover else { return }
            if presentationMode == .compact {
                hoverExpandTask?.cancel()
                hoverExpandTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 75_000_000)
                    guard !Task.isCancelled, let self, self.isHoveringIsland else { return }
                    self.expand()
                }
            }
        } else {
            hoverExpandTask?.cancel()
            if presentationMode == .expanded && !isPinned && !showSettings {
                hoverCollapseTask?.cancel()
                hoverCollapseTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 220_000_000)
                    guard !Task.isCancelled, let self, !self.isHoveringIsland else { return }
                    self.collapse()
                }
            }
        }
    }

    func openSession(_ item: SessionItem) {
        if activeUpdateBanner?.item.key == item.key {
            activeUpdateBanner = nil
        }
        let needsAX = (item.provider == .antigravity || item.provider == .deepseek)
        if needsAX && !SessionNavigator.shared.isAccessibilityTrusted() {
            refreshAXTrustState(forceWriteSnapshot: true)
            setAXPermissionHint(true)
            SessionNavigator.shared.openSession(item)
            // 保持面板展开（若原为紧凑播报点击则展开面板），方便用户直接看到「加入辅助功能」指引，绝不弹系统框
            expand()
            return
        }
        // 仅无原生已读回执的客户端在 .completedUnread 时写入本地已读，绝不压制原生客户端或 waitingInput
        if Self.supportsLocalAcknowledge(item) {
            ViewReceiptStore.shared.markCardClicked(for: item)
        }
        SessionNavigator.shared.openSession(item)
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

    /// A7：本地回执只对「无原生已读状态」的端生效（DeepSeek；Claude 纯 CLI 不造未读故不涉及）
    nonisolated static func supportsLocalAcknowledge(_ item: SessionItem) -> Bool {
        item.provider == .deepseek && item.phase == .completedUnread
    }

    /// 「全部标为已看」可作用的条目数；为 0 时隐藏按钮
    var locallyAcknowledgeableCount: Int {
        items.filter { Self.supportsLocalAcknowledge($0) }.count
    }

    func acknowledge(_ item: SessionItem) {
        if activeUpdateBanner?.item.key == item.key {
            activeUpdateBanner = nil
        }
        guard Self.supportsLocalAcknowledge(item) else { return }
        let ts = max(Date().timeIntervalSince1970, item.updatedAt.timeIntervalSince1970)
        ViewReceiptStore.shared.markAcknowledged(key: item.key, at: ts)
        refreshNow()
    }

    func acknowledgeAllUnread() {
        let targets = items.filter { Self.supportsLocalAcknowledge($0) }
        guard !targets.isEmpty else { return }
        ViewReceiptStore.shared.markAllAcknowledged(items: targets)
        activeUpdateBanner = nil
        refreshNow()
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
