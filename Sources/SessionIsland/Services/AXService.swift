import AppKit
import ApplicationServices
import Foundation

/// P2-3：统一 AX 访问 actor（统一 0.35s 超时、按 pid+windowNumber 缓存窗口元素）
actor AXService {
    static let shared = AXService()

    static let defaultTimeout: Float = 0.35

    private struct WindowCacheKey: Hashable {
        let pid: pid_t
        let windowNumber: Int
    }

    private struct CachedWindowEntry {
        let element: AXUIElement
        let cachedAt: TimeInterval
    }

    private var windowCache: [WindowCacheKey: CachedWindowEntry] = [:]
    private let windowCacheTTL: TimeInterval = 5.0

    func makeApplicationElement(pid: pid_t, enableElectron: Bool = true) -> AXUIElement {
        let elem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(elem, Self.defaultTimeout)
        if enableElectron {
            AXUIElementSetAttributeValue(elem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(elem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        return elem
    }

    func windows(for pid: pid_t, enableElectron: Bool = true) -> [AXUIElement] {
        let appElem = makeApplicationElement(pid: pid, enableElectron: enableElectron)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &ref) == .success,
              let wins = ref as? [AXUIElement] else {
            return []
        }
        let now = Date().timeIntervalSince1970
        for (idx, w) in wins.enumerated() {
            var numRef: CFTypeRef?
            let winNum: Int
            if AXUIElementCopyAttributeValue(w, "AXWindowNumber" as CFString, &numRef) == .success,
               let n = numRef as? NSNumber {
                winNum = n.intValue
            } else {
                winNum = idx
            }
            windowCache[WindowCacheKey(pid: pid, windowNumber: winNum)] = CachedWindowEntry(element: w, cachedAt: now)
        }
        if windowCache.count > 64 {
            windowCache = windowCache.filter { now - $0.value.cachedAt < windowCacheTTL }
        }
        return wins
    }

    func invalidate(pid: pid_t) {
        windowCache = windowCache.filter { $0.key.pid != pid }
    }
}

/// P2-3：基于 AXObserver 的 Grok Bot 侧栏变更监听，取代固定 4.5s 轮询
@MainActor
final class GrokAXObserver {
    static let shared = GrokAXObserver()

    private var observer: AXObserver?
    private var observedPid: pid_t = 0
    private var observedAppElement: AXUIElement?
    private var onChange: (() -> Void)?
    private var debounceWork: DispatchWorkItem?
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?

    private(set) var isObserving: Bool = false

    private init() {}

    func start(onChange: @escaping () -> Void) {
        self.onChange = onChange
        attachIfRunning()

        let nc = NSWorkspace.shared.notificationCenter
        if launchObserver == nil {
            launchObserver = nc.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == SessionProviderKind.grokBot.bundleIdentifier else { return }
                Task { @MainActor [weak self] in
                    self?.attachIfRunning()
                }
            }
        }
        if terminateObserver == nil {
            terminateObserver = nc.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == SessionProviderKind.grokBot.bundleIdentifier else { return }
                Task { @MainActor [weak self] in
                    self?.detach()
                }
            }
        }
    }

    func stop() {
        detach()
        let nc = NSWorkspace.shared.notificationCenter
        if let o = launchObserver { nc.removeObserver(o); launchObserver = nil }
        if let o = terminateObserver { nc.removeObserver(o); terminateObserver = nil }
        onChange = nil
    }

    func attachIfRunning() {
        guard AXIsProcessTrusted() else { return }
        let myPid = ProcessInfo.processInfo.processIdentifier
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.grokBot.bundleIdentifier)
            .first(where: { $0.processIdentifier != myPid && !$0.isTerminated }) else {
            detach()
            return
        }
        let pid = app.processIdentifier
        if observedPid == pid && observer != nil {
            return
        }
        detach()

        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let me = Unmanaged<GrokAXObserver>.fromOpaque(refcon).takeUnretainedValue()
            DispatchQueue.main.async {
                me.handleAXEvent()
            }
        }

        guard AXObserverCreate(pid, callback, &obs) == .success, let created = obs else {
            return
        }

        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, AXService.defaultTimeout)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications: [CFString] = [
            kAXValueChangedNotification as CFString,
            kAXTitleChangedNotification as CFString,
            kAXLayoutChangedNotification as CFString,
            kAXUIElementDestroyedNotification as CFString
        ]
        var addedAny = false
        for notif in notifications {
            let err = AXObserverAddNotification(created, appElem, notif, refcon)
            if err == .success || err == .notificationAlreadyRegistered {
                addedAny = true
            }
        }
        guard addedAny else { return }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        observer = created
        observedPid = pid
        observedAppElement = appElem
        isObserving = true
        GrokBotProvider.setAXObserverActive(true)
        Obs.collectLog.info("GrokAXObserver attached to pid=\(pid)")
    }

    private func detach() {
        debounceWork?.cancel()
        debounceWork = nil
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            observer = nil
        }
        observedAppElement = nil
        observedPid = 0
        isObserving = false
        GrokBotProvider.setAXObserverActive(false)
    }

    private func handleAXEvent() {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            GrokBotProvider.invalidateLiveSidebarCache()
            self?.onChange?()
        }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
}

