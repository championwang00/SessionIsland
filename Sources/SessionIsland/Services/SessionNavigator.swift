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

final class SessionNavigator {
    static let shared = SessionNavigator()

    private let axQueue = DispatchQueue(label: "com.sessionisland.axnav", qos: .userInitiated)
    private var pendingAXWork: DispatchWorkItem?
    private var permissionPollTimer: Timer?
    private var hasPromptedAccessibilityOnce = false
    private var lastPendingItem: SessionItem?

    private init() {}

    func isAccessibilityTrusted() -> Bool {
        checkEffectiveAccessibilityAccess(includeLinkCount: false).effectiveAXTrusted
    }

    func checkEffectiveAccessibilityAccess(includeLinkCount: Bool = false) -> AXAccessDiagnostics {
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
                let appElem = AXUIElementCreateApplication(app.processIdentifier)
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
        return AXAccessDiagnostics(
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
    }

    private func countAntigravitySessionLinks(app: NSRunningApplication) -> Int {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)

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

        var count = 0
        var remainingBudget = 1500
        for root in roots {
            if remainingBudget <= 0 { break }
            var queue: [AXUIElement] = [root]
            while !queue.isEmpty && remainingBudget > 0 {
                let node = queue.removeFirst()
                remainingBudget -= 1
                if let urlStr = axURLString(node)?.lowercased(), urlStr.contains("/c/") {
                    count += 1
                }
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement], !children.isEmpty {
                    queue.append(contentsOf: children.prefix(250))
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

    /// 触发系统原生辅助功能授权小弹窗并置顶（不打开大窗口遮挡它），用户点小窗「打开系统设置」即可自动注册进入列表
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

    /// 打开系统设置辅助功能页面并在 Finder 高亮选中当前 .app，方便直接拖拽加入列表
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
                if self.isAccessibilityTrusted() {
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
            SessionProviderKind.grokBot.bundleIdentifier,
            SessionProviderKind.deepseek.bundleIdentifier
        ]
        for bid in targets {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .first(where: { $0.processIdentifier != currentPid && !$0.isTerminated }) {
                let elem = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetAttributeValue(elem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(elem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
        }
    }

    /// 点击具体 Session：直达对应客户端的该 session 内容页面
    func openSession(_ item: SessionItem) {
        switch item.provider {
        case .gpt:
            if let urlStr = item.deepLinkURL, let url = URL(string: urlStr) {
                let opened = NSWorkspace.shared.open(url)
                if url.scheme == "codex" {
                    activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                }
                if opened {
                    confirmJumpSucceeded(for: item)
                }
            } else {
                activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
            }

        case .grokBot:
            if let urlStr = item.deepLinkURL, let url = URL(string: urlStr), NSWorkspace.shared.open(url) {
                activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                confirmJumpSucceeded(for: item)
            } else {
                activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                if isAccessibilityTrusted() {
                    scheduleSidebarAXSelect(
                        bundleId: item.provider.bundleIdentifier,
                        appPath: item.provider.appPath,
                        item: item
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
                item: item
            )

        case .deepseek:
            if isAccessibilityTrusted() {
                if let url = URL(string: "dsh://open") {
                    NSWorkspace.shared.open(url)
                }
                activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
            } else {
                lastPendingItem = item
            }
            scheduleSidebarAXSelect(
                bundleId: item.provider.bundleIdentifier,
                appPath: item.provider.appPath,
                item: item
            )

        case .claude:
            if let urlStr = item.deepLinkURL, let url = URL(string: urlStr), NSWorkspace.shared.open(url) {
                activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                if !item.rawId.hasPrefix("local_") {
                    confirmJumpSucceeded(for: item)
                }
            } else {
                activateApp(bundleId: item.provider.bundleIdentifier, appPath: item.provider.appPath)
                if isAccessibilityTrusted() {
                    scheduleSidebarAXSelect(
                        bundleId: item.provider.bundleIdentifier,
                        appPath: item.provider.appPath,
                        item: item
                    )
                }
            }
        }
    }

    /// 打开指定平台的过滤/总览页面（仅在用户主动点击「筛选页」时触发）
    func openFilterPage(for provider: SessionProviderKind, sampleItem: SessionItem? = nil) {
        switch provider {
        case .gpt:
            if let url = URL(string: "codex://launch") {
                NSWorkspace.shared.open(url)
            }
            activateApp(bundleId: provider.bundleIdentifier, appPath: provider.appPath)

        case .grokBot:
            if let url = URL(string: "grokbot://app/v1/sidebar?tab=overview") {
                NSWorkspace.shared.open(url)
            }
            activateApp(bundleId: provider.bundleIdentifier, appPath: provider.appPath)

        case .antigravity:
            if let proj = sampleItem?.projectId, !proj.isEmpty,
               let encoded = proj.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               let url = URL(string: "antigravity://open?project=\(encoded)") {
                NSWorkspace.shared.open(url)
            } else if let url = URL(string: "antigravity://open") {
                NSWorkspace.shared.open(url)
            }
            activateApp(bundleId: provider.bundleIdentifier, appPath: provider.appPath)

        case .deepseek:
            if let url = URL(string: "dsh://open") {
                NSWorkspace.shared.open(url)
            }
            activateApp(bundleId: provider.bundleIdentifier, appPath: provider.appPath)

        case .claude:
            if let url = URL(string: "claude://code/needs-input?source=desktop_action") {
                NSWorkspace.shared.open(url)
            }
            activateApp(bundleId: provider.bundleIdentifier, appPath: provider.appPath)
        }
    }

    func openFallbackWeb(_ item: SessionItem) {
        guard let web = item.fallbackWebURL, let url = URL(string: web) else { return }
        if NSWorkspace.shared.open(url) {
            confirmJumpSucceeded(for: item)
        }
    }

    private func confirmJumpSucceeded(for item: SessionItem) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            ViewReceiptStore.shared.markCardClicked(for: item)
            Task { @MainActor in
                SessionMonitor.shared.refreshNow()
            }
        }
    }

    private func activateApp(bundleId: String, appPath: String) {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
            running.unhide()
            running.activate(options: [.activateAllWindows])
            return
        }
        guard !appPath.isEmpty else { return }
        let appURL = URL(fileURLWithPath: appPath)
        if FileManager.default.fileExists(atPath: appPath) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
        }
    }

    // MARK: - Electron / Desktop 三级精准会话定位

    private func scheduleSidebarAXSelect(
        bundleId: String,
        appPath: String,
        item: SessionItem
    ) {
        pendingAXWork?.cancel()
        permissionPollTimer?.invalidate()

        let diag = checkEffectiveAccessibilityAccess(includeLinkCount: false)
        if !diag.effectiveAXTrusted {
            // 严禁自动弹出 macOS 系统 universalAccessAuthWarn 授权框！仅记录挂起条目并在面板展示「一键重绑」引导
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
                    if self.isAccessibilityTrusted() {
                        t.invalidate()
                        self.lastPendingItem = nil
                        Task { @MainActor in
                            SessionMonitor.shared.refreshAXTrustState(forceWriteSnapshot: true)
                            SessionMonitor.shared.setAXPermissionHint(false)
                        }
                        if bundleId == SessionProviderKind.deepseek.bundleIdentifier,
                           let url = URL(string: "dsh://open") {
                            NSWorkspace.shared.open(url)
                        }
                        self.activateApp(bundleId: bundleId, appPath: appPath)
                        self.runMultiStageAXSelect(bundleId: bundleId, item: item)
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
            SessionMonitor.shared.refreshAXTrustState(forceWriteSnapshot: false)
            SessionMonitor.shared.setAXPermissionHint(false)
        }
        runMultiStageAXSelect(bundleId: bundleId, item: item)
    }

    private func runMultiStageAXSelect(bundleId: String, item: SessionItem) {
        if bundleId == SessionProviderKind.antigravity.bundleIdentifier {
            runAntigravityPrecisionSelect(bundleId: bundleId, item: item)
            return
        }

        let targetId = item.rawId
        let targetTitle = item.title
        let normalizedTitle = normalizeForMatch(targetTitle)
        let workspaceName = item.workspaceName

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }

            // 第一级（Pass 1）：直接查找 /c/<cascadeId> 或会话标题
            if self.performAXClick(bundleId: bundleId, targetId: targetId, normalizedTitle: normalizedTitle) {
                self.confirmJumpSucceeded(for: item)
                return
            }

            // 第一级（Pass 2）：等待 Electron 构建渲染无障碍树或窗口唤醒后重试
            self.axQueue.asyncAfter(deadline: .now() + 0.24) {
                if self.performAXClick(bundleId: bundleId, targetId: targetId, normalizedTitle: normalizedTitle) {
                    self.confirmJumpSucceeded(for: item)
                    return
                }

                // 第二级：若会话折叠在项目工作区内，尝试先点开项目再点击会话
                if let ws = workspaceName, !ws.isEmpty,
                   self.performAXClick(bundleId: bundleId, targetId: "", normalizedTitle: self.normalizeForMatch(ws)) {
                    self.axQueue.asyncAfter(deadline: .now() + 0.25) {
                        if self.performAXClick(bundleId: bundleId, targetId: targetId, normalizedTitle: normalizedTitle) {
                            self.confirmJumpSucceeded(for: item)
                        }
                    }
                }
            }
        }
        pendingAXWork = work
        axQueue.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    /// Antigravity 专用三级精准跳转（严禁用宽泛文本匹配 AXStaticText，防止误点正文或看板文本）
    private func runAntigravityPrecisionSelect(bundleId: String, item: SessionItem) {
        let targetId = item.rawId
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }

            // 第 1 级（Pass 1）：纯精确 AXLink URL (/c/<targetId>) 直点
            if self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: targetId) {
                self.confirmJumpSucceeded(for: item)
                return
            }

            // 第 1 级（Pass 2）：等待 Electron 构建渲染无障碍树或窗口唤醒后重试精确 AXLink
            self.axQueue.asyncAfter(deadline: .now() + 0.24) { [weak self] in
                guard let self else { return }
                if self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: targetId) {
                    self.confirmJumpSucceeded(for: item)
                    return
                }

                // 第 2 级：静默展开侧边栏折叠区（0 搜索弹窗、0 剪贴板干扰）
                if self.tryExpandAntigravitySidebarSilently(bundleId: bundleId, item: item) {
                    self.axQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                        guard let self else { return }
                        if self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: targetId) {
                            self.confirmJumpSucceeded(for: item)
                            return
                        }
                        // 第 3 级：全局会话搜索器精准兜底
                        self.tryAntigravityPickerFallback(bundleId: bundleId, item: item)
                    }
                    return
                }

