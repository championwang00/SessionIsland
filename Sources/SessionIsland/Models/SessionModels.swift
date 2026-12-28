import Foundation
import SwiftUI

enum SessionProviderKind: String, CaseIterable, Identifiable, Codable {
    case antigravity
    case gpt
    case grokBot
    case deepseek
    case claude

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .antigravity: return "Anti-gravity"
        case .gpt: return "GPT"
        case .grokBot: return "Grok Bot"
        case .deepseek: return "DeepSeek"
        case .claude: return "Claude"
        }
    }

    var shortName: String {
        switch self {
        case .antigravity: return "AGY"
        case .gpt: return "GPT"
        case .grokBot: return "Grok"
        case .deepseek: return "DS"
        case .claude: return "Claude"
        }
    }

    var accentColor: Color {
        switch self {
        case .antigravity: return Color(red: 0.34, green: 0.65, blue: 1.0)
        case .gpt: return Color(red: 0.16, green: 0.80, blue: 0.58)
        case .grokBot: return Color(red: 0.95, green: 0.42, blue: 0.32)
        case .deepseek: return Color(red: 0.49, green: 0.45, blue: 1.0)
        case .claude: return Color(red: 0.92, green: 0.56, blue: 0.32)
        }
    }

    var symbolName: String {
        switch self {
        case .antigravity: return "sparkles"
        case .gpt: return "bolt.horizontal.circle.fill"
        case .grokBot: return "sparkles.rectangle.stack.fill"
        case .deepseek: return "cpu.fill"
        case .claude: return "bubble.left.and.text.bubble.right.fill"
        }
    }

    var bundleIdentifier: String {
        switch self {
        case .antigravity: return "com.google.antigravity"
        case .gpt: return "com.openai.codex"
        case .grokBot: return "com.anysphere.sand"
        case .deepseek: return "com.deepseek.dsh"
        case .claude: return "com.anthropic.claudefordesktop"
        }
    }

    var appPath: String {
        switch self {
        case .antigravity: return "/Applications/Antigravity.app"
        case .gpt: return "/Applications/ChatGPT.app"
        case .grokBot: return "/Applications/Grok Bot.app"
        case .deepseek: return "/Applications/DeepSeek Harness.app"
        case .claude: return "/Applications/Claude.app"
        }
    }
}

enum SessionPhase: String, Codable, CaseIterable {
    case running
    case waitingInput
    case completedUnread
    case idleRead

    var displayName: String {
        switch self {
        case .running: return "进行中"
        case .waitingInput: return "待处理"
        case .completedUnread: return "未读"
        case .idleRead: return "已读"
        }
    }

    var badgeColor: Color {
        switch self {
        case .running: return NDColor.success
        case .waitingInput: return NDColor.accent
        case .completedUnread: return NDColor.interactive
        case .idleRead: return NDColor.textDisabled
        }
    }

    var sortPriority: Int {
        switch self {
        case .waitingInput: return 0
        case .running: return 1
        case .completedUnread: return 2
        case .idleRead: return 3
        }
    }

    var isActionable: Bool {
        self != .idleRead
    }
}

enum StatusFilter: String, CaseIterable, Identifiable {
    case allAttention
    case running
    case waitingInput
    case recent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .allAttention: return "全部提醒"
        case .running: return "进行中"
        case .waitingInput: return "待处理"
        case .recent: return "最近"
        }
    }

    func matches(_ phase: SessionPhase) -> Bool {
        switch self {
        case .allAttention: return phase.isActionable
        case .running: return phase == .running
        case .waitingInput: return phase == .waitingInput || phase == .completedUnread
        case .recent: return true
        }
    }
}

struct SessionItem: Identifiable, Equatable, Codable {
    let key: String
    let rawId: String
    let provider: SessionProviderKind
    let title: String
    let subtitle: String
    let phase: SessionPhase
    let updatedAt: Date
    let lastUsedAt: Date
    let lastUserInputAt: Date?
    let workspacePath: String?
    let projectId: String?
    let hostId: String?
    let stepCount: Int?
    let subagentCount: Int
    let isCurrentlyFocusedInClient: Bool
    let isAutomation: Bool
    let isMarkedUnread: Bool
    let deepLinkURL: String?
    let filterPageURL: String?
    let fallbackWebURL: String?
    /// 判定依据（哪个真相源、哪个字段触发了该 phase），供 `--dump-sessions --explain` / `--selftest` 使用
    var explain: String? = nil
    /// 纯 CLI 会话的宿主进程 pid（P1-4 沿 ppid 链找终端/IDE 激活）
    var hostPid: Int32? = nil
    /// 父会话的 SessionItem.key（如 Claude 派发给 Antigravity 时指向对应的 claude:local_xxx）
    var parentKey: String? = nil
    /// 同一会话的别名 ID（如 Claude 桌面会话的 cliSessionId），用于跨端派发关联匹配
    var aliasIds: [String]? = nil
    /// 可选状态文案覆盖（如「后台进行中」「可能卡住」），为空时回退到 `phase.displayName`
    var statusLabelOverride: String? = nil

