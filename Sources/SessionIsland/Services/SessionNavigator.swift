import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct AXAccessDiagnostics: Codable, Equatable, Sendable {
    let pid: Int32
    let bundlePath: String
    let axIsProcessTrusted: Bool
    let liveProbeSucceeded: Bool
    let liveProbeErrorCode: Int32
    let liveProbeTarget: String
    let antigravityLinkCount: Int
    let effectiveAXTrusted: Bool
    let checkedAt: String
}

/// 跳转命中率日志（~/Library/Application Support/SessionIsland/metrics/jumps.jsonl）
enum JumpMetricsLogger {
    struct Record: Codable {
        let ts: String
        let provider: String
        let rawId: String
        let stage: String
        let durationMs: Int
        let verified: Bool
        let success: Bool
    }

    private static let queue = DispatchQueue(label: "com.sessionisland.jumpmetrics", qos: .utility)

    static var fileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("SessionIsland/metrics", isDirectory: true)
            .appendingPathComponent("jumps.jsonl")
    }

    static func log(provider: SessionProviderKind, rawId: String, stage: String, startedAt: Date, verified: Bool, success: Bool) {
        let durationMs = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
        let rec = Record(
            ts: ISO8601DateFormatter().string(from: Date()),
            provider: provider.rawValue,
            rawId: rawId,
            stage: stage,
            durationMs: durationMs,
            verified: verified,
            success: success
        )
        Obs.jumpSignpost.emitEvent("jumpResult", "\(provider.rawValue) stage=\(stage) ms=\(durationMs) ok=\(success) verified=\(verified)")
        Obs.jumpLog.info("jump provider=\(provider.rawValue, privacy: .public) stage=\(stage, privacy: .public) ms=\(durationMs) ok=\(success) verified=\(verified)")
        queue.async {
            let url = fileURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            guard let data = try? encoder.encode(rec),
                  var line = String(data: data, encoding: .utf8) else { return }
            line.append("\n")
            guard let lineData = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: lineData)
            } else {
                try? lineData.write(to: url, options: .atomic)
            }
        }
    }
}

/// B6：完整剪贴板多类型快照（保留图片、文件 URL、RTF、HTML、纯文本等所有类型）
private struct PasteboardSnapshot {
    let items: [[(NSPasteboard.PasteboardType, Data)]]

    static func capture(from pb: NSPasteboard) -> PasteboardSnapshot {
        var captured: [[(NSPasteboard.PasteboardType, Data)]] = []
        for item in pb.pasteboardItems ?? [] {
            var pairs: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                if let data = item.data(forType: type) {
                    pairs.append((type, data))
                }
            }
            if !pairs.isEmpty {
                captured.append(pairs)
            }
        }
        return PasteboardSnapshot(items: captured)
    }

    func restore(to pb: NSPasteboard, expectedChangeCount: Int) {
        guard pb.changeCount == expectedChangeCount else { return }
        pb.clearContents()
        guard !items.isEmpty else { return }
        let restored: [NSPasteboardItem] = items.map { pairs in
            let item = NSPasteboardItem()
            for (type, data) in pairs {
                item.setData(data, forType: type)
            }
            return item
        }
        pb.writeObjects(restored)
    }
}

final class SessionNavigator {
    static let shared = SessionNavigator()

    static let axMessagingTimeout: Float = 0.35

    private let axQueue = DispatchQueue(label: "com.sessionisland.axnav", qos: .userInitiated)
    private let probeQueue = DispatchQueue(label: "com.sessionisland.axprobe", qos: .utility)

    private let stateLock = NSLock()
    private var jumpGeneration: UInt64 = 0
    private var cachedProbeDiag: AXAccessDiagnostics?
    private var cachedProbeAt: TimeInterval = 0
    private let probeCacheTTL: TimeInterval = 30.0

    private var permissionPollTimer: Timer?
    private var hasPromptedAccessibilityOnce = false
    private var lastPendingItem: SessionItem?

    private init() {}

    // MARK: - B1：非阻塞权限判定与 30s 缓存后台探测

    /// 主线程安全：只调用本地 AXIsProcessTrusted()，若未受信任则读取 30s 缓存的后台探测结果，绝不做跨进程 IPC
    func isAccessibilityTrusted() -> Bool {
        if AXIsProcessTrusted() {
            return true
        }
        stateLock.lock()
        let cached = cachedProbeDiag?.effectiveAXTrusted ?? false
        stateLock.unlock()
        return cached
    }

    /// 异步执行跨进程 AX 探测（带 30s 缓存），完成后回调
    func checkEffectiveAccessibilityAccessAsync(
        includeLinkCount: Bool = false,
        force: Bool = false,
        completion: @escaping @Sendable (AXAccessDiagnostics) -> Void
    ) {
        probeQueue.async { [weak self] in
            guard let self else { return }
            let diag = self.checkEffectiveAccessibilityAccess(includeLinkCount: includeLinkCount, force: force)
            completion(diag)
        }
    }

    /// 后台队列调用：执行带 0.35s 超时保护的 AX 探测，非强制模式下缓存 30s
    func checkEffectiveAccessibilityAccess(includeLinkCount: Bool = false, force: Bool = false) -> AXAccessDiagnostics {
        let now = Date().timeIntervalSince1970
        if !force && !includeLinkCount {
            stateLock.lock()
            if let cached = cachedProbeDiag, now - cachedProbeAt < probeCacheTTL {
                stateLock.unlock()
                return cached
            }
            stateLock.unlock()
        }

        let currentPid = ProcessInfo.processInfo.processIdentifier
        let bundlePath = Bundle.main.bundlePath
        let trustedAPI = AXIsProcessTrusted()

        let candidateBundleIds = [
            "com.google.antigravity",
            "com.deepseek.dsh",
            "com.apple.finder",
            "com.apple.dock"
        ]

        var liveProbeTarget = "none"
        var liveProbeErrorCode: Int32 = -1
        var liveProbeSucceeded = false

        for bid in candidateBundleIds {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .first(where: { $0.processIdentifier != currentPid && !$0.isTerminated }) {
                liveProbeTarget = bid
                let appElem = makeAppElement(app.processIdentifier, enableElectron: false)
                var namesRef: CFArray?
                let err = AXUIElementCopyAttributeNames(appElem, &namesRef)
                liveProbeErrorCode = err.rawValue
                if err == .success, let names = namesRef as? [String], !names.isEmpty {
                    liveProbeSucceeded = true
                }
                break
            }
        }

        let effectiveAXTrusted = trustedAPI || liveProbeSucceeded
        var antigravityLinkCount = 0
        if includeLinkCount, effectiveAXTrusted,
           let agyApp = NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.antigravity.bundleIdentifier)
            .first(where: { $0.processIdentifier != currentPid && !$0.isTerminated }) {
            antigravityLinkCount = countAntigravitySessionLinks(app: agyApp)
        }

        let checkedAt = ISO8601DateFormatter().string(from: Date())
        let diag = AXAccessDiagnostics(
            pid: currentPid,
            bundlePath: bundlePath,
            axIsProcessTrusted: trustedAPI,
            liveProbeSucceeded: liveProbeSucceeded,
            liveProbeErrorCode: liveProbeErrorCode,
            liveProbeTarget: liveProbeTarget,
            antigravityLinkCount: antigravityLinkCount,
            effectiveAXTrusted: effectiveAXTrusted,
            checkedAt: checkedAt
        )