                // 第 3 级：全局会话搜索器精准兜底
                self.tryAntigravityPickerFallback(bundleId: bundleId, item: item)
            }
        }
        pendingAXWork = work
        axQueue.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    /// 第 2 级：静默展开侧边栏折叠的 Conversations / 工作区 / See all 按钮，仅匹配 AXButton
    private func tryExpandAntigravitySidebarSilently(bundleId: String, item: SessionItem) -> Bool {
        var expandedAny = false
        let isStandalone = (item.projectId == nil || item.projectId?.isEmpty == true)

        if isStandalone {
            if performButtonClick(bundleId: bundleId, exactCandidates: ["Conversations"], onlyIfCollapsed: true) {
                expandedAny = true
            }
            if performButtonClick(bundleId: bundleId, prefixCandidates: ["See all", "Show "]) {
                expandedAny = true
            }
        } else if let ws = item.workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty {
            if performButtonClick(bundleId: bundleId, exactCandidates: [ws], onlyIfCollapsed: true) {
                expandedAny = true
            }
            if performButtonClick(bundleId: bundleId, prefixCandidates: ["See all", "Show "]) {
                expandedAny = true
            }
        } else if performButtonClick(bundleId: bundleId, prefixCandidates: ["See all", "Show "]) {
            expandedAny = true
        }

        return expandedAny
    }

    /// 第 1 级：仅遍历 AXLink 角色并匹配 /c/<targetId>，优先选择非 tab= 且带 description 的侧边栏会话链接
    @discardableResult
    private func performAntigravityExactLinkClick(bundleId: String, targetId: String) -> Bool {
        let trimmedId = targetId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedId.isEmpty,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first else {
            return false
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        let roots = collectWindowRoots(for: appElement)
        let needle = "/c/\(trimmedId)"
        let linkRole = "AXLink"

        struct LinkMatch {
            let root: AXUIElement
            let node: AXUIElement
            let urlStr: String
            let hasDescription: Bool
        }

        var matches: [LinkMatch] = []

        for root in roots {
            var queue: [AXUIElement] = [root]
            var visited = 0
            while !queue.isEmpty && visited < 4000 {
                let node = queue.removeFirst()
                visited += 1

                let role = axStringAttribute(node, kAXRoleAttribute as CFString) ?? ""
                if role == linkRole,
                   let urlStr = axURLString(node)?.lowercased(),
                   urlStr.contains(needle) {
                    let desc = axStringAttribute(node, kAXDescriptionAttribute as CFString)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let candidate = LinkMatch(
                        root: root,
                        node: node,
                        urlStr: urlStr,
                        hasDescription: !desc.isEmpty
                    )
                    if !urlStr.contains("tab=") && !desc.isEmpty {
                        AXUIElementPerformAction(root, kAXRaiseAction as CFString)
                        if triggerPress(on: node) {
                            return true
                        }
                    }
                    matches.append(candidate)
                }

                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement], !children.isEmpty {
                    queue.append(contentsOf: children.prefix(600))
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
            // 仅命中当前活跃窗口的 tab= 自链接时，raise 窗口即可切到目标对话
            return true
        }
        return triggerPress(on: best.node)
    }

    /// 精确查找并点击 AXButton（严格匹配 description 或 title，绝不匹配 AXStaticText）
    @discardableResult
    private func performExactButtonClick(bundleId: String, candidates: [String]) -> Bool {
        performButtonClick(bundleId: bundleId, exactCandidates: candidates)
    }

    @discardableResult
    private func performButtonClick(
        bundleId: String,
        exactCandidates: [String] = [],
        prefixCandidates: [String] = [],
        onlyIfCollapsed: Bool = false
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
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first else {
            return false
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        let roots = collectWindowRoots(for: appElement)
        let buttonRole = kAXButtonRole as String

        for root in roots {
            var queue: [AXUIElement] = [root]
            var visited = 0
            while !queue.isEmpty && visited < 4000 {
                let node = queue.removeFirst()
                visited += 1

                let role = axStringAttribute(node, kAXRoleAttribute as CFString) ?? ""
                if role == buttonRole, !(onlyIfCollapsed && isAXElementExpanded(node) == true) {
                    let desc = axStringAttribute(node, kAXDescriptionAttribute as CFString)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased() ?? ""
                    let title = axStringAttribute(node, kAXTitleAttribute as CFString)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased() ?? ""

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

                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement], !children.isEmpty {
                    queue.append(contentsOf: children.prefix(600))
                }
            }
        }
        return false
    }

    private func isAXElementExpanded(_ element: AXUIElement) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXExpandedAttribute as CFString, &ref) == .success,
              let num = ref as? NSNumber else {
            return nil
        }
        return num.boolValue
    }

    /// 第 3 级兜底：精确点击 Antigravity "Search Conversations" AXButton（回退 Cmd+K），粘贴标题搜索后直点 AXLink 或回车确认
    private func tryAntigravityPickerFallback(bundleId: String, item: SessionItem) {
        let cleanQuery = String(item.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(36))
        guard bundleId == SessionProviderKind.antigravity.bundleIdentifier,
              !cleanQuery.isEmpty,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first else {
            return
        }

        let pid = app.processIdentifier
        app.activate(options: [.activateAllWindows])

        let clickedSearchButton = performExactButtonClick(
            bundleId: bundleId,
            candidates: ["Search Conversations"]
        )
        if !clickedSearchButton {
            postKeyCombo(pid: pid, keyCode: 40, flags: .maskCommand) // Cmd+K fallback
        }

        axQueue.asyncAfter(deadline: .now() + 0.20) {
            let appElement = AXUIElementCreateApplication(pid)

            var savedString: String?
            DispatchQueue.main.sync {
                let pb = NSPasteboard.general
                savedString = pb.string(forType: .string)
                pb.clearContents()
                pb.setString(cleanQuery, forType: .string)
            }

            let pastedViaMenu = self.performPasteMenuAction(appElement: appElement)
            if !pastedViaMenu {
                var focusedRef: CFTypeRef?
                var setViaAX = false
                if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                   let focused = focusedRef {
                    let res = AXUIElementSetAttributeValue(focused as! AXUIElement, kAXValueAttribute as CFString, cleanQuery as CFTypeRef)
                    setViaAX = (res == .success)
                }
                if !setViaAX {
                    self.postKeyCombo(pid: pid, keyCode: 9, flags: .maskCommand) // Cmd+V
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                if let savedString {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(savedString, forType: .string)
                }
            }

            self.axQueue.asyncAfter(deadline: .now() + 0.26) {
                if self.performAntigravityExactLinkClick(bundleId: bundleId, targetId: item.rawId) {
                    self.axQueue.asyncAfter(deadline: .now() + 0.08) {
                        self.postKeyCombo(pid: pid, keyCode: 53, flags: []) // ESC 确保搜索弹窗不残留
                    }
                    self.confirmJumpSucceeded(for: item)
                } else {
                    self.postKeyCombo(pid: pid, keyCode: 36, flags: []) // Return 选中第一条搜索结果
                    self.confirmJumpSucceeded(for: item)
                }
            }
        }
    }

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

    private func performPasteMenuAction(appElement: AXUIElement) -> Bool {
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBar = menuBarRef else {
            return false
        }
        var queue: [AXUIElement] = [menuBar as! AXUIElement]
        var visited = 0
        while !queue.isEmpty && visited < 400 {
            let node = queue.removeFirst()
            visited += 1
            let identifier = axStringAttribute(node, kAXIdentifierAttribute as CFString)?.lowercased() ?? ""
            let title = axStringAttribute(node, kAXTitleAttribute as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if identifier == "paste:" || title == "Paste" || title == "粘贴" {
                if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                    return true
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement], !children.isEmpty {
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

    @discardableResult
    private func performAXClick(bundleId: String, targetId: String, normalizedTitle: String) -> Bool {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first else {
            return false
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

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

        for root in roots {
            if let match = findMatchingElement(
                in: root,
                targetId: targetId.lowercased(),
                normalizedTitle: normalizedTitle,
                maxNodes: 8000
            ) {
                AXUIElementPerformAction(root, kAXRaiseAction as CFString)
                return triggerPress(on: match)
            }
        }
        return false
    }

    private func findMatchingElement(
        in root: AXUIElement,
        targetId: String,
        normalizedTitle: String,
        maxNodes: Int
    ) -> AXUIElement? {
        var queue: [AXUIElement] = [root]
        var visited = 0
        var fallbackPartialMatch: AXUIElement?

        while !queue.isEmpty && visited < maxNodes {
            let node = queue.removeFirst()
            visited += 1

            if !targetId.isEmpty, let urlStr = axURLString(node)?.lowercased() {
                if urlStr.contains("/c/\(targetId)") || urlStr.contains(targetId) {
                    return node
                }
            }

            var childrenRef: CFTypeRef?
            let children: [AXUIElement]
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let arr = childrenRef as? [AXUIElement] {
                children = arr
            } else {
                children = []
            }

            if !normalizedTitle.isEmpty {
                let candidates = collectCandidateTexts(for: node, children: children)
                for c in candidates {
                    if c == normalizedTitle {
                        return node
                    }
                    if fallbackPartialMatch == nil && normalizedTitle.count >= 4 {
                        if c.contains(normalizedTitle) || (c.count >= 4 && normalizedTitle.contains(c)) {
                            fallbackPartialMatch = node
                        }
                    }
                }
            }

            if !children.isEmpty {
                queue.append(contentsOf: children.prefix(600))
            }
        }

        return fallbackPartialMatch
    }

    private func collectCandidateTexts(for node: AXUIElement, children: [AXUIElement]) -> [String] {
        var rawTexts: [String] = []
        if let t = axStringAttribute(node, kAXTitleAttribute as CFString) { rawTexts.append(t) }
        if let d = axStringAttribute(node, kAXDescriptionAttribute as CFString) { rawTexts.append(d) }
        if let v = axStringAttribute(node, kAXValueAttribute as CFString) { rawTexts.append(v) }

        if !children.isEmpty && children.count <= 8 {
            var childJoined = ""
            for ch in children {
                if let val = axStringAttribute(ch, kAXValueAttribute as CFString), !val.isEmpty {
                    childJoined += val
                } else if let title = axStringAttribute(ch, kAXTitleAttribute as CFString), !title.isEmpty {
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

    private func axURLString(_ element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &ref) == .success,
              let val = ref else {
            return nil
        }
        if let url = val as? URL {
            return url.absoluteString
        }
        if let str = val as? String {
            return str
        }
        return nil
    }

    private func normalizeForMatch(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "…", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