    var id: String { key }

    var effectiveStatusLabel: String {
        if let override = statusLabelOverride, !override.isEmpty {
            return override
        }
        return phase.displayName
    }

    func markedLocallyRead() -> SessionItem {
        let baseExplain = (explain?.isEmpty == false) ? explain! : "completedUnread"
        return SessionItem(
            key: key,
            rawId: rawId,
            provider: provider,
            title: title,
            subtitle: subtitle,
            phase: .idleRead,
            updatedAt: updatedAt,
            lastUsedAt: lastUsedAt,
            lastUserInputAt: lastUserInputAt,
            workspacePath: workspacePath,
            projectId: projectId,
            hostId: hostId,
            stepCount: stepCount,
            subagentCount: subagentCount,
            isCurrentlyFocusedInClient: isCurrentlyFocusedInClient,
            isAutomation: isAutomation,
            isMarkedUnread: false,
            deepLinkURL: deepLinkURL,
            filterPageURL: filterPageURL,
            fallbackWebURL: fallbackWebURL,
            explain: "\(baseExplain); dismissed locally",
            hostPid: hostPid,
            parentKey: parentKey,
            aliasIds: aliasIds,
            statusLabelOverride: nil
        )
    }

    var workspaceName: String? {
        guard let path = workspacePath, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    var relativeTimeText: String {
        Self.formatRelative(since: updatedAt)
    }

    var lastUsedRelativeText: String {
        Self.formatRelative(since: lastUsedAt)
    }

    static func formatRelative(since date: Date) -> String {
        let interval = max(0, Date().timeIntervalSince(date))
        if interval < 60 {
            return "刚刚"
        } else if interval < 3600 {
            return "\(Int(interval / 60))m 前"
        } else if interval < 86400 {
            return "\(Int(interval / 3600))h 前"
        } else {
            return "\(Int(interval / 86400))d 前"
        }
    }
}

struct SessionTreeNode: Identifiable, Equatable {
    let item: SessionItem
    let depth: Int
    let isLastChild: Bool
    let childCount: Int
    let activeChildCount: Int
    let isCollapsed: Bool
    let isContextParent: Bool

