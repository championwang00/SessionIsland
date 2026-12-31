import Foundation

/// P2-3：Provider 协议化与并发采集上下文
struct ProviderCollectContext: Sendable {
    let frontmostBundleId: String?
    let preferences: AppPreferences
    let includeIdleHistory: Bool
}

struct ProviderDiagnostics: Sendable, Codable, Equatable {
    let kind: SessionProviderKind
    let durationMs: Int
    let itemCount: Int
    let source: String
    let degradedReason: String?
}

struct ProviderResult: Sendable {
    let kind: SessionProviderKind
    let items: [SessionItem]?
    let diagnostics: ProviderDiagnostics
}

protocol SessionProvider: Sendable {
    var kind: SessionProviderKind { get }
    var watchRoots: [String] { get }
    func collectSync(context: ProviderCollectContext) -> ProviderResult
    func collect(context: ProviderCollectContext) async -> ProviderResult
    /// 当 `includeIdleHistory == false` 时，为活跃跨端子任务按 ID 补齐处于空闲态的父会话上下文节点
    func loadContextParentItems(forIds targetIds: Set<String>) -> [SessionItem]
}

extension SessionProvider {
    func collect(context: ProviderCollectContext) async -> ProviderResult {
        collectSync(context: context)
    }
    func loadContextParentItems(forIds targetIds: Set<String>) -> [SessionItem] { [] }
}

// MARK: - 五端 Provider 协议适配

extension AntigravityProvider: SessionProvider {
    var kind: SessionProviderKind { .antigravity }

    var watchRoots: [String] {
        let home = NSHomeDirectory()
        return [(home as NSString).appendingPathComponent(".gemini/antigravity")]
    }

    func collectSync(context: ProviderCollectContext) -> ProviderResult {
        let t0 = Date()
        let s = Obs.collectSignpost.beginInterval("provider", "antigravity")
        let items = collect(
            frontmostBundleId: context.frontmostBundleId,
            preferences: context.preferences,
            includeIdleHistory: context.includeIdleHistory
        )
        Obs.collectSignpost.endInterval("provider", s)
        let ms = max(0, Int(Date().timeIntervalSince(t0) * 1000))
        return ProviderResult(
            kind: .antigravity,
            items: items,
            diagnostics: ProviderDiagnostics(
                kind: .antigravity,
                durationMs: ms,
                itemCount: items?.count ?? 0,
                source: "sqlite+pbtxt+transcript+ax",
                degradedReason: items == nil ? "sqlite_busy_reuse_cache" : nil
            )
        )
    }
}

extension CodexGPTProvider: SessionProvider {
    var kind: SessionProviderKind { .gpt }

    var watchRoots: [String] {
        let home = NSHomeDirectory()
        return [(home as NSString).appendingPathComponent(".codex")]
    }

    func collectSync(context: ProviderCollectContext) -> ProviderResult {
        let t0 = Date()
        let s = Obs.collectSignpost.beginInterval("provider", "gpt")
        let items = collect(
            frontmostBundleId: context.frontmostBundleId,
            preferences: context.preferences,
            includeIdleHistory: context.includeIdleHistory
        )
        Obs.collectSignpost.endInterval("provider", s)
        let ms = max(0, Int(Date().timeIntervalSince(t0) * 1000))
        return ProviderResult(
            kind: .gpt,
            items: items,
            diagnostics: ProviderDiagnostics(
                kind: .gpt,
                durationMs: ms,
                itemCount: items?.count ?? 0,
                source: "sqlite+rollout+ax_observer",
                degradedReason: items == nil ? "sqlite_busy_reuse_cache" : nil
            )
        )
    }
}

extension GrokBotProvider: SessionProvider {
    var kind: SessionProviderKind { .grokBot }

    var watchRoots: [String] {
        let home = NSHomeDirectory()
        return [(home as NSString).appendingPathComponent("Library/Application Support/Grok Bot/sand-client-persistence")]
    }

    func collectSync(context: ProviderCollectContext) -> ProviderResult {
        let t0 = Date()
        let s = Obs.collectSignpost.beginInterval("provider", "grokBot")
        let items = collect(
            frontmostBundleId: context.frontmostBundleId,
            preferences: context.preferences,
            includeIdleHistory: context.includeIdleHistory
        )
        Obs.collectSignpost.endInterval("provider", s)
        let ms = max(0, Int(Date().timeIntervalSince(t0) * 1000))
        return ProviderResult(
            kind: .grokBot,
            items: items,
            diagnostics: ProviderDiagnostics(
                kind: .grokBot,
                durationMs: ms,
                itemCount: items?.count ?? 0,
                source: "roster+replica+ax_observer",
                degradedReason: items == nil ? "io_error_reuse_cache" : nil
            )
        )
    }
}

extension DeepSeekProvider: SessionProvider {
    var kind: SessionProviderKind { .deepseek }

    var watchRoots: [String] {
        let home = NSHomeDirectory()
        return [(home as NSString).appendingPathComponent(".dsh")]
    }

    func collectSync(context: ProviderCollectContext) -> ProviderResult {
        let t0 = Date()
        let s = Obs.collectSignpost.beginInterval("provider", "deepseek")
        let items = collect(
            frontmostBundleId: context.frontmostBundleId,
            preferences: context.preferences,
            includeIdleHistory: context.includeIdleHistory
        )
        Obs.collectSignpost.endInterval("provider", s)
        let ms = max(0, Int(Date().timeIntervalSince(t0) * 1000))
        return ProviderResult(
            kind: .deepseek,
            items: items,
            diagnostics: ProviderDiagnostics(
                kind: .deepseek,
                durationMs: ms,
                itemCount: items?.count ?? 0,
                source: "projcache+workspace+libproc",
                degradedReason: items == nil ? "io_error_reuse_cache" : nil
            )
        )
    }
}

extension ClaudeProvider: SessionProvider {
    var kind: SessionProviderKind { .claude }

    var watchRoots: [String] {
        let home = NSHomeDirectory()
        return [
            (home as NSString).appendingPathComponent(".claude/sessions"),
            (home as NSString).appendingPathComponent(".claude/projects"),
            (home as NSString).appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"),
            (home as NSString).appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions"),
            (home as NSString).appendingPathComponent("Library/Application Support/SessionIsland")
        ]
    }

    func collectSync(context: ProviderCollectContext) -> ProviderResult {
        let t0 = Date()
        let s = Obs.collectSignpost.beginInterval("provider", "claude")
        let items = collect(
            frontmostBundleId: context.frontmostBundleId,
            preferences: context.preferences,
            includeIdleHistory: context.includeIdleHistory
        )
        Obs.collectSignpost.endInterval("provider", s)
        let ms = max(0, Int(Date().timeIntervalSince(t0) * 1000))
        return ProviderResult(
            kind: .claude,
            items: items,
            diagnostics: ProviderDiagnostics(
                kind: .claude,
                durationMs: ms,
                itemCount: items?.count ?? 0,
                source: "registry+desktop+hooks+cowork+ax",
                degradedReason: items == nil ? "io_error_reuse_cache" : nil
            )
        )
    }
}