        stateLock.lock()
        cachedProbeDiag = diag
        cachedProbeAt = Date().timeIntervalSince1970
        stateLock.unlock()
        return diag
    }

    private func makeAppElement(_ pid: pid_t, enableElectron: Bool = true) -> AXUIElement {
        let elem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(elem, Self.axMessagingTimeout)
        if enableElectron {
            AXUIElementSetAttributeValue(elem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(elem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        return elem
    }

    private func countAntigravitySessionLinks(app: NSRunningApplication) -> Int {
        let appElement = makeAppElement(app.processIdentifier, enableElectron: true)
        let roots = collectWindowRoots(for: appElement)
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXURLAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]

        var count = 0
        var remainingBudget = 1500
        for root in roots {
            if remainingBudget <= 0 { break }
            let searchRoots = findSidebarContainers(in: root, maxNodes: 350, skipExternalWebAreas: true)
            let targets = searchRoots.isEmpty ? [root] : searchRoots
            for start in targets {
                var queue: [AXUIElement] = [start]
                var head = 0
                while head < queue.count && remainingBudget > 0 {
                    let node = queue[head]
                    head += 1
                    remainingBudget -= 1
                    let vals = copyMultipleAttributes(node, attrs)
                    let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
                    if isExternalEmbeddedWebArea(role: role, urlObj: vals[kAXURLAttribute as CFString]) { continue }
                    let subrole = vals[kAXSubroleAttribute as CFString] as? String ?? ""
                    if subrole == "AXLandmarkMain" { continue }
                    if let urlStr = extractURLString(vals[kAXURLAttribute as CFString])?.lowercased(),
                       urlStr.contains("/c/") {
                        count += 1
                    }
                    if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                        queue.append(contentsOf: children.prefix(250))
                    }
                }
            }
        }
        return count
    }

    func requestAccessibilityPrompt(force: Bool = false) {
        if !force && hasPromptedAccessibilityOnce {
            return
        }
        hasPromptedAccessibilityOnce = true
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func openAccessibilitySettings() {
        triggerSystemAccessibilityPrompt()
    }

    func triggerSystemAccessibilityPrompt() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.requestAccessibilityPrompt(force: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if let promptApp = NSRunningApplication.runningApplications(
                    withBundleIdentifier: "com.apple.accessibility.universalAccessAuthWarn"
                ).first {
                    promptApp.activate(options: [.activateAllWindows])
                }
            }
            self.startPermissionRebindPolling()
        }
    }

    func revealAppForDragIntoAccessibility() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let appURL = URL(fileURLWithPath: "/Applications/SessionIsland.app")
                NSWorkspace.shared.activateFileViewerSelecting([appURL])
            }
            self.startPermissionRebindPolling()
        }
    }

    private func startPermissionRebindPolling() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.permissionPollTimer?.invalidate()
            var attempts = 0
            let timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] t in
                attempts += 1
                guard let self else {
                    t.invalidate()
                    return
                }
                if AXIsProcessTrusted() {
                    t.invalidate()
                    Task { @MainActor in
                        SessionMonitor.shared.refreshAXTrustState(forceWriteSnapshot: true)
                        SessionMonitor.shared.setAXPermissionHint(false)
                    }
                    if let pending = self.lastPendingItem {
                        self.lastPendingItem = nil
                        self.openSession(pending)
                    }
                } else if attempts >= 60 {
                    t.invalidate()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.permissionPollTimer = timer
        }
    }

    func prewarmElectronAccessibility() {
        guard AXIsProcessTrusted() else { return }
        let currentPid = ProcessInfo.processInfo.processIdentifier
        let targets = [
            SessionProviderKind.antigravity.bundleIdentifier,
            SessionProviderKind.gpt.bundleIdentifier,
            SessionProviderKind.grokBot.bundleIdentifier,
            SessionProviderKind.deepseek.bundleIdentifier
        ]
        for bid in targets {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .first(where: { $0.processIdentifier != currentPid && !$0.isTerminated }) {
                _ = makeAppElement(app.processIdentifier, enableElectron: true)
            }
        }
    }

    // MARK: - B5：跳转 Generation 取消控制

    private func nextGeneration() -> UInt64 {
        stateLock.lock()
        jumpGeneration &+= 1
        let g = jumpGeneration
        stateLock.unlock()
        return g
    }

    private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        stateLock.lock()
        let cur = jumpGeneration
        stateLock.unlock()
        return cur == gen
    }

    // MARK: - B2：可靠激活与 URL 打开

    private func openURLReliable(_ url: URL, targetBundleId: String? = nil, completion: ((Bool) -> Void)? = nil) {
        let runOnMain = {
            if let bid = targetBundleId, !bid.isEmpty {
                NSApp.yieldActivation(toApplicationWithBundleIdentifier: bid)
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open(url, configuration: config) { runningApp, error in
                completion?(error == nil && runningApp != nil)
            }
        }
        if Thread.isMainThread {
            runOnMain()
        } else {
            DispatchQueue.main.async(execute: runOnMain)
        }
    }

    private func activateApp(bundleId: String, appPath: String) {
        let runOnMain = {
            if !bundleId.isEmpty {
                NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleId)
            }
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) {
                running.unhide()
            }

            let resolvedURL: URL? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)
                ?? (!appPath.isEmpty && FileManager.default.fileExists(atPath: appPath) ? URL(fileURLWithPath: appPath) : nil)

            if let appURL = resolvedURL {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, err in
                    if err != nil || app == nil {
                        DispatchQueue.main.async {
                            NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                                .first(where: { !$0.isTerminated })?
                                .activate(options: [.activateAllWindows])
                        }
                    }
                }
            } else if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) {
                running.activate(options: [.activateAllWindows])
            }
        }
        if Thread.isMainThread {
            runOnMain()
        } else {
            DispatchQueue.main.async(execute: runOnMain)
        }
    }

    // MARK: - 点击具体 Session 跳转入口

    enum ExecJumpTarget: Equatable {
        case parentSession(SessionItem)
        case parentDeepLink(URL, bundleId: String)
        case hostTerminal(pid: Int32)
        case workspaceDirectory(URL)
        case none
    }

    static func fallbackParentDeepLink(for parentKey: String?) -> (url: URL, bundleId: String)? {
        guard let parentKey else { return nil }
        if parentKey.hasPrefix("claude:") {
            let localId = String(parentKey.dropFirst("claude:".count))
            guard localId.hasPrefix("local_"),
                  !localId.contains(" "),
                  let encoded = localId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "claude://code/continue?session=\(encoded)&source=spotlight") else {
                return nil
            }
            return (url, SessionProviderKind.claude.bundleIdentifier)
        }
        if parentKey.hasPrefix("gpt:") {
            var threadId = String(parentKey.dropFirst("gpt:".count))
            if threadId.hasPrefix("exec:") {
                threadId = String(threadId.dropFirst("exec:".count))
            }
            guard threadId.range(
                of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#,
                options: .regularExpression
            ) != nil,
                  let url = URL(string: "codex://threads/\(threadId)") else {
                return nil
            }
            return (url, SessionProviderKind.gpt.bundleIdentifier)
        }
        return nil
    }

    static func resolveExecJumpTarget(
        item: SessionItem,
        parentItem: SessionItem?,
        hostAppAvailable: Bool,
        directoryExists: (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    ) -> ExecJumpTarget {
        if let parentItem, parentItem.key != item.key, parentItem.hostId != "exec" {
            return .parentSession(parentItem)
        }
        if let (url, bid) = fallbackParentDeepLink(for: item.parentKey) {
            return .parentDeepLink(url, bundleId: bid)
        }
        if hostAppAvailable, let hostPid = item.hostPid, hostPid > 0 {
            return .hostTerminal(pid: hostPid)
        }
        if let ws = item.workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !ws.isEmpty,
           directoryExists(ws) {
            return .workspaceDirectory(URL(fileURLWithPath: ws, isDirectory: true))
        }
        return .none
    }

    private func openExecSession(
        _ item: SessionItem,
        parentItem: SessionItem?,
        generation: UInt64,
        startedAt: Date
    ) {
        let resolvedParent: SessionItem?
        if let parentItem {
            resolvedParent = parentItem
        } else if Thread.isMainThread {
            // 若直接父节点本身也是嵌套 codex exec，沿 parentKey 向上追溯至非 exec 宿主父会话（如 Claude 主会话）
            resolvedParent = MainActor.assumeIsolated {
                var curKey = item.parentKey
                var visited = Set<String>([item.key])
                for _ in 0..<4 {
                    guard let k = curKey, !visited.contains(k) else { break }
                    visited.insert(k)
                    guard let candidate = SessionMonitor.shared.sessionItem(forKey: k) else { break }
                    if candidate.hostId != "exec" {
                        return candidate
                    }
                    curKey = candidate.parentKey
                }
                return nil
            }
        } else {
            resolvedParent = nil
        }

        if let p = resolvedParent, p.key != item.key, p.hostId != "exec" {
            JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: "exec_parent_redirect", startedAt: startedAt, verified: true, success: true)
            openSession(p)
            return
        }
        if let (url, bid) = Self.fallbackParentDeepLink(for: item.parentKey) {
            openURLReliable(url, targetBundleId: bid) { [weak self] ok in
                guard let self, self.isCurrentGeneration(generation) else { return }
                JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: "exec_parent_deeplink", startedAt: startedAt, verified: ok, success: ok)
                if ok { self.confirmJumpSucceeded(for: item) }
            }
            return
        }
        if let hostPid = item.hostPid, hostPid > 0, activateHostApp(forChildPid: hostPid) {
            JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: "exec_host_ppid", startedAt: startedAt, verified: true, success: true)
            confirmJumpSucceeded(for: item)
            return
        }
        if let ws = item.workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: ws, isDirectory: &isDir), isDir.boolValue {
                let wsURL = URL(fileURLWithPath: ws, isDirectory: true)
                openURLReliable(wsURL) { [weak self] ok in
                    guard let self, self.isCurrentGeneration(generation) else { return }
                    JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: "exec_workspace_dir", startedAt: startedAt, verified: ok, success: ok)
                    if ok { self.confirmJumpSucceeded(for: item) }
                }
                return
            }
        }
        JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: "exec_no_target", startedAt: startedAt, verified: false, success: false)
    }

    func openSession(_ item: SessionItem, parentItem: SessionItem? = nil) {
        let gen = nextGeneration()
        let startedAt = Date()

        switch item.provider {
        case .gpt:
            if item.hostId == "exec" {
                openExecSession(item, parentItem: parentItem, generation: gen, startedAt: startedAt)
                return
            }
            if let urlStr = item.deepLinkURL, let url = URL(string: urlStr) {
                let targetBid = (url.scheme == "codex") ? item.provider.bundleIdentifier : nil
                openURLReliable(url, targetBundleId: targetBid) { [weak self] ok in
                    guard let self, self.isCurrentGeneration(gen) else { return }
                    if url.scheme == "codex" {
                        self.activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                    }
                    JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: "deeplink", startedAt: startedAt, verified: ok, success: ok)
                    if ok { self.confirmJumpSucceeded(for: item) }
                }
            } else {
                let isChatGPTRunning = NSRunningApplication.runningApplications(withBundleIdentifier: item.provider.bundleIdentifier)
                    .contains { !$0.isTerminated }
                if isChatGPTRunning && isAccessibilityTrusted() {
                    activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                    runChatGPTCloudAXSelect(
                        bundleId: item.provider.bundleIdentifier,
                        item: item,
                        generation: gen,
                        startedAt: startedAt
                    )
                } else {
                    openChatGPTCloudFallbackOrActivate(item: item, generation: gen, startedAt: startedAt, missStage: "activate_only")
                }
            }

        case .grokBot:
            if let urlStr = item.deepLinkURL, let url = URL(string: urlStr) {
                openURLReliable(url, targetBundleId: item.provider.bundleIdentifier) { [weak self] ok in
                    guard let self, self.isCurrentGeneration(gen) else { return }
                    self.activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                    if ok {
                        JumpMetricsLogger.log(provider: .grokBot, rawId: item.rawId, stage: "deeplink", startedAt: startedAt, verified: true, success: true)
                        self.confirmJumpSucceeded(for: item)
                    } else if self.isAccessibilityTrusted() {
                        self.scheduleSidebarAXSelect(
                            bundleId: item.provider.bundleIdentifier,
                            appPath: item.provider.appPath,
                            item: item,
                            generation: gen,
                            startedAt: startedAt
                        )
                    } else {
                        JumpMetricsLogger.log(provider: .grokBot, rawId: item.rawId, stage: "deeplink_failed", startedAt: startedAt, verified: false, success: false)
                    }
                }
            } else {
                activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                if isAccessibilityTrusted() {
                    scheduleSidebarAXSelect(
                        bundleId: item.provider.bundleIdentifier,
                        appPath: item.provider.appPath,
                        item: item,
                        generation: gen,
                        startedAt: startedAt
                    )
                }
            }

        case .antigravity:
            if isAccessibilityTrusted() {
                activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
            } else {
                lastPendingItem = item
            }
            scheduleSidebarAXSelect(
                bundleId: item.provider.bundleIdentifier,
                appPath: item.provider.appPath,
                item: item,
                generation: gen,
                startedAt: startedAt
            )

        case .deepseek:
            if isAccessibilityTrusted() {
                if let url = URL(string: "dsh://open") {
                    openURLReliable(url, targetBundleId: item.provider.bundleIdentifier)
                }
                activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
            } else {
                lastPendingItem = item
            }
            scheduleSidebarAXSelect(
                bundleId: item.provider.bundleIdentifier,
                appPath: item.provider.appPath,
                item: item,
                generation: gen,
                startedAt: startedAt
            )

        case .claude:
            if let urlStr = item.deepLinkURL, let url = URL(string: urlStr) {
                openURLReliable(url, targetBundleId: item.provider.bundleIdentifier) { [weak self] ok in
                    guard let self, self.isCurrentGeneration(gen) else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        guard self.isCurrentGeneration(gen) else { return }
                        let frontBid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                        let activated = (frontBid == item.provider.bundleIdentifier)
                        if !activated {
                            self.activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                        }
                        JumpMetricsLogger.log(
                            provider: .claude,
                            rawId: item.rawId,
                            stage: ok ? (activated ? "deeplink" : "deeplink_fallback_activate") : "deeplink_failed",
                            startedAt: startedAt,
                            verified: ok && activated,
                            success: ok || activated
                        )
                        if ok || activated {
                            self.confirmJumpSucceeded(for: item)
                        }
                    }
                }
            } else if item.hostId != "cowork", let hostPid = item.hostPid, hostPid > 0, activateHostApp(forChildPid: hostPid) {
                JumpMetricsLogger.log(provider: .claude, rawId: item.rawId, stage: "cli_host_ppid", startedAt: startedAt, verified: true, success: true)
                confirmJumpSucceeded(for: item)
            } else {
                activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                if isAccessibilityTrusted() {
                    scheduleSidebarAXSelect(
                        bundleId: item.provider.bundleIdentifier,
                        appPath: item.provider.appPath,
                        item: item,
                        generation: gen,
                        startedAt: startedAt
                    )
                }
            }
        }
    }

    /// P1-4：沿 pbi_ppid 链找到纯 CLI 会话的宿主终端/IDE NSRunningApplication 并激活
    @discardableResult
    func activateHostApp(forChildPid pid: Int32) -> Bool {
        var cur: pid_t = pid
        var visited = Set<pid_t>()
        for _ in 0..<16 {
            guard cur > 1, !visited.contains(cur) else { break }
            visited.insert(cur)
            if let running = NSRunningApplication(processIdentifier: cur),
               running.activationPolicy == .regular,
               let bid = running.bundleIdentifier, !bid.isEmpty {
                activateApp(bundleId: bid, appPath: running.bundleURL?.path ?? "")
                return true
            }
            guard let info = ProcessFDScanner.bsdInfo(pid: cur), info.ppid > 1, info.ppid != cur else {
                break
            }
            cur = info.ppid
        }
        return false
    }

    func openFilterPage(for provider: SessionProviderKind, sampleItem: SessionItem? = nil) {
        switch provider {
        case .gpt:
            if let url = URL(string: "codex://launch") {
                openURLReliable(url, targetBundleId: provider.bundleIdentifier)
            }
            activateApp(bundleId: provider.bundleIdentifier, appPath: provider.appPath)

        case .grokBot:
            if let url = URL(string: "grokbot://app/v1/sidebar?tab=overview") {
                openURLReliable(url, targetBundleId: provider.bundleIdentifier)
            }
            activateApp(bundleId: provider.bundleIdentifier, appPath: provider.appPath)

        case .antigravity:
            if let proj = sampleItem?.projectId, !proj.isEmpty,
               let encoded = proj.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               let url = URL(string: "antigravity://open?project=\(encoded)") {
                openURLReliable(url, targetBundleId: provider.bundleIdentifier)
            } else if let url = URL(string: "antigravity://open") {
                openURLReliable(url, targetBundleId: provider.bundleIdentifier)
            }
            activateApp(bundleId: provider.bundleIdentifier, appPath: provider.appPath)

        case .deepseek:
            if let url = URL(string: "dsh://open") {
                openURLReliable(url, targetBundleId: provider.bundleIdentifier)
            }
            activateApp(bundleId: provider.bundleIdentifier, appPath: provider.appPath)

        case .claude:
            if let url = URL(string: "claude://code/main-window?source=desktop_action") {
                openURLReliable(url, targetBundleId: provider.bundleIdentifier)
            }
            activateApp(bundleId: provider.bundleIdentifier, appPath: provider.appPath)
        }
    }

    func openFallbackWeb(_ item: SessionItem) {
        guard let web = item.fallbackWebURL, let url = URL(string: web) else { return }
        openURLReliable(url) { [weak self] ok in
            if ok { self?.confirmJumpSucceeded(for: item) }
        }
    }

    private func confirmJumpSucceeded(for item: SessionItem) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            ViewReceiptStore.shared.markCardClicked(for: item)
            Task { @MainActor in
                SessionMonitor.shared.refreshNow()
            }
        }
    }

    // MARK: - ChatGPT 云端对话桌面端内精确跳转

    private func openChatGPTCloudFallbackOrActivate(
        item: SessionItem,
        generation: UInt64,
        startedAt: Date,
        missStage: String
    ) {
        if let webStr = item.fallbackWebURL, let webURL = URL(string: webStr) {
            openURLReliable(webURL) { [weak self] ok in
                guard let self, self.isCurrentGeneration(generation) else { return }
                JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: "chatgpt_fallback_web", startedAt: startedAt, verified: ok, success: ok)
                if ok { self.confirmJumpSucceeded(for: item) }
            }
        } else {
            activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
            let ok = (missStage == "activate_only")
            JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: missStage, startedAt: startedAt, verified: ok, success: ok)
        }
    }

    private func runChatGPTCloudAXSelect(
        bundleId: String,
        item: SessionItem,
        generation: UInt64,
        startedAt: Date
    ) {
        let normalizedTitle = normalizeForMatch(item.title)
        guard !normalizedTitle.isEmpty else {
            openChatGPTCloudFallbackOrActivate(item: item, generation: generation, startedAt: startedAt, missStage: "chatgpt_sidebar_miss")
            return
        }

        axQueue.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }

            // Stage 0：目标对话已是当前激活窗口
            if self.verifyAndRaiseChatGPTActiveWindow(bundleId: bundleId, normalizedTitle: normalizedTitle) {
                JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: "chatgpt_already_active", startedAt: startedAt, verified: true, success: true)
                self.confirmJumpSucceeded(for: item)
                return
            }

            // Stage 1：侧栏精确 AXButton 全等匹配
            if self.performChatGPTSidebarExactClick(bundleId: bundleId, normalizedTitle: normalizedTitle) {
                JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: "chatgpt_sidebar_pass1", startedAt: startedAt, verified: true, success: true)
                self.confirmJumpSucceeded(for: item)
                return
            }

            // Stage 2：仅当侧边栏不可见时尝试展开侧边栏并重试；绝不盲点「首页 / Home」以免把用户切到新会话页面
            self.axQueue.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self, self.isCurrentGeneration(generation) else { return }
                if !self.hasVisibleChatGPTSidebar(bundleId: bundleId) {
                    _ = self.performButtonClick(bundleId: bundleId, exactCandidates: ["显示侧边栏", "Show sidebar"])
                    if self.performChatGPTSidebarExactClick(bundleId: bundleId, normalizedTitle: normalizedTitle) {
                        JumpMetricsLogger.log(provider: .gpt, rawId: item.rawId, stage: "chatgpt_sidebar_pass2", startedAt: startedAt, verified: true, success: true)
                        self.confirmJumpSucceeded(for: item)
                        return
                    }
                }
                // 临时 live: 合成条目在侧边栏中已消失（如 ChatGPT 自动重命名），顺手清理避免残留幽灵条目
                if item.rawId.hasPrefix("live:") {
                    CodexGPTProvider.markSessionViewed(title: item.title, rawId: item.rawId)
                    Task { @MainActor in
                        SessionMonitor.shared.refreshNow(dirtyProviders: [.gpt])
                    }
                }
                // Stage 3：最终兜底网页链接或仅激活客户端
                self.openChatGPTCloudFallbackOrActivate(item: item, generation: generation, startedAt: startedAt, missStage: "chatgpt_sidebar_miss")
            }
        }
    }

    private func hasVisibleChatGPTSidebar(bundleId: String) -> Bool {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) else {
            return false
        }
        let appElement = makeAppElement(app.processIdentifier, enableElectron: true)
        let roots = collectWindowRoots(for: appElement)
        for root in roots {
            if !findSidebarContainers(in: root, maxNodes: 350).isEmpty {
                return true
            }
        }
        return false
    }

    private func verifyAndRaiseChatGPTActiveWindow(bundleId: String, normalizedTitle: String) -> Bool {
        guard !normalizedTitle.isEmpty,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) else {
            return false
        }
        let appElement = makeAppElement(app.processIdentifier, enableElectron: true)
        let roots = collectWindowRoots(for: appElement)
        for root in roots {
            if let winTitle = axStringAttribute(root, kAXTitleAttribute as CFString),
               normalizeForMatch(winTitle) == normalizedTitle {
                AXUIElementPerformAction(root, kAXRaiseAction as CFString)
                return true
            }
        }
        return false
    }

    private func performChatGPTSidebarExactClick(bundleId: String, normalizedTitle: String) -> Bool {
        guard !normalizedTitle.isEmpty,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) else {
            return false
        }
        let appElement = makeAppElement(app.processIdentifier, enableElectron: true)
        let roots = collectWindowRoots(for: appElement)
        let buttonRole = kAXButtonRole as String
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXSizeAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]

        struct ButtonMatch {
            let root: AXUIElement
            let node: AXUIElement
            let isVisibleHeight: Bool
        }
        var candidates: [ButtonMatch] = []

        for root in roots {
            let sidebars = findSidebarContainers(in: root, maxNodes: 350)
            let targets = sidebars.isEmpty ? [root] : sidebars
            for start in targets {
                var queue: [AXUIElement] = [start]
                var head = 0
                var visited = 0
                while head < queue.count && visited < 2500 {
                    let node = queue[head]
                    head += 1
                    visited += 1

                    let vals = copyMultipleAttributes(node, attrs)
                    let subrole = vals[kAXSubroleAttribute as CFString] as? String ?? ""
                    if subrole == "AXLandmarkMain" {
                        continue
                    }

                    let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
                    if role == buttonRole {
                        let title = normalizeForMatch(vals[kAXTitleAttribute as CFString] as? String ?? "")
                        let desc = normalizeForMatch(vals[kAXDescriptionAttribute as CFString] as? String ?? "")
                        if title == normalizedTitle || desc == normalizedTitle {
                            var height: CGFloat = 0
                            if let sizeVal = vals[kAXSizeAttribute as CFString],
                               CFGetTypeID(sizeVal) == AXValueGetTypeID() {
                                var sz = CGSize.zero
                                if AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) {
                                    height = sz.height
                                }
                            }
                            let match = ButtonMatch(root: root, node: node, isVisibleHeight: height > 0)
                            if match.isVisibleHeight {
                                AXUIElementPerformAction(root, kAXRaiseAction as CFString)
                                _ = AXUIElementPerformAction(node, "AXScrollToVisible" as CFString)
                                if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success || triggerPress(on: node) {
                                    return true
                                }
                            }
                            candidates.append(match)
                        }
                        continue
                    }

                    if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                        queue.append(contentsOf: children.prefix(400))
                    }
                }
            }
        }

        for cand in candidates.sorted(by: { $0.isVisibleHeight && !$1.isVisibleHeight }) {
            AXUIElementPerformAction(cand.root, kAXRaiseAction as CFString)
            _ = AXUIElementPerformAction(cand.node, "AXScrollToVisible" as CFString)
            if AXUIElementPerformAction(cand.node, kAXPressAction as CFString) == .success || triggerPress(on: cand.node) {
                return true
            }
        }
        return false
    }

    // MARK: - AX 侧栏定位调度（全部受 generation 保护）

    private func scheduleSidebarAXSelect(
        bundleId: String,
        appPath: String,
        item: SessionItem,
        generation: UInt64,
        startedAt: Date
    ) {
        permissionPollTimer?.invalidate()

        if !isAccessibilityTrusted() {
            lastPendingItem = item
            Task { @MainActor in
                SessionMonitor.shared.refreshAXTrustState(forceWriteSnapshot: true)
                SessionMonitor.shared.setAXPermissionHint(true)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var attempts = 0
                let timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] t in
                    attempts += 1
                    guard let self else {
                        t.invalidate()
                        return
                    }
                    if !self.isCurrentGeneration(generation) {
                        t.invalidate()
                        return
                    }
                    if AXIsProcessTrusted() {
                        t.invalidate()
                        self.lastPendingItem = nil
                        Task { @MainActor in
                            SessionMonitor.shared.refreshAXTrustState(forceWriteSnapshot: true)
                            SessionMonitor.shared.setAXPermissionHint(false)
                        }
                        if bundleId == SessionProviderKind.deepseek.bundleIdentifier,
                           let url = URL(string: "dsh://open") {
                            self.openURLReliable(url, targetBundleId: bundleId)
                        }
                        self.activateApp(bundleId: bundleId, appPath: appPath)
                        self.runMultiStageAXSelect(bundleId: bundleId, item: item, generation: generation, startedAt: startedAt)
                    } else if attempts >= 45 {
                        t.invalidate()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                self.permissionPollTimer = timer
            }
            return
        }

        lastPendingItem = nil
        Task { @MainActor in
            SessionMonitor.shared.setAXPermissionHint(false)
        }
        runMultiStageAXSelect(bundleId: bundleId, item: item, generation: generation, startedAt: startedAt)
    }

    private func runMultiStageAXSelect(bundleId: String, item: SessionItem, generation: UInt64, startedAt: Date) {
        if bundleId == SessionProviderKind.antigravity.bundleIdentifier {
            runAntigravityPrecisionSelect(bundleId: bundleId, item: item, generation: generation, startedAt: startedAt)
            return
        }

        let targetId = item.rawId
        let normalizedTitle = normalizeForMatch(item.title)
        let workspaceName = item.workspaceName
        let exactSidebarOnly = (bundleId == SessionProviderKind.deepseek.bundleIdentifier)

        axQueue.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }

            // Pass 1：侧栏精确匹配（DeepSeek 严格全等 + role 过滤，绝不模糊匹配正文）
            if self.performSidebarExactClick(
                bundleId: bundleId,
                targetId: targetId,
                normalizedTitle: normalizedTitle,
                exactSidebarOnly: exactSidebarOnly
            ) {
                JumpMetricsLogger.log(provider: item.provider, rawId: item.rawId, stage: "sidebar_pass1", startedAt: startedAt, verified: true, success: true)
                self.confirmJumpSucceeded(for: item)
                return
            }

            // Pass 2：等待 Electron 构建无障碍树后重试
            self.axQueue.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self, self.isCurrentGeneration(generation) else { return }
                if self.performSidebarExactClick(
                    bundleId: bundleId,
                    targetId: targetId,
                    normalizedTitle: normalizedTitle,
                    exactSidebarOnly: exactSidebarOnly
                ) {
                    JumpMetricsLogger.log(provider: item.provider, rawId: item.rawId, stage: "sidebar_pass2", startedAt: startedAt, verified: true, success: true)
                    self.confirmJumpSucceeded(for: item)
                    return
                }

                // 若会话折叠在工作区下，先精确点击展开工作区行，再找会话
                if let ws = workspaceName, !ws.isEmpty,
                   self.performSidebarExactClick(
                       bundleId: bundleId,
                       targetId: "",
                       normalizedTitle: self.normalizeForMatch(ws),
                       exactSidebarOnly: exactSidebarOnly
                   ) {
                    self.axQueue.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                        guard let self, self.isCurrentGeneration(generation) else { return }
                        let hit = self.performSidebarExactClick(
                            bundleId: bundleId,
                            targetId: targetId,
                            normalizedTitle: normalizedTitle,
                            exactSidebarOnly: exactSidebarOnly
                        )
                        JumpMetricsLogger.log(provider: item.provider, rawId: item.rawId, stage: hit ? "sidebar_expand_ws" : "sidebar_miss", startedAt: startedAt, verified: hit, success: hit)
                        if hit { self.confirmJumpSucceeded(for: item) }
                    }
                } else {
                    JumpMetricsLogger.log(provider: item.provider, rawId: item.rawId, stage: "sidebar_miss", startedAt: startedAt, verified: false, success: false)
                }
            }
        }
    }

    // MARK: - B3 / B4 / B5 / B6：Antigravity 无弹窗多级精准跳转

    private func runAntigravityPrecisionSelect(bundleId: String, item: SessionItem, generation: UInt64, startedAt: Date) {
        let targetId = item.rawId

        axQueue.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }

            // 阶段 0：已经在目标会话？直接 raise 窗口并记命中
            if self.verifyAntigravityActiveURL(bundleId: bundleId, targetId: targetId, raiseIfMatched: true) {
                JumpMetricsLogger.log(provider: .antigravity, rawId: targetId, stage: "already_active", startedAt: startedAt, verified: true, success: true)
                self.confirmJumpSucceeded(for: item)
                return
            }

            // 阶段 1：侧栏精确 AXLink (/c/<targetId>) 直点（不弹搜索框）
            if self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: targetId) {
                self.finishAntigravityAndVerify(bundleId: bundleId, item: item, stage: "exact_link_pass1", generation: generation, startedAt: startedAt)
                return
            }

            // 阶段 1b：若属于某 projectId，先用官方深链切到该项目使侧栏聚焦该项目短列表
            if let proj = item.projectId, !proj.isEmpty,
               let encoded = proj.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               let projURL = URL(string: "antigravity://open?project=\(encoded)") {
                self.openURLReliable(projURL, targetBundleId: bundleId)
                self.axQueue.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                    guard let self, self.isCurrentGeneration(generation) else { return }
                    if self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: targetId) {
                        self.finishAntigravityAndVerify(bundleId: bundleId, item: item, stage: "project_deeplink_link", generation: generation, startedAt: startedAt)
                        return
                    }
                    self.continueAntigravitySilentExpandAndScroll(bundleId: bundleId, item: item, generation: generation, startedAt: startedAt)
                }
                return
            }

            // 阶段 2：等待树刷新后继续静默展开 + 虚拟列表滚动
            self.axQueue.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                guard let self, self.isCurrentGeneration(generation) else { return }
                if self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: targetId) {
                    self.finishAntigravityAndVerify(bundleId: bundleId, item: item, stage: "exact_link_pass2", generation: generation, startedAt: startedAt)
                    return
                }
                self.continueAntigravitySilentExpandAndScroll(bundleId: bundleId, item: item, generation: generation, startedAt: startedAt)
            }
        }
    }

    private func continueAntigravitySilentExpandAndScroll(bundleId: String, item: SessionItem, generation: UInt64, startedAt: Date) {
        let targetId = item.rawId
        let expanded = tryExpandAntigravitySidebarSilently(bundleId: bundleId, item: item)
        let afterExpandDelay: TimeInterval = expanded ? 0.14 : 0.0

        axQueue.asyncAfter(deadline: .now() + afterExpandDelay) { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            if expanded && self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: targetId) {
                self.finishAntigravityAndVerify(bundleId: bundleId, item: item, stage: "sidebar_expand", generation: generation, startedAt: startedAt)
                return
            }

            // 阶段 3（B3 核心）：侧栏 AXScrollArea 分步滚动，全程不弹 Search Conversations
            self.scrollAntigravitySidebarAndFind(
                bundleId: bundleId,
                item: item,
                step: 0,
                maxSteps: 6,
                generation: generation,
                startedAt: startedAt
            )
        }
    }

    private func scrollAntigravitySidebarAndFind(
        bundleId: String,
        item: SessionItem,
        step: Int,
        maxSteps: Int,
        generation: UInt64,
        startedAt: Date
    ) {
        guard isCurrentGeneration(generation) else { return }
        if step >= maxSteps {
            // 阶段 4：最后兜底才是 Search Conversations
            tryAntigravityPickerFallback(bundleId: bundleId, item: item, generation: generation, startedAt: startedAt)
            return
        }

        let fraction = Float(step + 1) / Float(maxSteps)
        let scrolled = scrollAntigravitySidebarStep(bundleId: bundleId, fraction: fraction)
        if !scrolled {
            tryAntigravityPickerFallback(bundleId: bundleId, item: item, generation: generation, startedAt: startedAt)
            return
        }

        axQueue.asyncAfter(deadline: .now() + 0.065) { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            if self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: item.rawId) {
                self.finishAntigravityAndVerify(bundleId: bundleId, item: item, stage: "sidebar_scroll_\(step + 1)", generation: generation, startedAt: startedAt)
                return
            }
            self.scrollAntigravitySidebarAndFind(
                bundleId: bundleId,
                item: item,
                step: step + 1,
                maxSteps: maxSteps,
                generation: generation,
                startedAt: startedAt
            )
        }
    }

    private func scrollAntigravitySidebarStep(bundleId: String, fraction: Float) -> Bool {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) else {
            return false
        }
        let appElement = makeAppElement(app.processIdentifier, enableElectron: true)
        let roots = collectWindowRoots(for: appElement)
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXURLAttribute as CFString,
            kAXVerticalScrollBarAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]

        for root in roots {
            let sidebars = findSidebarContainers(in: root, maxNodes: 350, skipExternalWebAreas: true)
            let searchRoots = sidebars.isEmpty ? [root] : sidebars
            for start in searchRoots {
                var queue: [AXUIElement] = [start]
                var head = 0
                var visited = 0
                while head < queue.count && visited < 600 {
                    let node = queue[head]
                    head += 1
                    visited += 1
                    let vals = copyMultipleAttributes(node, attrs)
                    let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
                    if isExternalEmbeddedWebArea(role: role, urlObj: vals[kAXURLAttribute as CFString]) { continue }
                    let subrole = vals[kAXSubroleAttribute as CFString] as? String ?? ""
                    if subrole == "AXLandmarkMain" { continue }
                    if role == (kAXScrollAreaRole as String) {
                        if let vbar = vals[kAXVerticalScrollBarAttribute as CFString] {
                            let sb = vbar as! AXUIElement
                            let clamped = max(0.0, min(1.0, fraction))
                            if AXUIElementSetAttributeValue(sb, kAXValueAttribute as CFString, NSNumber(value: clamped)) == .success {
                                return true
                            }
                        }
                        if AXUIElementPerformAction(node, "AXScrollDownByPage" as CFString) == .success {
                            return true
                        }
                    }
                    if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                        queue.append(contentsOf: children.prefix(200))
                    }
                }
            }
        }
        return false
    }

    private func finishAntigravityAndVerify(
        bundleId: String,
        item: SessionItem,
        stage: String,
        generation: UInt64,
        startedAt: Date
    ) {
        axQueue.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            let verified = self.verifyAntigravityActiveURL(bundleId: bundleId, targetId: item.rawId, raiseIfMatched: false)
            // 精确 AXLink 点击即使 WebArea URL 延迟刷新也大概率已切入；记录真实 verified 字段供统计
            JumpMetricsLogger.log(
                provider: .antigravity,
                rawId: item.rawId,
                stage: stage,
                startedAt: startedAt,
                verified: verified,
                success: true
            )
            self.confirmJumpSucceeded(for: item)
        }
    }

    /// B5：真实成功校验 —— 检查 Antigravity 窗口的 AXWebArea.AXURL 是否包含 `/c/<targetId>`
    private func verifyAntigravityActiveURL(bundleId: String, targetId: String, raiseIfMatched: Bool) -> Bool {
        let needle = "/c/\(targetId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
        guard needle.count > 3,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) else {
            return false
        }
        let appElement = makeAppElement(app.processIdentifier, enableElectron: true)
        let roots = collectWindowRoots(for: appElement)
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXURLAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]

        for root in roots {
            var queue: [AXUIElement] = [root]
            var head = 0
            var visited = 0
            while head < queue.count && visited < 400 {
                let node = queue[head]
                head += 1
                visited += 1
                let vals = copyMultipleAttributes(node, attrs)
                let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
                if role == "AXWebArea" {
                    let urlStr = extractURLString(vals[kAXURLAttribute as CFString])?.lowercased() ?? ""
                    if urlStr.contains(needle) {
                        if raiseIfMatched {
                            AXUIElementPerformAction(root, kAXRaiseAction as CFString)
                        }
                        return true
                    }
                    // 跳过内嵌外部浏览器网页与 data: 空白页子树，避免耗尽节点预算
                    if isExternalEmbeddedWebArea(role: role, urlObj: vals[kAXURLAttribute as CFString]) {
                        continue
                    }
                }
                if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                    queue.append(contentsOf: children.prefix(60))
                }
            }
        }
        return false
    }

    static func isAntigravityDialogContainer(role: String, subrole: String) -> Bool {
        subrole == "AXDialog"
            || subrole == "AXLandmarkDialog"
            || subrole == "AXApplicationDialog"
            || role == "AXSheet"
            || role == "AXPopover"
    }

    static func isAntigravityPickerSearchInput(role: String, placeholder: String) -> Bool {
        let isInputRole = (role == (kAXTextFieldRole as String) || role == "AXSearchField" || role == "AXComboBox")
        guard isInputRole else { return false }
        let ph = placeholder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ph.contains("search")
            || ph.contains("conversation")
            || ph.contains("搜索")
            || ph.contains("对话")
    }

    static func isAntigravitySidebarLandmark(subrole: String, description: String, title: String) -> (preferred: Bool, fallback: Bool) {
        let desc = description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ttl = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if desc == "sidebar" || desc == "侧边栏" || desc == "边栏" || ttl == "侧边栏" || ttl == "边栏" {
            return (true, false)
        }
        let isNav = (subrole == "AXLandmarkNavigation" || subrole == "AXLandmarkComplementary")
        let isExcluded = (desc == "breadcrumb" || desc == "面包屑导航" || desc == "conversation turns" || desc == "对话轮次")
        return (false, isNav && !isExcluded)
    }

    static func matchesAntigravityPickerResult(
        normalizedTarget: String,
        candidateTexts: [String],
        combinedValue: String?
    ) -> Bool {
        guard !normalizedTarget.isEmpty else { return false }
        for raw in candidateTexts {
            let norm = raw.lowercased()
                .replacingOccurrences(of: "…", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if norm == normalizedTarget {
                return true
            }
        }
        if let combined = combinedValue {
            let normCombined = combined.lowercased()
                .replacingOccurrences(of: "…", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if normCombined == normalizedTarget {
                return true
            }
            if normCombined.hasPrefix(normalizedTarget) {
                let nextIdx = normCombined.index(normCombined.startIndex, offsetBy: normalizedTarget.count)
                if nextIdx == normCombined.endIndex || normCombined[nextIdx].isWhitespace {
                    return true
                }
            }
        }
        return false
    }

    private func tryExpandAntigravitySidebarSilently(bundleId: String, item: SessionItem) -> Bool {
        var expandedAny = false
        let isStandalone = (item.projectId == nil || item.projectId?.isEmpty == true)
        let showMorePrefixes = ["See all", "Show ", "再显示", "查看全部", "显示更多", "显示 "]

        if isStandalone {
            if performButtonClick(bundleId: bundleId, exactCandidates: ["Conversations", "对话", "会话"], onlyIfCollapsed: true) {
                expandedAny = true
            }
            if performButtonClick(bundleId: bundleId, prefixCandidates: showMorePrefixes) {
                expandedAny = true
            }
        } else {
            if performButtonClick(bundleId: bundleId, exactCandidates: ["Projects", "项目"], onlyIfCollapsed: true) {
                expandedAny = true
            }
            if let ws = item.workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty,
               performButtonClick(bundleId: bundleId, exactCandidates: [ws], onlyIfCollapsed: true) {
                expandedAny = true
            }
            if performButtonClick(bundleId: bundleId, prefixCandidates: showMorePrefixes) {
                expandedAny = true
            }
        }

        return expandedAny
    }

    /// 第 1 级：优先只在侧栏 landmark 内搜索 `/c/<targetId>` 的 AXLink（B4：索引游标 + CopyMultipleAttributeValues + 跳过正文）
    @discardableResult
    private func performAntigravityExactLinkClick(bundleId: String, targetId: String, includeModals: Bool = false) -> Bool {
        let trimmedId = targetId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedId.isEmpty,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) else {
            return false
        }
        let appElement = makeAppElement(app.processIdentifier, enableElectron: true)
        let roots = collectWindowRoots(for: appElement)
        let needle = "/c/\(trimmedId)"
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXURLAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]

        struct LinkMatch {
            let root: AXUIElement
            let node: AXUIElement
            let urlStr: String
            let hasDescription: Bool
        }
        var matches: [LinkMatch] = []

        for root in roots {
            let startNodes: [AXUIElement]
            if includeModals {
                startNodes = [root]
            } else {
                let sidebars = findSidebarContainers(in: root, maxNodes: 350, skipExternalWebAreas: true)
                startNodes = sidebars.isEmpty ? [root] : sidebars
            }

            for start in startNodes {
                var queue: [AXUIElement] = [start]
                var head = 0
                var visited = 0
                let limit = includeModals ? 3000 : 1800
                while head < queue.count && visited < limit {
                    let node = queue[head]
                    head += 1
                    visited += 1

                    let vals = copyMultipleAttributes(node, attrs)
                    let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
                    if isExternalEmbeddedWebArea(role: role, urlObj: vals[kAXURLAttribute as CFString]) {
                        continue
                    }
                    let subrole = vals[kAXSubroleAttribute as CFString] as? String ?? ""
                    if !includeModals && subrole == "AXLandmarkMain" {
                        continue
                    }

                    if role == "AXLink",
                       let urlStr = extractURLString(vals[kAXURLAttribute as CFString])?.lowercased(),
                       urlStr.contains(needle) {
                        let desc = (vals[kAXDescriptionAttribute as CFString] as? String)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let candidate = LinkMatch(root: root, node: node, urlStr: urlStr, hasDescription: !desc.isEmpty)
                        if !urlStr.contains("tab=") && !desc.isEmpty {
                            AXUIElementPerformAction(root, kAXRaiseAction as CFString)
                            if triggerPress(on: node) {
                                return true
                            }
                        }
                        matches.append(candidate)
                        continue // AXLink 内部不再展开
                    }

                    if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                        queue.append(contentsOf: children.prefix(400))
                    }
                }
            }
        }

        guard let best = matches.sorted(by: { lhs, rhs in
            let lhsNoTab = !lhs.urlStr.contains("tab=")
            let rhsNoTab = !rhs.urlStr.contains("tab=")
            if lhsNoTab != rhsNoTab { return lhsNoTab }
            if lhs.hasDescription != rhs.hasDescription { return lhs.hasDescription }
            return false
        }).first else {
            return false
        }

        AXUIElementPerformAction(best.root, kAXRaiseAction as CFString)
        if best.urlStr.contains("tab=") {
            return true
        }
        return triggerPress(on: best.node)
    }

    @discardableResult
    private func performExactButtonClick(bundleId: String, candidates: [String], searchWholeWindow: Bool = false) -> Bool {
        performButtonClick(bundleId: bundleId, exactCandidates: candidates, searchWholeWindow: searchWholeWindow)
    }

    @discardableResult
    private func performButtonClick(
        bundleId: String,
        exactCandidates: [String] = [],
        prefixCandidates: [String] = [],
        onlyIfCollapsed: Bool = false,
        searchWholeWindow: Bool = false
    ) -> Bool {
        let exactTargets = Set(
            exactCandidates
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        let prefixTargets = prefixCandidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        guard (!exactTargets.isEmpty || !prefixTargets.isEmpty),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) else {
            return false
        }
        let appElement = makeAppElement(app.processIdentifier, enableElectron: true)
        let roots = collectWindowRoots(for: appElement)
        let buttonRole = kAXButtonRole as String
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXURLAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXExpandedAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]

        let isAntigravity = (bundleId == SessionProviderKind.antigravity.bundleIdentifier)
        for root in roots {
            let startNodes: [AXUIElement]
            if searchWholeWindow {
                startNodes = [root]
            } else {
                let sidebars = findSidebarContainers(in: root, maxNodes: 350, skipExternalWebAreas: isAntigravity)
                startNodes = sidebars.isEmpty ? [root] : sidebars
            }
            for start in startNodes {
                var queue: [AXUIElement] = [start]
                var head = 0
                var visited = 0
                while head < queue.count && visited < 1800 {
                    let node = queue[head]
                    head += 1
                    visited += 1

                    let vals = copyMultipleAttributes(node, attrs)
                    let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
                    if isAntigravity && isExternalEmbeddedWebArea(role: role, urlObj: vals[kAXURLAttribute as CFString]) { continue }
                    let subrole = vals[kAXSubroleAttribute as CFString] as? String ?? ""
                    if subrole == "AXLandmarkMain" { continue }

                    if role == buttonRole {
                        let expanded = (vals[kAXExpandedAttribute as CFString] as? NSNumber)?.boolValue
                        if !(onlyIfCollapsed && expanded == true) {
                            let desc = (vals[kAXDescriptionAttribute as CFString] as? String)?
                                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                            let title = (vals[kAXTitleAttribute as CFString] as? String)?
                                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                            let matchedExact = (!desc.isEmpty && exactTargets.contains(desc))
                                || (!title.isEmpty && exactTargets.contains(title))
                            let matchedPrefix = (!desc.isEmpty && prefixTargets.contains(where: { desc.hasPrefix($0) }))
                                || (!title.isEmpty && prefixTargets.contains(where: { title.hasPrefix($0) }))
                            if matchedExact || matchedPrefix {
                                AXUIElementPerformAction(root, kAXRaiseAction as CFString)
                                if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success || triggerPress(on: node) {
                                    return true
                                }
                            }
                        }
                        continue
                    }

                    if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                        queue.append(contentsOf: children.prefix(400))
                    }
                }
            }
        }
        return false
    }

    /// 最后兜底：Search Conversations（优先直接点击弹窗内已展示的匹配项，再安全粘贴过滤，失败必按 ESC 关弹窗绝不卡屏）
    private func tryAntigravityPickerFallback(bundleId: String, item: SessionItem, generation: UInt64, startedAt: Date) {
        guard isCurrentGeneration(generation) else { return }
        let cleanQuery = String(item.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(36))
        let normalizedTitle = normalizeForMatch(item.title)
        guard bundleId == SessionProviderKind.antigravity.bundleIdentifier,
              !cleanQuery.isEmpty,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) else {
            JumpMetricsLogger.log(provider: .antigravity, rawId: item.rawId, stage: "picker_skipped", startedAt: startedAt, verified: false, success: false)
            return
        }

        let pid = app.processIdentifier
        activateApp(bundleId: bundleId, appPath: item.provider.appPath)

        let preAppElement = makeAppElement(pid, enableElectron: true)
        let pickerAlreadyOpen = (findAntigravityPickerSearchField(in: preAppElement) != nil)
        if !pickerAlreadyOpen {
            let clickedSearchButton = performExactButtonClick(
                bundleId: bundleId,
                candidates: ["Search Conversations", "搜索对话"],
                searchWholeWindow: true
            )
            if !clickedSearchButton {
                postKeyCombo(pid: pid, keyCode: 40, flags: .maskCommand) // Cmd+K fallback
            }
        }

        axQueue.asyncAfter(deadline: .now() + (pickerAlreadyOpen ? 0.08 : 0.24)) { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }

            // 阶段 4a：弹窗打开时先尝试精确 /c/<targetId> 链接，再尝试直接在弹窗列表(AXList)按精确标题点选（无需动剪贴板）
            if self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: item.rawId, includeModals: true) {
                self.verifyOrFallbackAfterPickerClick(
                    bundleId: bundleId,
                    pid: pid,
                    item: item,
                    stage: "picker_direct_link",
                    canFallbackReturn: false,
                    generation: generation,
                    startedAt: startedAt
                )
                return
            }

            if self.performAntigravityModalTitleClick(bundleId: bundleId, normalizedTitle: normalizedTitle) {
                self.verifyOrFallbackAfterPickerClick(
                    bundleId: bundleId,
                    pid: pid,
                    item: item,
                    stage: "picker_direct_title",
                    canFallbackReturn: false,
                    generation: generation,
                    startedAt: startedAt
                )
                return
            }

            let appElement = self.makeAppElement(pid, enableElectron: true)
            let searchField = self.findAntigravityPickerSearchField(in: appElement)
            if let searchField {
                _ = AXUIElementPerformAction(searchField, kAXPressAction as CFString)
                _ = AXUIElementSetAttributeValue(searchField, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                if let existing = self.axStringAttribute(searchField, kAXValueAttribute as CFString),
                   !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.postKeyCombo(pid: pid, keyCode: 0, flags: .maskCommand) // Cmd+A 清空旧搜索词
                }
            }

            // 阶段 4b：通过无损备份剪贴板 + Cmd+V 粘贴到搜索框（确保触发 React onChange 过滤），并回读校验是否真正填入
            var snapshot: PasteboardSnapshot?
            var writtenChangeCount = -1
            DispatchQueue.main.sync {
                let pb = NSPasteboard.general
                snapshot = PasteboardSnapshot.capture(from: pb)
                pb.clearContents()
                pb.setString(cleanQuery, forType: .string)
                writtenChangeCount = pb.changeCount
            }

            self.postKeyCombo(pid: pid, keyCode: 9, flags: .maskCommand) // Cmd+V

            self.axQueue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self, self.isCurrentGeneration(generation) else {
                    DispatchQueue.main.async {
                        snapshot?.restore(to: NSPasteboard.general, expectedChangeCount: writtenChangeCount)
                    }
                    return
                }

                var inputHasQuery = self.isSearchFieldPopulated(searchField: searchField, appElement: appElement, expectedQuery: cleanQuery)
                if !inputHasQuery {
                    if let searchField {
                        _ = AXUIElementPerformAction(searchField, kAXPressAction as CFString)
                        _ = AXUIElementSetAttributeValue(searchField, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    }
                    _ = self.performPasteMenuAction(appElement: appElement)
                }

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    snapshot?.restore(to: NSPasteboard.general, expectedChangeCount: writtenChangeCount)
                }

                self.axQueue.asyncAfter(deadline: .now() + 0.30) { [weak self] in
                    guard let self, self.isCurrentGeneration(generation) else { return }

                    inputHasQuery = inputHasQuery || self.isSearchFieldPopulated(searchField: searchField, appElement: appElement, expectedQuery: cleanQuery)

                    // 优先尝试真实 /c/<targetId> 的 AXLink，再优先在弹窗 AXList 中精确点击匹配标题的项（支持 AXPress 的列表项）
                    if self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: item.rawId, includeModals: true) {
                        self.verifyOrFallbackAfterPickerClick(
                            bundleId: bundleId,
                            pid: pid,
                            item: item,
                            stage: "picker_exact_link",
                            canFallbackReturn: inputHasQuery,
                            generation: generation,
                            startedAt: startedAt
                        )
                        return
                    }

                    if self.performAntigravityModalTitleClick(bundleId: bundleId, normalizedTitle: normalizedTitle) {
                        self.verifyOrFallbackAfterPickerClick(
                            bundleId: bundleId,
                            pid: pid,
                            item: item,
                            stage: "picker_modal_title",
                            canFallbackReturn: inputHasQuery,
                            generation: generation,
                            startedAt: startedAt
                        )
                        return
                    }

                    guard inputHasQuery else {
                        self.postKeyCombo(pid: pid, keyCode: 53, flags: []) // ESC
                        JumpMetricsLogger.log(
                            provider: .antigravity,
                            rawId: item.rawId,
                            stage: "picker_input_miss",
                            startedAt: startedAt,
                            verified: false,
                            success: false
                        )
                        return
                    }

                    // 兜底：搜索框已填入关键词但标题未精确命中（例如标题动态更新），按 Return 选中第一条匹配结果
                    self.executePickerReturnAndVerify(
                        bundleId: bundleId,
                        pid: pid,
                        item: item,
                        normalizedTitle: normalizedTitle,
                        allowTitleFallback: false,
                        generation: generation,
                        startedAt: startedAt
                    )
                }
            }
        }
    }

    /// 点击弹窗内链接/选项后的闭环验证：若未真正切换到目标 /c/<id>，自动降级 Return 或关闭残留弹窗
    private func verifyOrFallbackAfterPickerClick(
        bundleId: String,
        pid: pid_t,
        item: SessionItem,
        stage: String,
        canFallbackReturn: Bool,
        generation: UInt64,
        startedAt: Date
    ) {
        axQueue.asyncAfter(deadline: .now() + 0.20) { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            if self.verifyAntigravityActiveURL(bundleId: bundleId, targetId: item.rawId, raiseIfMatched: false) {
                JumpMetricsLogger.log(provider: .antigravity, rawId: item.rawId, stage: stage, startedAt: startedAt, verified: true, success: true)
                self.confirmJumpSucceeded(for: item)
                return
            }
            if canFallbackReturn {
                self.executePickerReturnAndVerify(
                    bundleId: bundleId,
                    pid: pid,
                    item: item,
                    normalizedTitle: self.normalizeForMatch(item.title),
                    allowTitleFallback: false,
                    generation: generation,
                    startedAt: startedAt
                )
            } else {
                self.postKeyCombo(pid: pid, keyCode: 53, flags: []) // ESC 关闭残留弹窗
                JumpMetricsLogger.log(provider: .antigravity, rawId: item.rawId, stage: "\(stage)_miss", startedAt: startedAt, verified: false, success: false)
            }
        }
    }

    private func executePickerReturnAndVerify(
        bundleId: String,
        pid: pid_t,
        item: SessionItem,
        normalizedTitle: String,
        allowTitleFallback: Bool,
        generation: UInt64,
        startedAt: Date
    ) {
        postKeyCombo(pid: pid, keyCode: 36, flags: []) // Return
        axQueue.asyncAfter(deadline: .now() + 0.28) { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            if self.verifyAntigravityActiveURL(bundleId: bundleId, targetId: item.rawId, raiseIfMatched: false) {
                JumpMetricsLogger.log(provider: .antigravity, rawId: item.rawId, stage: "picker_return_verified", startedAt: startedAt, verified: true, success: true)
                self.confirmJumpSucceeded(for: item)
                return
            }
            if allowTitleFallback && self.performAntigravityModalTitleClick(bundleId: bundleId, normalizedTitle: normalizedTitle) {
                self.verifyOrFallbackAfterPickerClick(
                    bundleId: bundleId,
                    pid: pid,
                    item: item,
                    stage: "picker_modal_title",
                    canFallbackReturn: false,
                    generation: generation,
                    startedAt: startedAt
                )
                return
            }
            self.postKeyCombo(pid: pid, keyCode: 53, flags: []) // ESC 关闭残留弹窗
            JumpMetricsLogger.log(provider: .antigravity, rawId: item.rawId, stage: "picker_return_miss", startedAt: startedAt, verified: false, success: false)
        }
    }

    /// 在 Antigravity 的 Search Conversations 弹窗中按精确标题点击目标对话行（优先限定在 AXDialog/AXApplicationDialog 内的 AXList 中查找，兼容支持 AXPress 的 AXStaticText 列表项，严格排除输入框）
    @discardableResult
    private func performAntigravityModalTitleClick(bundleId: String, normalizedTitle: String) -> Bool {
        guard !normalizedTitle.isEmpty,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) else {
            return false
        }
        let appElement = makeAppElement(app.processIdentifier, enableElectron: true)
        let roots = collectWindowRoots(for: appElement)
        let inputRoles: Set<String> = [
            kAXTextFieldRole as String,
            "AXSearchField",
            "AXComboBox",
            kAXTextAreaRole as String
        ]
        let clickableItemRoles: Set<String> = [
            kAXButtonRole as String,
            "AXLink",
            kAXRowRole as String,
            kAXCellRole as String,
            "AXMenuItem",
            "AXListItem"
        ]
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXURLAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXValueAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]

        for root in roots {
            let dialogs = findDialogContainers(in: root, maxNodes: 1000)
            guard !dialogs.isEmpty else { continue }
            for dialog in dialogs {
                let lists = findListContainers(in: dialog, maxNodes: 200)
                let startNodes = lists.isEmpty ? [dialog] : lists
                let insideList = !lists.isEmpty

                for start in startNodes {
                    var queue: [AXUIElement] = [start]
                    var head = 0
                    var visited = 0
                    while head < queue.count && visited < 1200 {
                        let node = queue[head]
                        head += 1
                        visited += 1

                        let vals = copyMultipleAttributes(node, attrs)
                        let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
                        if inputRoles.contains(role) { continue }
                        if isExternalEmbeddedWebArea(role: role, urlObj: vals[kAXURLAttribute as CFString]) {
                            continue
                        }

                        let children = (vals[kAXChildrenAttribute as CFString] as? [AXUIElement]) ?? []
                        // Antigravity 2.43+ 弹窗 AXList 内的结果行是自带 AXPress 的 AXStaticText，其第一个子 AXStaticText 为纯标题
                        let isPressableListStaticText = insideList
                            && role == (kAXStaticTextRole as String)
                            && supportsPress(node)

                        if clickableItemRoles.contains(role) || isPressableListStaticText {
                            var texts: [String] = []
                            if let t = vals[kAXTitleAttribute as CFString] as? String, !t.isEmpty { texts.append(t) }
                            if let d = vals[kAXDescriptionAttribute as CFString] as? String, !d.isEmpty { texts.append(d) }
                            if !children.isEmpty && children.count <= 8 {
                                let childAttrs: [CFString] = [kAXRoleAttribute as CFString, kAXValueAttribute as CFString, kAXTitleAttribute as CFString]
                                for ch in children {
                                    let cv = copyMultipleAttributes(ch, childAttrs)
                                    let cr = cv[kAXRoleAttribute as CFString] as? String ?? ""
                                    if inputRoles.contains(cr) { continue }
                                    if cr == (kAXStaticTextRole as String) {
                                        if let v = cv[kAXValueAttribute as CFString] as? String, !v.isEmpty { texts.append(v) }
                                        if let t = cv[kAXTitleAttribute as CFString] as? String, !t.isEmpty { texts.append(t) }
                                    }
                                }
                            }
                            let combinedVal = vals[kAXValueAttribute as CFString] as? String
                            if Self.matchesAntigravityPickerResult(
                                normalizedTarget: normalizedTitle,
                                candidateTexts: texts,
                                combinedValue: combinedVal
                            ) {
                                AXUIElementPerformAction(root, kAXRaiseAction as CFString)
                                _ = AXUIElementPerformAction(node, "AXScrollToVisible" as CFString)
                                if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success || triggerPress(on: node) {
                                    return true
                                }
                            }
                            // 已检查过 pressable 结果行，不再展开其内部纯展示子节点
                            if isPressableListStaticText {
                                continue
                            }
                        }

                        if !children.isEmpty {
                            queue.append(contentsOf: children.prefix(200))
                        }
                    }
                }
            }
        }
        return false
    }

    private func findListContainers(in container: AXUIElement, maxNodes: Int) -> [AXUIElement] {
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]
        var found: [AXUIElement] = []
        var queue: [AXUIElement] = [container]
        var head = 0
        var visited = 0
        while head < queue.count && visited < maxNodes {
            let node = queue[head]
            head += 1
            visited += 1
            let vals = copyMultipleAttributes(node, attrs)
            let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
            if role == (kAXListRole as String) {
                found.append(node)
                continue
            }
            if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                queue.append(contentsOf: children.prefix(120))
            }
        }
        return found
    }

    private func findDialogContainers(in root: AXUIElement, maxNodes: Int) -> [AXUIElement] {
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXURLAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]
        var found: [AXUIElement] = []
        var queue: [AXUIElement] = [root]
        var head = 0
        var visited = 0
        while head < queue.count && visited < maxNodes {
            let node = queue[head]
            head += 1
            visited += 1
            let vals = copyMultipleAttributes(node, attrs)
            let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
            if isExternalEmbeddedWebArea(role: role, urlObj: vals[kAXURLAttribute as CFString]) {
                continue
            }
            let subrole = vals[kAXSubroleAttribute as CFString] as? String ?? ""
            if Self.isAntigravityDialogContainer(role: role, subrole: subrole) {
                found.append(node)
                continue
            }
            if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                queue.append(contentsOf: children.prefix(120))
            }
        }
        return found
    }

    private func findAntigravityPickerSearchField(in appElement: AXUIElement) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef {
            let elem = focused as! AXUIElement
            let role = axStringAttribute(elem, kAXRoleAttribute as CFString) ?? ""
            let placeholder = axStringAttribute(elem, kAXPlaceholderValueAttribute as CFString) ?? ""
            if Self.isAntigravityPickerSearchInput(role: role, placeholder: placeholder) {
                return elem
            }
        }
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXURLAttribute as CFString,
            kAXPlaceholderValueAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]
        var fallbackTextField: AXUIElement?
        for root in collectWindowRoots(for: appElement) {
            let dialogs = findDialogContainers(in: root, maxNodes: 1000)
            let starts = dialogs.isEmpty ? [root] : dialogs
            for start in starts {
                var queue: [AXUIElement] = [start]
                var head = 0
                var visited = 0
                while head < queue.count && visited < 800 {
                    let node = queue[head]
                    head += 1
                    visited += 1
                    let vals = copyMultipleAttributes(node, attrs)
                    let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
                    if isExternalEmbeddedWebArea(role: role, urlObj: vals[kAXURLAttribute as CFString]) { continue }
                    let placeholder = vals[kAXPlaceholderValueAttribute as CFString] as? String ?? ""
                    if Self.isAntigravityPickerSearchInput(role: role, placeholder: placeholder) {
                        return node
                    }
                    // 兜底只接受弹窗内的 AXTextField / AXSearchField，绝不误选无 placeholder 的范围筛选 AXComboBox（如 val='对话'）
                    if !dialogs.isEmpty && fallbackTextField == nil
                        && (role == (kAXTextFieldRole as String) || role == "AXSearchField") {
                        fallbackTextField = node
                    }
                    if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                        queue.append(contentsOf: children.prefix(120))
                    }
                }
            }
        }
        return fallbackTextField
    }

    private func isSearchFieldPopulated(searchField: AXUIElement?, appElement: AXUIElement, expectedQuery: String = "") -> Bool {
        let queryPrefix = normalizeForMatch(String(expectedQuery.prefix(8)))
        func matchesValue(_ rawVal: String?) -> Bool {
            guard let val = rawVal?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty else {
                return false
            }
            if queryPrefix.isEmpty { return true }
            let normVal = normalizeForMatch(val)
            return normVal.contains(queryPrefix) || queryPrefix.hasPrefix(normVal)
        }

        if let field = searchField {
            return matchesValue(axStringAttribute(field, kAXValueAttribute as CFString))
        }
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef {
            let elem = focused as! AXUIElement
            let role = axStringAttribute(elem, kAXRoleAttribute as CFString) ?? ""
            let placeholder = axStringAttribute(elem, kAXPlaceholderValueAttribute as CFString) ?? ""
            if Self.isAntigravityPickerSearchInput(role: role, placeholder: placeholder)
                || role == (kAXTextFieldRole as String)
                || role == "AXSearchField" {
                return matchesValue(axStringAttribute(elem, kAXValueAttribute as CFString))
            }
        }
        return false
    }

    // MARK: - B7：侧栏精确匹配（DeepSeek 严格全等 + role 过滤，去模糊 contains）

    @discardableResult
    private func performSidebarExactClick(
        bundleId: String,
        targetId: String,
        normalizedTitle: String,
        exactSidebarOnly: Bool
    ) -> Bool {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) else {
            return false
        }
        let appElement = makeAppElement(app.processIdentifier, enableElectron: true)
        let roots = collectWindowRoots(for: appElement)

        for root in roots {
            let sidebars = findSidebarContainers(in: root, maxNodes: 350)
            let targets = sidebars.isEmpty ? [root] : sidebars
            for start in targets {
                if let match = findExactSidebarElement(
                    in: start,
                    targetId: targetId.lowercased(),
                    normalizedTitle: normalizedTitle,
                    exactSidebarOnly: exactSidebarOnly,
                    maxNodes: 3000
                ) {
                    AXUIElementPerformAction(root, kAXRaiseAction as CFString)
                    return triggerPress(on: match)
                }
            }
        }
        return false
    }

    private func findExactSidebarElement(
        in root: AXUIElement,
        targetId: String,
        normalizedTitle: String,
        exactSidebarOnly: Bool,
        maxNodes: Int
    ) -> AXUIElement? {
        let allowedSidebarRoles: Set<String> = [
            kAXButtonRole as String,
            "AXLink",
            kAXRowRole as String,
            kAXCellRole as String,
            kAXGroupRole as String,
            "AXOutlineRow",
            "AXListItem"
        ]
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXURLAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXValueAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]

        var queue: [AXUIElement] = [root]
        var head = 0
        var visited = 0

        while head < queue.count && visited < maxNodes {
            let node = queue[head]
            head += 1
            visited += 1

            let vals = copyMultipleAttributes(node, attrs)
            let subrole = vals[kAXSubroleAttribute as CFString] as? String ?? ""
            if subrole == "AXLandmarkMain" {
                continue
            }

            if !targetId.isEmpty,
               let urlStr = extractURLString(vals[kAXURLAttribute as CFString])?.lowercased(),
               (urlStr.contains("/c/\(targetId)") || urlStr.contains(targetId)) {
                return node
            }

            let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
            let children = (vals[kAXChildrenAttribute as CFString] as? [AXUIElement]) ?? []

            // DeepSeek 仅允许交互/侧栏行角色全等匹配，绝不匹配正文 AXStaticText，也绝不做 contains 模糊匹配
            if !normalizedTitle.isEmpty && (!exactSidebarOnly || allowedSidebarRoles.contains(role)) {
                let candidates = collectCandidateTexts(vals: vals, children: children)
                for c in candidates {
                    if c == normalizedTitle || stripClaudeSidebarStatusSuffixes(c) == normalizedTitle {
                        return node
                    }
                }
            }

            if !children.isEmpty {
                queue.append(contentsOf: children.prefix(400))
            }
        }
        return nil
    }

    // MARK: - AX 辅助工具（B4：批量属性读取 + Landmark 查找 + 游标 BFS）

    private func collectWindowRoots(for appElement: AXUIElement) -> [AXUIElement] {
        var roots: [AXUIElement] = []
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focusedWin = focusedRef {
            roots.append(focusedWin as! AXUIElement)
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement] {
            for w in windows where !roots.contains(where: { CFEqual($0, w) }) {
                roots.append(w)
            }
        }
        if roots.isEmpty {
            roots.append(appElement)
        }
        return roots
    }

    /// 定位侧栏 Landmark 容器（Navigation / Complementary / Sidebar），跳过 AXLandmarkMain；Antigravity 下同时跳过内嵌外部网页
    private func findSidebarContainers(in root: AXUIElement, maxNodes: Int, skipExternalWebAreas: Bool = false) -> [AXUIElement] {
        let attrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXURLAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]
        var preferred: [AXUIElement] = []
        var fallback: [AXUIElement] = []
        var queue: [AXUIElement] = [root]
        var head = 0
        var visited = 0

        while head < queue.count && visited < maxNodes {
            let node = queue[head]
            head += 1
            visited += 1

            let vals = copyMultipleAttributes(node, attrs)
            let role = vals[kAXRoleAttribute as CFString] as? String ?? ""
            if skipExternalWebAreas && isExternalEmbeddedWebArea(role: role, urlObj: vals[kAXURLAttribute as CFString]) {
                continue
            }
            let subrole = vals[kAXSubroleAttribute as CFString] as? String ?? ""
            if subrole == "AXLandmarkMain" {
                continue
            }
            let desc = vals[kAXDescriptionAttribute as CFString] as? String ?? ""
            let title = vals[kAXTitleAttribute as CFString] as? String ?? ""
            let landmark = Self.isAntigravitySidebarLandmark(subrole: subrole, description: desc, title: title)
            if landmark.preferred {
                preferred.append(node)
                continue
            }
            if landmark.fallback {
                fallback.append(node)
                continue
            }
            if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                queue.append(contentsOf: children.prefix(120))
            }
        }
        return preferred.isEmpty ? fallback : preferred
    }

    /// 识别内嵌浏览器外部网页或 data: 空白页的 AXWebArea，遍历宿主 UI 时直接剪枝，避免外部网页 DOM 耗尽节点预算
    private func isExternalEmbeddedWebArea(role: String, urlObj: AnyObject?) -> Bool {
        guard role == "AXWebArea", let urlStr = extractURLString(urlObj)?.lowercased(), !urlStr.isEmpty else {
            return false
        }
        if urlStr.hasPrefix("http://127.0.0.1")
            || urlStr.hasPrefix("http://localhost")
            || urlStr.hasPrefix("file://")
            || urlStr.hasPrefix("app://")
            || urlStr.hasPrefix("vscode-") {
            return false
        }
        return urlStr.hasPrefix("http://")
            || urlStr.hasPrefix("https://")
            || urlStr.hasPrefix("data:")
            || urlStr.hasPrefix("about:")
    }

    /// 剥离 Claude.app 侧边栏 AXLink 尾部附带的状态文案，保证与纯会话标题一致
    private func stripClaudeSidebarStatusSuffixes(_ normalized: String) -> String {
        let suffixes = [
            "需要您的输入", "需要输入", "等待批准", "等待授权", "请求权限",
            "needs your input", "needs input", "waiting for you", "approval required",
            "运行中", "思考中", "running", "thinking",
            "未读回复", "未读", "unread reply", "unread"
        ]
        var text = normalized
        var changed = true
        while changed {
            changed = false
            for suffix in suffixes {
                guard text.count > suffix.count, text.hasSuffix(suffix) else { continue }
                let idx = text.index(text.endIndex, offsetBy: -suffix.count)
                let prev = text[text.index(before: idx)]
                if prev.isWhitespace || prev == "·" || prev == "," || prev == "，" {
                    text = String(text[..<idx]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·,，")))
                    changed = true
                    break
                }
            }
        }
        return text
    }

    private func copyMultipleAttributes(_ element: AXUIElement, _ attrs: [CFString]) -> [CFString: AnyObject] {
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, attrs as CFArray, [], &valuesRef)
        guard err == .success, let arr = valuesRef as? [AnyObject], arr.count == attrs.count else {
            return [:]
        }
        var dict: [CFString: AnyObject] = [:]
        dict.reserveCapacity(attrs.count)
        let axErrorTypeId = AXValueGetTypeID()
        for i in 0..<attrs.count {
            let obj = arr[i]
            // 缺失属性返回类型为 kAXValueAXErrorType 的 AXValue，过滤掉
            if CFGetTypeID(obj) == axErrorTypeId {
                let axVal = obj as! AXValue
                if AXValueGetType(axVal) == .axError {
                    continue
                }
            }
            dict[attrs[i]] = obj
        }
        return dict
    }

    private func extractURLString(_ raw: AnyObject?) -> String? {
        guard let raw else { return nil }
        if let url = raw as? URL { return url.absoluteString }
        if let str = raw as? String { return str }
        return nil
    }

    private func performPasteMenuAction(appElement: AXUIElement) -> Bool {
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBar = menuBarRef else {
            return false
        }
        let attrs: [CFString] = [
            kAXIdentifierAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]
        var queue: [AXUIElement] = [menuBar as! AXUIElement]
        var head = 0
        var visited = 0
        while head < queue.count && visited < 400 {
            let node = queue[head]
            head += 1
            visited += 1
            let vals = copyMultipleAttributes(node, attrs)
            let identifier = (vals[kAXIdentifierAttribute as CFString] as? String)?.lowercased() ?? ""
            let title = (vals[kAXTitleAttribute as CFString] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if identifier == "paste:" || title == "Paste" || title == "粘贴" {
                if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                    return true
                }
            }
            if let children = vals[kAXChildrenAttribute as CFString] as? [AXUIElement], !children.isEmpty {
                queue.append(contentsOf: children)
            }
        }
        return false
    }

    private func postKeyCombo(pid: pid_t, keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.postToPid(pid)
        up.postToPid(pid)
    }

    private func collectCandidateTexts(vals: [CFString: AnyObject], children: [AXUIElement]) -> [String] {
        var rawTexts: [String] = []
        if let t = vals[kAXTitleAttribute as CFString] as? String { rawTexts.append(t) }
        if let d = vals[kAXDescriptionAttribute as CFString] as? String { rawTexts.append(d) }
        if let v = vals[kAXValueAttribute as CFString] as? String { rawTexts.append(v) }

        if !children.isEmpty && children.count <= 8 {
            let childAttrs: [CFString] = [kAXValueAttribute as CFString, kAXTitleAttribute as CFString]
            var childJoined = ""
            for ch in children {
                let cv = copyMultipleAttributes(ch, childAttrs)
                if let val = cv[kAXValueAttribute as CFString] as? String, !val.isEmpty {
                    childJoined += val
                } else if let title = cv[kAXTitleAttribute as CFString] as? String, !title.isEmpty {
                    childJoined += title
                }
            }
            if !childJoined.isEmpty {
                rawTexts.append(childJoined)
            }
        }

        return rawTexts
            .map { normalizeForMatch($0) }
            .filter { !$0.isEmpty }
    }

    private func triggerPress(on element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<6 {
            guard let node = current else { break }
            if supportsPress(node) {
                if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                    return true
                }
            }
            current = axParent(node)
        }
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    private func supportsPress(_ element: AXUIElement) -> Bool {
        var actionsRef: CFArray?
        guard AXUIElementCopyActionNames(element, &actionsRef) == .success,
              let actions = actionsRef as? [String] else {
            return false
        }
        return actions.contains(kAXPressAction as String)
    }

    private func axParent(_ element: AXUIElement) -> AXUIElement? {
        var parentRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef) == .success,
              let parent = parentRef else {
            return nil
        }
        return (parent as! AXUIElement)
    }

    private func axStringAttribute(_ element: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success else { return nil }
        return ref as? String
    }

    private func normalizeForMatch(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "…", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