    var id: String { item.key }
}

enum SessionTreeBuilder {
    /// 将展示列表按 `parentKey` 归组为扁平化的树节点序列（父节点在前、子节点紧随其后）。
    /// - `contextPool`: 包含空闲会话的完整池，用于当子任务活跃而父会话空闲时把父会话作为上下文树根带出。
    /// - `enableHierarchy`: 单平台筛选时传 `false` 自动退回平铺，避免跨平台父子断层。
    static func build(
        displayItems: [SessionItem],
        contextPool: [SessionItem],
        enableHierarchy: Bool,
        sortByLastUsed: Bool,
        expandedParentKeys: Set<String> = []
    ) -> [SessionTreeNode] {
        guard !displayItems.isEmpty else { return [] }
        if !enableHierarchy {
            return displayItems.map {
                SessionTreeNode(
                    item: $0,
                    depth: 0,
                    isLastChild: true,
                    childCount: 0,
                    activeChildCount: 0,
                    isCollapsed: false,
                    isContextParent: false
                )
            }
        }

        let displayByKey = Dictionary(uniqueKeysWithValues: displayItems.map { ($0.key, $0) })
        let contextByKey = Dictionary(uniqueKeysWithValues: contextPool.map { ($0.key, $0) })

        func lookupItem(_ key: String) -> SessionItem? {
            displayByKey[key] ?? contextByKey[key]
        }

        // 1. 递归识别有效多级父子关系（防自环与任意长度环，最多 4 层）
        var childrenByParent: [String: [SessionItem]] = [:]
        var attachedChildKeys = Set<String>()
        var contextParentItems: [String: SessionItem] = [:]
        var linkedEdges = Set<String>()

        func createsCycle(childKey: String, parentKey: String) -> Bool {
            var cur: String? = parentKey
            var steps = 0
            while let k = cur, steps < 8 {
                if k == childKey { return true }
                cur = lookupItem(k)?.parentKey
                steps += 1
            }
            return false
        }

        func attachChain(for item: SessionItem) {
            var current = item
            var hops = 0
            while hops < 4, let pKey = current.parentKey, pKey != current.key {
                guard let parent = lookupItem(pKey) else { break }
                if createsCycle(childKey: current.key, parentKey: pKey) { break }
                let edge = "\(pKey)->\(current.key)"
                if linkedEdges.insert(edge).inserted {
                    childrenByParent[pKey, default: []].append(current)
                    attachedChildKeys.insert(current.key)
                }
                if displayByKey[pKey] == nil {
                    contextParentItems[pKey] = parent
                }
                current = parent
                hops += 1
            }
        }

        for item in displayItems {
            attachChain(for: item)
        }

        // 若完全没有父子关系，保持原始顺序零改动
        guard !attachedChildKeys.isEmpty else {
            return displayItems.map {
                SessionTreeNode(
                    item: $0,
                    depth: 0,
                    isLastChild: true,
                    childCount: 0,
                    activeChildCount: 0,
                    isCollapsed: false,
                    isContextParent: false
                )
            }
        }

        // 2. 组装顶层根（原有非子节点 + 被带出且自身无父节点的上下文根节点）
        struct RootGroup {
            let root: SessionItem
            let isContextParent: Bool
            let bestPriority: Int
            let latestTime: Date
        }

        var rootItems: [(item: SessionItem, isContext: Bool)] = []
        var seenRoots = Set<String>()
        for item in displayItems where !attachedChildKeys.contains(item.key) {
            seenRoots.insert(item.key)
            rootItems.append((item, false))
        }
        for (pKey, parentItem) in contextParentItems where !attachedChildKeys.contains(pKey) && !seenRoots.contains(pKey) {
            seenRoots.insert(pKey)
            rootItems.append((parentItem, true))
        }

        func sortItems(_ list: [SessionItem]) -> [SessionItem] {
            list.sorted { lhs, rhs in
                if sortByLastUsed {
                    return lhs.lastUsedAt > rhs.lastUsedAt
                }
                if lhs.phase.sortPriority != rhs.phase.sortPriority {
                    return lhs.phase.sortPriority < rhs.phase.sortPriority
                }
                return lhs.updatedAt > rhs.updatedAt
            }
        }

        func collectSubtreeItems(from root: SessionItem, visited: inout Set<String>) -> [SessionItem] {
            guard visited.insert(root.key).inserted else { return [] }
            var acc = [root]
            for child in childrenByParent[root.key] ?? [] {
                acc.append(contentsOf: collectSubtreeItems(from: child, visited: &visited))
            }
            return acc
        }

        let groups: [RootGroup] = rootItems.map { entry in
            var visited = Set<String>()
            let members = collectSubtreeItems(from: entry.item, visited: &visited)
            let bestPriority = members.map(\.phase.sortPriority).min() ?? entry.item.phase.sortPriority
            let latestTime: Date
            if sortByLastUsed {
                latestTime = members.map(\.lastUsedAt).max() ?? entry.item.lastUsedAt
            } else {
                latestTime = members.map(\.updatedAt).max() ?? entry.item.updatedAt
            }
            return RootGroup(
                root: entry.item,
                isContextParent: entry.isContext,
                bestPriority: bestPriority,
                latestTime: latestTime
            )
        }.sorted { lhs, rhs in
            if sortByLastUsed {
                return lhs.latestTime > rhs.latestTime
            }
            if lhs.bestPriority != rhs.bestPriority {
                return lhs.bestPriority < rhs.bestPriority
            }
            return lhs.latestTime > rhs.latestTime
        }

        // 3. 递归展平为渲染节点列表（每层子任务默认收起，仅在 expandedParentKeys 中显式展开）
        var nodes: [SessionTreeNode] = []
        var emitted = Set<String>()

        func appendNode(_ item: SessionItem, depth: Int, isLastChild: Bool, isContextParent: Bool) {
            guard depth <= 4, emitted.insert(item.key).inserted else { return }
            let sortedChildren = sortItems(childrenByParent[item.key] ?? [])
            let collapsed = !sortedChildren.isEmpty && !expandedParentKeys.contains(item.key)
            var visited = Set<String>([item.key])
            let descendants = sortedChildren.flatMap { collectSubtreeItems(from: $0, visited: &visited) }
            let activeChildCount = descendants.filter { $0.phase == .running || $0.phase == .waitingInput }.count
            nodes.append(
                SessionTreeNode(
                    item: item,
                    depth: depth,
                    isLastChild: isLastChild,
                    childCount: sortedChildren.count,
                    activeChildCount: activeChildCount,
                    isCollapsed: collapsed,
                    isContextParent: isContextParent
                )
            )
            if !collapsed {
                let total = sortedChildren.count
                for (idx, child) in sortedChildren.enumerated() {
                    let childIsContext = (displayByKey[child.key] == nil)
                    appendNode(
                        child,
                        depth: depth + 1,
                        isLastChild: idx == total - 1,
                        isContextParent: childIsContext
                    )
                }
            }
        }

        for g in groups {
            appendNode(g.root, depth: 0, isLastChild: true, isContextParent: g.isContextParent)
        }
        return nodes
    }
}

struct ClientSnapshot {
    let provider: SessionProviderKind
    let items: [SessionItem]
}

struct ScanPreferencesSnapshot: Sendable {
    let lookbackSeconds: TimeInterval
    let includeFocusedRunning: Bool
}

final class AppPreferences: ObservableObject, @unchecked Sendable {
    static let shared = AppPreferences()