/// 基于 AXObserver 的 ChatGPT 桌面端侧栏变更监听（leading+trailing 节流避免流式输出饿死刷新）
@MainActor
final class ChatGPTAXObserver {
    static let shared = ChatGPTAXObserver()

    private var observer: AXObserver?
    private var observedPid: pid_t = 0
    private var observedAppElement: AXUIElement?
    private var onChange: (() -> Void)?
    private var scheduledWork: DispatchWorkItem?
    private var trailingWork: DispatchWorkItem?
    private var lastEmitAt: TimeInterval = 0
    private let minInterval: TimeInterval = 2.0
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?

    private(set) var isObserving: Bool = false

    private init() {}

    func start(onChange: @escaping () -> Void) {
        self.onChange = onChange
        attachIfRunning()

        let nc = NSWorkspace.shared.notificationCenter
        if launchObserver == nil {
            launchObserver = nc.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == SessionProviderKind.gpt.bundleIdentifier else { return }
                Task { @MainActor [weak self] in
                    self?.attachIfRunning()
                }
            }
        }
        if terminateObserver == nil {
            terminateObserver = nc.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == SessionProviderKind.gpt.bundleIdentifier else { return }
                Task { @MainActor [weak self] in
                    self?.detach()
                }
            }
        }
    }

    func stop() {
        detach()
        let nc = NSWorkspace.shared.notificationCenter
        if let o = launchObserver { nc.removeObserver(o); launchObserver = nil }
        if let o = terminateObserver { nc.removeObserver(o); terminateObserver = nil }
        onChange = nil
    }

    func attachIfRunning() {
        guard AXIsProcessTrusted() else { return }
        let myPid = ProcessInfo.processInfo.processIdentifier
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: SessionProviderKind.gpt.bundleIdentifier)
            .first(where: { $0.processIdentifier != myPid && !$0.isTerminated }) else {
            detach()
            return
        }
        let pid = app.processIdentifier
        if observedPid == pid && observer != nil {
            return
        }
        detach()

        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let me = Unmanaged<ChatGPTAXObserver>.fromOpaque(refcon).takeUnretainedValue()
            DispatchQueue.main.async {
                me.handleAXEvent()
            }
        }

        guard AXObserverCreate(pid, callback, &obs) == .success, let created = obs else {
            return
        }

        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, AXService.defaultTimeout)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications: [CFString] = [
            kAXTitleChangedNotification as CFString,
            kAXLayoutChangedNotification as CFString,
            kAXValueChangedNotification as CFString,
            kAXUIElementDestroyedNotification as CFString,
            kAXCreatedNotification as CFString
        ]
        var addedAny = false
        for notif in notifications {
            let err = AXObserverAddNotification(created, appElem, notif, refcon)
            if err == .success || err == .notificationAlreadyRegistered {
                addedAny = true
            }
        }
        guard addedAny else { return }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        observer = created
        observedPid = pid
        observedAppElement = appElem
        isObserving = true
        CodexGPTProvider.setAXObserverActive(true)
        Obs.collectLog.info("ChatGPTAXObserver attached to pid=\(pid)")
    }

    private func detach() {
        scheduledWork?.cancel()
        scheduledWork = nil
        trailingWork?.cancel()
        trailingWork = nil
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            observer = nil
        }
        observedAppElement = nil
        observedPid = 0
        isObserving = false
        CodexGPTProvider.setAXObserverActive(false)
    }

    private func handleAXEvent() {
        if scheduledWork != nil { return }
        let now = Date().timeIntervalSince1970
        let delay = max(0.6, minInterval - (now - lastEmitAt))
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.scheduledWork = nil
            self.lastEmitAt = Date().timeIntervalSince1970
            CodexGPTProvider.invalidateLiveSidebarCache()
            self.onChange?()

            // 尾沿 4.0s 补采：ChatGPT 停笔不再发 AX 事件后，确保 3.5s 运行防抖结束时准时切到「未读/待看」
            self.trailingWork?.cancel()
            let tail = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.trailingWork = nil
                CodexGPTProvider.invalidateLiveSidebarCache()
                self.onChange?()
            }
            self.trailingWork = tail
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: tail)
        }
        scheduledWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
