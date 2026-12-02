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
        case .running: return Color(red: 0.22, green: 0.83, blue: 0.55)
        case .waitingInput: return Color(red: 1.0, green: 0.72, blue: 0.20)
        case .completedUnread: return Color(red: 0.35, green: 0.68, blue: 1.0)
        case .idleRead: return Color.gray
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

    var id: String { key }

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