    private let defaults = UserDefaults.standard

    @Published var lookbackHours: Int {
        didSet { defaults.set(lookbackHours, forKey: "lookbackHours") }
    }

    @Published var expandOnHover: Bool {
        didSet { defaults.set(expandOnHover, forKey: "expandOnHover") }
    }

    @Published var showToastOnCompletion: Bool {
        didSet { defaults.set(showToastOnCompletion, forKey: "showToastOnCompletion") }
    }

    @Published var sendSystemNotification: Bool {
        didSet { defaults.set(sendSystemNotification, forKey: "sendSystemNotification") }
    }

    @Published var includeFocusedRunning: Bool {
        didSet { defaults.set(includeFocusedRunning, forKey: "includeFocusedRunning") }
    }

    @Published var hasCustomFloatingPosition: Bool {
        didSet { defaults.set(hasCustomFloatingPosition, forKey: "hasCustomFloatingPosition") }
    }

    @Published var floatingMidX: Double {
        didSet { defaults.set(floatingMidX, forKey: "floatingMidX") }
    }

    @Published var floatingTopY: Double {
        didSet { defaults.set(floatingTopY, forKey: "floatingTopY") }
    }

    @Published var isFlushWithScreenTop: Bool {
        didSet { defaults.set(isFlushWithScreenTop, forKey: "isFlushWithScreenTop") }
    }

    var lookbackSeconds: TimeInterval {
        TimeInterval(lookbackHours * 3600)
    }

    var snapshot: ScanPreferencesSnapshot {
        ScanPreferencesSnapshot(
            lookbackSeconds: lookbackSeconds,
            includeFocusedRunning: includeFocusedRunning
        )
    }

    private init() {
        let savedHours = defaults.integer(forKey: "lookbackHours")
        self.lookbackHours = savedHours > 0 ? savedHours : 24

        if defaults.object(forKey: "expandOnHover") == nil {
            self.expandOnHover = true
        } else {
            self.expandOnHover = defaults.bool(forKey: "expandOnHover")
        }

        if defaults.object(forKey: "showToastOnCompletion") == nil {
            self.showToastOnCompletion = true
        } else {
            self.showToastOnCompletion = defaults.bool(forKey: "showToastOnCompletion")
        }

        if defaults.object(forKey: "sendSystemNotification") == nil {
            self.sendSystemNotification = false
        } else {
            self.sendSystemNotification = defaults.bool(forKey: "sendSystemNotification")
        }

        self.includeFocusedRunning = defaults.bool(forKey: "includeFocusedRunning")
        self.hasCustomFloatingPosition = defaults.bool(forKey: "hasCustomFloatingPosition")
        self.floatingMidX = defaults.double(forKey: "floatingMidX")
        self.floatingTopY = defaults.double(forKey: "floatingTopY")
        if defaults.object(forKey: "isFlushWithScreenTop") == nil {
            self.isFlushWithScreenTop = true
        } else {
            self.isFlushWithScreenTop = defaults.bool(forKey: "isFlushWithScreenTop")
        }
    }

    func moveToScreenTop(_ screen: NSScreen) {
        hasCustomFloatingPosition = true
        floatingMidX = Double(screen.frame.midX)
        floatingTopY = Double(screen.frame.maxY)
        isFlushWithScreenTop = true
    }
}
