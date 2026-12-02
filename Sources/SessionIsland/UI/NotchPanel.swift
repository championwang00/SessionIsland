import AppKit
import Combine
import QuartzCore
import SwiftUI

/// 实时液态动效状态模型：驱动单一黑盒外壳尺寸、贴顶/自由几何形变、果冻脉冲与过渡挂载状态
@MainActor
final class IslandMotionState: ObservableObject {
    @Published var dockProgress: CGFloat
    @Published var isDragging: Bool = false
    @Published var squishScale: CGSize = CGSize(width: 1, height: 1)
    @Published var stageSize: CGSize
    @Published var isContentExpanded: Bool
    @Published var isTransitioning: Bool = false
    @Published var expandedHeight: CGFloat = 412

    init(
        dockProgress: CGFloat,
        stageSize: CGSize,
        isContentExpanded: Bool,
        expandedHeight: CGFloat = 412
    ) {
        self.dockProgress = dockProgress
        self.stageSize = stageSize
        self.isContentExpanded = isContentExpanded
        self.expandedHeight = expandedHeight
    }
}

/// 确保非激活面板第一次单击即响应 SwiftUI Button，并用精确 bounds 的 NSTrackingArea 联动 Hover 检测
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    var onPointerActivity: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        // 严格追踪当前可见窗口 bounds，绝不使用 .inVisibleRect
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onPointerActivity?()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onPointerActivity?()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerActivity?()
    }
}

/// 静止休息态真实尺寸 100% 等于可见灵动岛黑框本身大小的独立悬浮面板（外部 0 像素透明热区）
/// 在原生 sendEvent 层精确分离「单击展开 / 闪电直达」与「实时液态拖拽 + 磁吸物理手感」
final class DraggableIslandPanel: NSPanel {
    var onDragStateChanged: ((Bool) -> Void)?
    var onDragMoved: ((NSRect) -> Void)?
    var onDragCompleted: ((NSRect) -> Void)?
    var onCompactPrimaryClick: (() -> Void)?
    var onCompactLightningClick: (() -> Void)?
    var isCompactModeProvider: (() -> Bool)?
    var hasRunningItemsProvider: (() -> Bool)?
    var stageSizeProvider: (() -> CGSize)?

    private var dragStartMouseLocation: NSPoint = .zero
    private var dragStartStageTopCenter: NSPoint = .zero
    private var didEnterDrag = false
    private var trackingMouseDown = false
    private var downLocalPoint: NSPoint = .zero

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isFloatingPanel = true
        // 层级 28（高于主菜单栏及系统状态栏），确保顶部区域灵敏捕获鼠标事件
        self.level = NSWindow.Level(rawValue: Int(NSWindow.Level.statusBar.rawValue) + 3)
        self.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle
        ]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.hidesOnDeactivate = false
        self.isMovableByWindowBackground = false
        self.acceptsMouseMovedEvents = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func resetDragOriginToCurrentFrame(stageTopCenter: NSPoint? = nil) {
        dragStartMouseLocation = NSEvent.mouseLocation
        dragStartStageTopCenter = stageTopCenter ?? NSPoint(x: frame.midX, y: frame.maxY)
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let localPt = event.locationInWindow
            let inCompact = isCompactModeProvider?() ?? false
            let stageWidth = stageSizeProvider?().width ?? frame.width
            let rightPad = max(0, (frame.width - stageWidth) * 0.5)
            let inExpandedHeader = !inCompact && (localPt.y >= frame.height - 42 && localPt.x < frame.width - rightPad - 175)

            if inCompact || inExpandedHeader {
                trackingMouseDown = true
                didEnterDrag = false
                downLocalPoint = localPt
                dragStartMouseLocation = NSEvent.mouseLocation
                dragStartStageTopCenter = NSPoint(x: frame.midX, y: frame.maxY)
            } else {
                trackingMouseDown = false
            }
            super.sendEvent(event)

        case .leftMouseDragged:
            if trackingMouseDown {
                let currentMouse = NSEvent.mouseLocation
                let rawDx = currentMouse.x - dragStartMouseLocation.x
                let rawDy = currentMouse.y - dragStartMouseLocation.y
                if !didEnterDrag && hypot(rawDx, rawDy) > 4.5 {
                    didEnterDrag = true
                    onDragStateChanged?(true)
                }
                if didEnterDrag {
                    // 使用可能已被 resetDragOriginToCurrentFrame 更新后的基准坐标，保证从展开态收缩时 0 跳变
                    let dx = currentMouse.x - dragStartMouseLocation.x
                    let dy = currentMouse.y - dragStartMouseLocation.y
                    let stageSz = stageSizeProvider?() ?? frame.size
                    let proposedTopCenter = NSPoint(
                        x: round(dragStartStageTopCenter.x + dx),
                        y: round(dragStartStageTopCenter.y + dy)
                    )
                    let proposedStageFrame = NSRect(
                        x: round(proposedTopCenter.x - stageSz.width * 0.5),
                        y: round(proposedTopCenter.y - stageSz.height),
                        width: stageSz.width,
                        height: stageSz.height
                    )
                    if let onDragMoved {
                        onDragMoved(proposedStageFrame)
                    } else {
                        setFrameOrigin(
                            NSPoint(
                                x: round(proposedTopCenter.x - frame.width * 0.5),
                                y: round(proposedTopCenter.y - frame.height)
                            )
                        )
                    }
                    return
                }
            }
            super.sendEvent(event)

        case .leftMouseUp:
            if trackingMouseDown {
                trackingMouseDown = false
                if didEnterDrag {
                    didEnterDrag = false
                    let stageSz = stageSizeProvider?() ?? frame.size
                    let finalStageFrame = NSRect(
                        x: round(frame.midX - stageSz.width * 0.5),
                        y: round(frame.maxY - stageSz.height),
                        width: stageSz.width,
                        height: stageSz.height
                    )
                    onDragStateChanged?(false)
                    onDragCompleted?(finalStageFrame)
                    return
                }
                // 紧凑态下未触发拖拽：直接保底响应单击（右侧 34pt 闪电按钮 vs 主体展开面板）
                if isCompactModeProvider?() == true {
                    let hasRunning = hasRunningItemsProvider?() ?? false
                    let stageWidth = stageSizeProvider?().width ?? frame.width
                    let rightPad = max(0, (frame.width - stageWidth) * 0.5)
                    let compactRightEdge = frame.width - rightPad
                    if hasRunning && downLocalPoint.x >= compactRightEdge - 34 {
                        onCompactLightningClick?()
                    } else {
                        onCompactPrimaryClick?()
                    }
                    super.sendEvent(event)
                    return
                }
            }
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }
}

@MainActor
final class IslandWindowController: NSObject, NSMenuDelegate {
    static let shared = IslandWindowController()

    private let expandedWidth: CGFloat = 412
    private let expandedListHeight: CGFloat = 412
    private let expandedSettingsHeight: CGFloat = 382

    private let dragCanvasPadX: CGFloat = 18
    private let dragCanvasPadBottom: CGFloat = 16
    private let springOvershootPadX: CGFloat = 10
    private let springOvershootPadBottom: CGFloat = 14

    private var panel: DraggableIslandPanel?
    private var hostingView: FirstMouseHostingView<IslandRootView>?
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var lastStatusTitle: String = ""

    private var monitor: SessionMonitor?
    private var motionState: IslandMotionState?
    private let preferences = AppPreferences.shared
    private var cancellables = Set<AnyCancellable>()

    private var globalMouseMoveMonitor: Any?
    private var globalClickMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var cachedScreens: [NSScreen] = []
    private var cachedScreenGeometries: [ScreenGeometry] = []

    private var dragDisplayLink: CADisplayLink?
    private var pendingDragStageFrame: NSRect?
    private var dragShrinkTask: Task<Void, Never>?

    private var isDragging = false
    private var isMagneticallySnapped = false
    private var isSnapImpactActive = false
    private var isCollapsingAnimationActive = false
    private var lastPresentationMode: IslandPresentationMode = .compact
    private var lastExpandedAt: Date = .distantPast
    private var lastDragEndedAt: Date = .distantPast
    private var lastCompactFrame: NSRect = .zero
    private var lastExpandedSafeZone: NSRect = .zero
    private var enterHoverStart: Date?
    private var exitHoverStart: Date?

    private var hoverExpandWorkItem: DispatchWorkItem?
    private var hoverCollapseWorkItem: DispatchWorkItem?
    private var collapseTightenTask: Task<Void, Never>?
    private var expandTightenTask: Task<Void, Never>?
    private var bannerTightenTask: Task<Void, Never>?
    private var dragTightenTask: Task<Void, Never>?
    private var squishRecoveryTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    func setup(monitor: SessionMonitor) {
        self.monitor = monitor
        refreshScreenGeometries()
        let initialSize = targetSize(for: monitor)
        let motion = IslandMotionState(
            dockProgress: preferences.isFlushWithScreenTop ? 1.0 : 0.0,
            stageSize: initialSize,
            isContentExpanded: monitor.presentationMode == .expanded,
            expandedHeight: monitor.showSettings ? expandedSettingsHeight : expandedListHeight
        )
        self.motionState = motion
        self.lastPresentationMode = monitor.presentationMode
        setupIslandPanel(monitor: monitor, motionState: motion)
        setupStandardStatusMenuItem()
        observeStateChanges(monitor: monitor)
        setupGlobalHoverAndClickMonitors()
    }

    func teardown() {
        hoverExpandWorkItem?.cancel()
        hoverExpandWorkItem = nil
        hoverCollapseWorkItem?.cancel()
        hoverCollapseWorkItem = nil
        collapseTightenTask?.cancel()
        expandTightenTask?.cancel()
        bannerTightenTask?.cancel()
        dragTightenTask?.cancel()
        dragShrinkTask?.cancel()
        squishRecoveryTask?.cancel()
        stopDragDisplayLink()

        if let m = globalMouseMoveMonitor { NSEvent.removeMonitor(m); globalMouseMoveMonitor = nil }
        if let m = globalClickMonitor { NSEvent.removeMonitor(m); globalClickMonitor = nil }
        if let o = screenObserver { NotificationCenter.default.removeObserver(o); screenObserver = nil }
        if let s = statusItem { NSStatusBar.system.removeStatusItem(s); statusItem = nil }
        panel?.orderOut(nil)
    }

    func moveToScreen(_ screen: NSScreen) {
        hoverExpandWorkItem?.cancel()
        hoverExpandWorkItem = nil
        hoverCollapseWorkItem?.cancel()
        hoverCollapseWorkItem = nil
        collapseTightenTask?.cancel()
        expandTightenTask?.cancel()
        bannerTightenTask?.cancel()
        dragTightenTask?.cancel()
        isCollapsingAnimationActive = false
        motionState?.isTransitioning = false
        panel?.ignoresMouseEvents = false

        preferences.moveToScreenTop(screen)
        if let motionState {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                motionState.dockProgress = 1.0
                motionState.squishScale = CGSize(width: 1.0, height: 1.0)
            }
        }
        applyStrictPanelFrame()
    }

    // MARK: - 独立灵动岛窗口管理

    private func setupIslandPanel(monitor: SessionMonitor, motionState: IslandMotionState) {
        let initialFrame = computeTargetFrame(monitor: monitor)
        lastCompactFrame = initialFrame
        let panel = DraggableIslandPanel(contentRect: initialFrame)

        panel.isCompactModeProvider = { [weak monitor] in
            monitor?.presentationMode == .compact
        }
        panel.hasRunningItemsProvider = { [weak monitor] in
            (monitor?.runningItems.isEmpty == false)
        }
        panel.stageSizeProvider = { [weak motionState] in
            motionState?.stageSize ?? CGSize(width: 208, height: 30)
        }
        panel.onCompactPrimaryClick = { [weak monitor] in
            guard let monitor else { return }
            if let banner = monitor.activeUpdateBanner {
                monitor.openSession(banner.item)
            } else {
                monitor.toggleExpanded()
            }
        }
        panel.onCompactLightningClick = { [weak monitor] in
            monitor?.jumpToNextRunningSession()
        }
        panel.onDragStateChanged = { [weak self] dragging in
            self?.handleDragStateChanged(dragging)
        }
        panel.onDragMoved = { [weak self] proposedStageFrame in
            self?.handleDragMoved(proposedStageFrame: proposedStageFrame)
        }
        panel.onDragCompleted = { [weak self] finalStageFrame in
            self?.snapAndSavePosition(from: finalStageFrame)
        }

        let rootView = IslandRootView(monitor: monitor, motionState: motionState, summary: monitor.summaryState)
        let hosting = FirstMouseHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: initialFrame.size)
        hosting.autoresizingMask = [.width, .height]
        hosting.onPointerActivity = { [weak self] in
            self?.evaluateMouseHover()
        }

        panel.contentView = hosting
        panel.orderFrontRegardless()

        self.panel = panel
        self.hostingView = hosting
        writeGeometrySnapshot(panelFrame: panel.frame)
    }

    private func refreshScreenGeometries() {
        let screens = NSScreen.screens
        cachedScreens = screens
        cachedScreenGeometries = screens.map { ScreenGeometry(screen: $0) }
    }

    private func screenGeometry(for screen: NSScreen) -> ScreenGeometry {
        if let idx = cachedScreens.firstIndex(where: { $0 === screen }), idx < cachedScreenGeometries.count {
            return cachedScreenGeometries[idx]
        }
        return ScreenGeometry(screen: screen)
    }

    private func compactTargetSize(for monitor: SessionMonitor, on screen: NSScreen? = nil) -> CGSize {
        let baseWidth: CGFloat
        if monitor.activeUpdateBanner != nil {
            baseWidth = 288
        } else {
            let hasItems = monitor.totalAttentionCount > 0
            baseWidth = hasItems ? 208 : 142
        }
        var width = baseWidth
        var height: CGFloat = 30

        // P2-5：刘海屏贴顶态适配（宽度 ≥ 刘海宽 + 两侧耳朵，高度对齐 safeAreaInsets.top；非刘海屏保持现状）
        if preferences.isFlushWithScreenTop {
            let targetScreen = screen ?? currentAnchorScreen()
            let geom = screenGeometry(for: targetScreen)
            if geom.hasNotch {
                width = max(baseWidth, ceil(geom.notchWidth + 120))
                height = max(30, ceil(geom.safeAreaTop))
            }
        }
        return CGSize(width: width, height: height)
    }

    private func currentAnchorScreen() -> NSScreen {
        if preferences.hasCustomFloatingPosition {
            return screenContaining(point: NSPoint(x: preferences.floatingMidX, y: preferences.floatingTopY - 12))
                ?? preferredDefaultScreen()
        }
        return preferredDefaultScreen()
    }

    private func targetSize(for monitor: SessionMonitor) -> CGSize {
        if monitor.presentationMode == .expanded {
            return CGSize(
                width: expandedWidth,
                height: monitor.showSettings ? expandedSettingsHeight : expandedListHeight
            )
        }
        return compactTargetSize(for: monitor)
    }

    private func computeTargetFrame(monitor: SessionMonitor, overrideSize: CGSize? = nil) -> NSRect {
        let size = overrideSize ?? targetSize(for: monitor)
        let anchorMidX: CGFloat
        let anchorTopY: CGFloat

        if preferences.hasCustomFloatingPosition {
            anchorMidX = preferences.floatingMidX
            anchorTopY = preferences.floatingTopY
        } else {
            let mainScreen = preferredDefaultScreen()
            anchorMidX = mainScreen.frame.midX
            anchorTopY = mainScreen.frame.maxY
        }

        let targetScreen = screenContaining(point: NSPoint(x: anchorMidX, y: anchorTopY - 12))
            ?? preferredDefaultScreen()
        let sFrame = targetScreen.frame

        var x = round(anchorMidX - size.width / 2.0)
        x = max(sFrame.minX + 6, min(x, sFrame.maxX - size.width - 6))

        var topY = anchorTopY
        topY = min(sFrame.maxY, max(sFrame.minY + size.height + 6, topY))
        let y = round(topY - size.height)

        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func paddedRect(around strictRect: NSRect, padX: CGFloat, padBottom: CGFloat) -> NSRect {
        NSRect(
            x: round(strictRect.minX - padX),
            y: round(strictRect.minY - padBottom),
            width: round(strictRect.width + padX * 2),
            height: round(strictRect.height + padBottom)
        )
    }

    private func setPanelTopCenter(_ topCenter: NSPoint) {
        guard let panel else { return }
        let origin = NSPoint(
            x: round(topCenter.x - panel.frame.width * 0.5),
            y: round(topCenter.y - panel.frame.height)
        )
        panel.setFrameOrigin(origin)
    }

    private func applyStrictPanelFrame() {
        guard let panel, let monitor, !isDragging else { return }
        let target = computeTargetFrame(monitor: monitor)
        if monitor.presentationMode == .compact {
            lastCompactFrame = target
        }
        if !framesApproximatelyEqual(panel.frame, target) {
            panel.setFrame(target, display: true, animate: false)
        }
        writeGeometrySnapshot(panelFrame: panel.frame)
    }

    private func writeGeometrySnapshot(panelFrame: NSRect) {
        guard let motionState, let monitor else { return }
        let snap = IslandGeometrySnapshot(
            pid: ProcessInfo.processInfo.processIdentifier,
            panelWidth: Double(panelFrame.width),
            panelHeight: Double(panelFrame.height),
            stageWidth: Double(motionState.stageSize.width),
            stageHeight: Double(motionState.stageSize.height),
            isExpanded: monitor.presentationMode == .expanded,
            isDragging: isDragging,
            updatedAt: ISO8601DateFormatter().string(from: Date())
        )
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport.appendingPathComponent("SessionIsland", isDirectory: true)
        let url = dir.appendingPathComponent("geometry_status.json")
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(snap) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func framesApproximatelyEqual(_ lhs: NSRect, _ rhs: NSRect) -> Bool {
        abs(lhs.width - rhs.width) < 0.5
            && abs(lhs.height - rhs.height) < 0.5
            && abs(lhs.origin.x - rhs.origin.x) < 0.5
            && abs(lhs.origin.y - rhs.origin.y) < 0.5
    }

    // MARK: - 拖拽阶段实时液态变形与磁吸物理引擎

    private func handleDragStateChanged(_ dragging: Bool) {
        isDragging = dragging
        motionState?.isDragging = dragging

        if dragging {
            enterHoverStart = nil
            exitHoverStart = nil
            hoverExpandWorkItem?.cancel()
            hoverExpandWorkItem = nil
            hoverCollapseWorkItem?.cancel()
            hoverCollapseWorkItem = nil
            isCollapsingAnimationActive = false
            collapseTightenTask?.cancel()
            expandTightenTask?.cancel()
            bannerTightenTask?.cancel()
            dragTightenTask?.cancel()
            dragShrinkTask?.cancel()

            guard let panel, let monitor, let motionState else { return }
            panel.ignoresMouseEvents = false

            let wasExpanded = (monitor.presentationMode == .expanded) || motionState.isContentExpanded
            let compactSize = compactTargetSize(for: monitor)

            // 拖拽时强制收缩为小巧圆角矩形，取消固定并回到紧凑态
            if monitor.isPinned {
                monitor.isPinned = false
            }
            if monitor.showSettings {
                monitor.showSettings = false
            }
            lastPresentationMode = .compact
            if monitor.presentationMode != .compact {
                monitor.presentationMode = .compact
            }
            motionState.isTransitioning = false

            let mouseLoc = NSEvent.mouseLocation
            let startScreen = screenContaining(point: mouseLoc) ?? preferredDefaultScreen()
            let sFrame = startScreen.frame

            let topCenter: NSPoint
            if wasExpanded {
                topCenter = NSPoint(
                    x: round(mouseLoc.x),
                    y: round(min(sFrame.maxY, mouseLoc.y + 15))
                )
            } else {
                topCenter = NSPoint(x: round(panel.frame.midX), y: round(panel.frame.maxY))
            }

            let distAtStart = abs(sFrame.maxY - topCenter.y)
            isMagneticallySnapped = (distAtStart <= 4.0)
                || (!wasExpanded && preferences.isFlushWithScreenTop && motionState.dockProgress > 0.5 && distAtStart <= 28.0)

            let dragCanvas = NSRect(
                x: round(topCenter.x - (compactSize.width + dragCanvasPadX * 2) * 0.5),
                y: round(topCenter.y - (compactSize.height + dragCanvasPadBottom)),
                width: round(compactSize.width + dragCanvasPadX * 2),
                height: round(compactSize.height + dragCanvasPadBottom)
            )

            if wasExpanded {
                // P2-5：从展开态进入拖拽时，先在旧画布内 0.12s 平滑收缩 stageSize，再切 dragCanvas 避免「跳一下」
                withAnimation(.easeOut(duration: 0.12)) {
                    motionState.isContentExpanded = false
                    motionState.stageSize = compactSize
                    if distAtStart > 28.0 {
                        motionState.dockProgress = 0.0
                    }
                }
                dragShrinkTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard !Task.isCancelled, let self, self.isDragging, let panel = self.panel else { return }
                    let curMouse = NSEvent.mouseLocation
                    let curScreen = self.screenContaining(point: curMouse) ?? self.preferredDefaultScreen()
                    let alignedCenter = NSPoint(
                        x: round(curMouse.x),
                        y: round(min(curScreen.frame.maxY, curMouse.y + 15))
                    )
                    let nextCanvas = NSRect(
                        x: round(alignedCenter.x - (compactSize.width + self.dragCanvasPadX * 2) * 0.5),
                        y: round(alignedCenter.y - (compactSize.height + self.dragCanvasPadBottom)),
                        width: round(compactSize.width + self.dragCanvasPadX * 2),
                        height: round(compactSize.height + self.dragCanvasPadBottom)
                    )
                    panel.setFrame(nextCanvas, display: true, animate: false)
                    panel.resetDragOriginToCurrentFrame(stageTopCenter: alignedCenter)
                }
            } else {
                motionState.isContentExpanded = false
                motionState.stageSize = compactSize
                panel.setFrame(dragCanvas, display: true, animate: false)
                panel.resetDragOriginToCurrentFrame(stageTopCenter: topCenter)

                if distAtStart > 28.0 && motionState.dockProgress > 0.01 {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.80)) {
                        motionState.dockProgress = 0.0
                    }
                }
            }

            startDragDisplayLink()
        } else {
            dragShrinkTask?.cancel()
            dragShrinkTask = nil
            stopDragDisplayLink()
        }
    }

    /// P2-5：启动 NSView.displayLink 将拖拽位移合并到当前显示器真实刷新率（60Hz / 165Hz 自动切换）
    private func startDragDisplayLink() {
        stopDragDisplayLink()
        guard let view = hostingView else { return }
        let link = view.displayLink(target: self, selector: #selector(onDragDisplayLinkTick(_:)))
        link.add(to: .main, forMode: .common)
        dragDisplayLink = link
    }

    private func stopDragDisplayLink() {
        dragDisplayLink?.invalidate()
        dragDisplayLink = nil
        pendingDragStageFrame = nil
    }

    @objc private func onDragDisplayLinkTick(_ link: CADisplayLink) {
        guard isDragging, let proposed = pendingDragStageFrame else { return }
        pendingDragStageFrame = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyDragFrameSynced(proposedStageFrame: proposed)
        CATransaction.commit()
    }

    private func handleDragMoved(proposedStageFrame: NSRect) {
        // P2-5：高频 mouseDragged 只合批记录目标 frame，由 displayLink 节拍统一提交，消除与 SwiftUI 弹簧的 1 帧错位
        pendingDragStageFrame = proposedStageFrame
        if dragDisplayLink == nil {
            applyDragFrameSynced(proposedStageFrame: proposedStageFrame)
        }
    }

    private func applyDragFrameSynced(proposedStageFrame: NSRect) {
        guard let motionState else { return }

        let mouseLoc = NSEvent.mouseLocation
        let proposedTopCenter = NSPoint(x: proposedStageFrame.midX, y: proposedStageFrame.maxY)
        let screen = screenContaining(point: mouseLoc)
            ?? screenContaining(point: proposedTopCenter)
            ?? preferredDefaultScreen()
        let sFrame = screen.frame

        let proposedTopY = proposedStageFrame.maxY
        let dist = abs(sFrame.maxY - proposedTopY)

        if !isMagneticallySnapped && dist <= 28 {
            // 状态跃迁：进入 28pt 吸附阈值 -> 立即锁顶 + 触觉反馈 + 一次液态拍击回弹
            isMagneticallySnapped = true
            isSnapImpactActive = true
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)

            setPanelTopCenter(NSPoint(x: proposedTopCenter.x, y: sFrame.maxY))

            withAnimation(.interpolatingSpring(mass: 0.7, stiffness: 380, damping: 19)) {
                motionState.dockProgress = 1.0
                motionState.squishScale = CGSize(width: 1.07, height: 0.90)
            }

            squishRecoveryTask?.cancel()
            squishRecoveryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 110_000_000)
                guard !Task.isCancelled, let self, let motionState = self.motionState else { return }
                self.isSnapImpactActive = false
                withAnimation(.spring(response: 0.24, dampingFraction: 0.62)) {
                    motionState.squishScale = CGSize(width: 1.0, height: 1.0)
                }
            }
        } else if isMagneticallySnapped && dist <= 42 {
            // 磁吸拉扯区间：窗口坐标极速跟手；微拉丝形变仅在变化显著时直接赋值，避免每帧触发弹簧重算
            setPanelTopCenter(NSPoint(x: proposedTopCenter.x, y: sFrame.maxY))

            let pull = min(1.0, max(0.0, sFrame.maxY - proposedTopY) / 42.0)
            if pull > 0.14 && isSnapImpactActive {
                squishRecoveryTask?.cancel()
                isSnapImpactActive = false
            }
            if !isSnapImpactActive {
                let nextSquish = CGSize(width: 1.0 - pull * 0.03, height: 1.0 + pull * 0.09)
                if abs(motionState.squishScale.height - nextSquish.height) > 0.015 {
                    motionState.squishScale = nextSquish
                }
            }
            if motionState.dockProgress < 0.99 {
                withAnimation(.interpolatingSpring(mass: 0.7, stiffness: 380, damping: 19)) {
                    motionState.dockProgress = 1.0
                }
            }
        } else if isMagneticallySnapped && dist > 42 {
            // 状态跃迁：超过 42pt 挣脱阈值 -> 触感断开 + 跳回鼠标位置 + 一次弹性回归圆角矩形
            isMagneticallySnapped = false
            squishRecoveryTask?.cancel()
            isSnapImpactActive = false
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)

            setPanelTopCenter(proposedTopCenter)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                motionState.squishScale = CGSize(width: 1.0, height: 1.0)
                motionState.dockProgress = 0.0
            }
        } else {
            // 普通自由拖拽帧：纯坐标更新，绝不每帧调用 withAnimation
            setPanelTopCenter(proposedTopCenter)
            if motionState.dockProgress > 0.01 {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                    motionState.dockProgress = 0.0
                    motionState.squishScale = CGSize(width: 1.0, height: 1.0)
                }
            } else if motionState.squishScale != CGSize(width: 1.0, height: 1.0) {
                motionState.squishScale = CGSize(width: 1.0, height: 1.0)
            }
        }
    }

    private func snapAndSavePosition(from draggedStageFrame: NSRect) {
        stopDragDisplayLink()
        dragShrinkTask?.cancel()
        dragShrinkTask = nil
        lastDragEndedAt = Date()
        squishRecoveryTask?.cancel()
        isSnapImpactActive = false

        let center = NSPoint(x: draggedStageFrame.midX, y: draggedStageFrame.midY)
        let mouseLoc = NSEvent.mouseLocation
        let targetScreen = (isMagneticallySnapped ? screenContaining(point: mouseLoc) : nil)
            ?? screenContaining(point: center)
            ?? preferredDefaultScreen()
        let geom = screenGeometry(for: targetScreen)
        let sFrame = geom.frame
        let vFrame = geom.visibleFrame

        let topDistToScreenTop = abs(draggedStageFrame.maxY - sFrame.maxY)
        let topDistToMenuBottom = abs(draggedStageFrame.maxY - vFrame.maxY)

        let snappedTopY: CGFloat
        let isFlushTop: Bool
        if isMagneticallySnapped || topDistToScreenTop <= 20 {
            snappedTopY = sFrame.maxY
            isFlushTop = true
        } else if geom.menuBarHeight > 0.5 && topDistToMenuBottom <= 20 {
            // 仅在存在菜单栏的屏幕上吸附菜单栏底（副屏 menuBarHeight == 0 显式跳过）
            snappedTopY = vFrame.maxY
            isFlushTop = false
        } else {
            snappedTopY = min(sFrame.maxY, max(sFrame.minY + draggedStageFrame.height + 10, draggedStageFrame.maxY))
            isFlushTop = (snappedTopY >= sFrame.maxY - 2)
        }
        isMagneticallySnapped = false

        let clampedMidX = max(
            sFrame.minX + draggedStageFrame.width / 2.0 + 6,
            min(draggedStageFrame.midX, sFrame.maxX - draggedStageFrame.width / 2.0 - 6)
        )

        preferences.hasCustomFloatingPosition = true
        preferences.floatingMidX = Double(clampedMidX)
        preferences.floatingTopY = Double(snappedTopY)
        preferences.isFlushWithScreenTop = isFlushTop

        if let motionState {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.74)) {
                motionState.dockProgress = isFlushTop ? 1.0 : 0.0
                motionState.squishScale = CGSize(width: 1.0, height: 1.0)
            }
        }

        // 先保持画布余量完成松手回弹，随后收紧为严格 0 像素透明热区尺寸
        let alignedTopCenter = NSPoint(x: round(clampedMidX), y: round(snappedTopY))
        setPanelTopCenter(alignedTopCenter)
        if let monitor {
            lastCompactFrame = computeTargetFrame(monitor: monitor, overrideSize: compactTargetSize(for: monitor))
        }

        dragTightenTask?.cancel()
        dragTightenTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 340_000_000)
            guard !Task.isCancelled, let self, !self.isDragging else { return }
            self.applyStrictPanelFrame()
        }
    }

    // MARK: - 展开 / 收起 / 横幅宽度 舞台协同调度

    private func syncStageAndPanel(previousMode: IslandPresentationMode) {
        guard let panel, let monitor, let motionState else { return }

        if isDragging {
            motionState.isContentExpanded = false
            motionState.isTransitioning = false
            let compactSz = compactTargetSize(for: monitor)
            if abs(motionState.stageSize.width - compactSz.width) > 0.5
                || abs(motionState.stageSize.height - compactSz.height) > 0.5 {
                motionState.stageSize = compactSz
            }
            return
        }

        let nextMode = monitor.presentationMode
        let nextStageSize = targetSize(for: monitor)
        let nextStrictFrame = computeTargetFrame(monitor: monitor, overrideSize: nextStageSize)

        if nextMode == .expanded {
            let needsExpandOrResize = (previousMode != .expanded)
                || !motionState.isContentExpanded
                || (abs(motionState.stageSize.width - nextStageSize.width) > 0.5)
                || (abs(motionState.stageSize.height - nextStageSize.height) > 0.5)

            // 展开：取消收起延迟收紧任务，立即恢复鼠标事件
            isCollapsingAnimationActive = false
            collapseTightenTask?.cancel()
            panel.ignoresMouseEvents = false

            guard needsExpandOrResize else { return }

            bannerTightenTask?.cancel()
            dragTightenTask?.cancel()

            let padded = paddedRect(around: nextStrictFrame, padX: springOvershootPadX, padBottom: springOvershootPadBottom)
            if panel.frame.width < padded.width - 0.5 || panel.frame.height < padded.height - 0.5
                || abs(panel.frame.midX - padded.midX) > 1.0 || abs(panel.frame.maxY - padded.maxY) > 1.0 {
                panel.setFrame(padded, display: true, animate: false)
            }

            motionState.expandedHeight = nextStageSize.height
            motionState.isTransitioning = true

            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                motionState.isContentExpanded = true
                motionState.stageSize = nextStageSize
            }

            expandTightenTask?.cancel()
            expandTightenTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 380_000_000)
                guard !Task.isCancelled, let self, let monitor = self.monitor, let motionState = self.motionState else { return }
                guard monitor.presentationMode == .expanded, !self.isDragging else { return }
                motionState.isTransitioning = false
                self.applyStrictPanelFrame()
            }
        } else if previousMode == .expanded && nextMode == .compact {
            // 收起 / 休息：绝不立刻裁切窗口！先穿透鼠标+保持大画布，内部液态弹簧回缩，0.32s 后再收紧
            expandTightenTask?.cancel()
            collapseTightenTask?.cancel()
            bannerTightenTask?.cancel()
            dragTightenTask?.cancel()

            isCollapsingAnimationActive = true
            lastCompactFrame = nextStrictFrame
            panel.ignoresMouseEvents = true
            motionState.isTransitioning = true

            withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                motionState.isContentExpanded = false
                motionState.stageSize = nextStageSize
            }

            collapseTightenTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 320_000_000)
                guard !Task.isCancelled, let self, let monitor = self.monitor, let panel = self.panel, let motionState = self.motionState else { return }
                self.isCollapsingAnimationActive = false
                guard monitor.presentationMode == .compact, !self.isDragging else { return }
                motionState.isTransitioning = false
                panel.ignoresMouseEvents = false
                let strict = self.computeTargetFrame(monitor: monitor)
                self.lastCompactFrame = strict
                panel.setFrame(strict, display: true, animate: false)
            }
        } else {
            // 始终处于 .compact：处理 activeUpdateBanner 出现/消失或计数变化造成的胶囊宽窄变化
            lastCompactFrame = nextStrictFrame
            if isCollapsingAnimationActive {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                    motionState.isContentExpanded = false
                    motionState.stageSize = nextStageSize
                }
                return
            }

            let isGrowing = nextStrictFrame.width > panel.frame.width + 0.5 || nextStrictFrame.height > panel.frame.height + 0.5
            let isShrinking = nextStrictFrame.width < panel.frame.width - 0.5

            if isGrowing {
                bannerTightenTask?.cancel()
                let padded = paddedRect(around: nextStrictFrame, padX: springOvershootPadX, padBottom: 6)
                panel.setFrame(padded, display: true, animate: false)

                withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                    motionState.isContentExpanded = false
                    motionState.stageSize = nextStageSize
                }

                bannerTightenTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 340_000_000)
                    guard !Task.isCancelled, let self, let monitor = self.monitor, !self.isDragging else { return }
                    guard monitor.presentationMode == .compact else { return }
                    self.applyStrictPanelFrame()
                }
            } else if isShrinking {
                bannerTightenTask?.cancel()
                // 变窄时先保持现有画布让内部胶囊弹簧平滑回缩，再延迟收紧
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                    motionState.isContentExpanded = false
                    motionState.stageSize = nextStageSize
                }

                bannerTightenTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 320_000_000)
                    guard !Task.isCancelled, let self, let monitor = self.monitor, !self.isDragging else { return }
                    guard monitor.presentationMode == .compact else { return }
                    self.applyStrictPanelFrame()
                }
            } else {
                motionState.isContentExpanded = false
                if abs(motionState.stageSize.width - nextStageSize.width) > 0.5
                    || abs(motionState.stageSize.height - nextStageSize.height) > 0.5 {
                    motionState.stageSize = nextStageSize
                }
                applyStrictPanelFrame()
            }
        }
    }

    private func activeScreens() -> [NSScreen] {
        if cachedScreens.isEmpty {
            cachedScreens = NSScreen.screens
        }
        return cachedScreens
    }

    private func preferredDefaultScreen() -> NSScreen {
        let screens = activeScreens()
        return screens.first(where: { $0.frame.origin == .zero })
            ?? NSScreen.main
            ?? screens[0]
    }

    private func screenContaining(point: NSPoint) -> NSScreen? {
        let screens = activeScreens()
        if let hit = screens.first(where: { $0.frame.contains(point) }) {
            return hit
        }
        return screens.min {
            hypot($0.frame.midX - point.x, $0.frame.midY - point.y)
                < hypot($1.frame.midX - point.x, $1.frame.midY - point.y)
        }
    }

    // MARK: - 闭区间顶边包容几何 Hover 引擎（事件驱动 + 按需可取消定时器，零常驻轮询开销）

    /// 闭区间命中判定：特别针对 `y == screen.frame.maxY`（鼠标推到屏幕最顶沿）做包容处理
    private func isPointInRectInclusive(
        _ pt: NSPoint,
        _ rect: NSRect,
        padX: CGFloat = 1.5,
        padBottom: CGFloat = 1.5,
        padTop: CGFloat = 5.0
    ) -> Bool {
        pt.x >= rect.minX - padX
            && pt.x <= rect.maxX + padX
            && pt.y >= rect.minY - padBottom
            && pt.y <= rect.maxY + padTop
    }

    private func setupGlobalHoverAndClickMonitors() {
        // C7：只保留全局监视器（面板外）+ HostingView NSTrackingArea（面板内），彻底去除冗余 localMouseMoveMonitor
        globalMouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluateMouseHover()
            }
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let monitor = self.monitor else { return }
                guard monitor.presentationMode == .expanded, !monitor.isPinned else { return }
                if Date().timeIntervalSince(self.lastExpandedAt) < 0.25 { return }
                let mouse = NSEvent.mouseLocation
                let strictExpanded = self.computeTargetFrame(monitor: monitor)
                let safeZone = strictExpanded.union(self.lastCompactFrame)
                self.lastExpandedSafeZone = safeZone
                if !self.isPointInRectInclusive(mouse, safeZone, padX: 2, padBottom: 2, padTop: 5) {
                    monitor.collapse()
                }
            }
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshScreenGeometries()
                self?.applyStrictPanelFrame()
            }
        }
    }

    private func evaluateMouseHover() {
        guard let monitor, !isDragging else { return }
        let now = Date()
        if now.timeIntervalSince(lastDragEndedAt) < 0.45 { return }

        let mouse = NSEvent.mouseLocation

        if monitor.presentationMode == .compact {
            guard AppPreferences.shared.expandOnHover else { return }
            // 鼠标明显远离灵动岛顶沿时 1 行快速短路返回
            if mouse.y < lastCompactFrame.minY - 25 && enterHoverStart == nil {
                return
            }

            let rect = computeTargetFrame(monitor: monitor)
            lastCompactFrame = rect

            let inside = isPointInRectInclusive(mouse, rect, padX: 1.5, padBottom: 1.5, padTop: 5.0)
            if inside {
                exitHoverStart = nil
                hoverCollapseWorkItem?.cancel()
                hoverCollapseWorkItem = nil

                let atTopEdge = preferences.isFlushWithScreenTop && (mouse.y >= rect.maxY - 2.5)
                if atTopEdge {
                    enterHoverStart = nil
                    hoverExpandWorkItem?.cancel()
                    hoverExpandWorkItem = nil
                    lastExpandedAt = now
                    monitor.expand()
                    return
                }

                if enterHoverStart == nil {
                    enterHoverStart = now
                    hoverExpandWorkItem?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, let monitor = self.monitor, !self.isDragging else { return }
                            guard monitor.presentationMode == .compact, AppPreferences.shared.expandOnHover else { return }
                            guard Date().timeIntervalSince(self.lastDragEndedAt) >= 0.45 else { return }
                            let currentMouse = NSEvent.mouseLocation
                            let currentRect = self.computeTargetFrame(monitor: monitor)
                            self.lastCompactFrame = currentRect
                            if self.isPointInRectInclusive(currentMouse, currentRect, padX: 1.5, padBottom: 1.5, padTop: 5.0) {
                                self.enterHoverStart = nil
                                self.lastExpandedAt = Date()
                                monitor.expand()
                            }
                        }
                    }
                    hoverExpandWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)
                }
            } else {
                enterHoverStart = nil
                hoverExpandWorkItem?.cancel()
                hoverExpandWorkItem = nil
            }
        } else {
            if monitor.isPinned || monitor.showSettings {
                exitHoverStart = nil
                hoverCollapseWorkItem?.cancel()
                hoverCollapseWorkItem = nil
                return
            }
            // C7：展开态远离安全区短路 —— 已排定时收起且鼠标仍在安全区外时直接返回，避免每次 mouseMoved 重算屏幕几何
            if exitHoverStart != nil,
               !lastExpandedSafeZone.isEmpty,
               !isPointInRectInclusive(mouse, lastExpandedSafeZone, padX: 8.0, padBottom: 8.0, padTop: 10.0) {
                return
            }
            let strictExpanded = computeTargetFrame(monitor: monitor)
            let safeZone = strictExpanded.union(lastCompactFrame)
            lastExpandedSafeZone = safeZone
            let inside = isPointInRectInclusive(mouse, safeZone, padX: 8.0, padBottom: 8.0, padTop: 10.0)
            if inside {
                exitHoverStart = nil
                hoverCollapseWorkItem?.cancel()
                hoverCollapseWorkItem = nil
            } else {
                if exitHoverStart == nil {
                    exitHoverStart = now
                    hoverCollapseWorkItem?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, let monitor = self.monitor, !self.isDragging else { return }
                            guard monitor.presentationMode == .expanded, !monitor.isPinned, !monitor.showSettings else { return }
                            let currentMouse = NSEvent.mouseLocation
                            let currentSafe = self.computeTargetFrame(monitor: monitor).union(self.lastCompactFrame)
                            self.lastExpandedSafeZone = currentSafe
                            if !self.isPointInRectInclusive(currentMouse, currentSafe, padX: 8.0, padBottom: 8.0, padTop: 10.0) {
                                self.exitHoverStart = nil
                                monitor.collapse()
                            }
                        }
                    }
                    hoverCollapseWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20, execute: work)
                }
            }
        }
    }

    // MARK: - 右侧标准 22pt 原生状态栏图标（C8：NSMenuDelegate.menuNeedsUpdate 懒构建）

    private func setupStandardStatusMenuItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            let img = NSImage(systemSymbolName: "capsule.tophalf.filled", accessibilityDescription: "Session 灵动岛")
            img?.isTemplate = true
            button.image = img
        }
        let menu = NSMenu()
        menu.delegate = self
        statusMenu = menu
        item.menu = menu
        updateStatusItemIcon()
    }

    private func updateStatusItemIcon() {
        guard let button = statusItem?.button, let monitor else { return }
        let running = monitor.runningCount + monitor.waitingInputCount
        let unread = monitor.unreadCount
        let nextTitle = (running + unread > 0) ? " \(running)/\(unread)" : ""
        if nextTitle != lastStatusTitle {
            lastStatusTitle = nextTitle
            button.title = nextTitle
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu, let monitor else { return }
        menu.removeAllItems()

        let toggleItem = NSMenuItem(
            title: monitor.presentationMode == .expanded ? "收起灵动岛" : "展开灵动岛",
            action: #selector(onMenuToggle),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        let runningCount = monitor.runningItems.count
        let jumpItem = NSMenuItem(
            title: runningCount > 0 ? "一键跳进行中 (\(runningCount))" : "暂无进行中 Session",
            action: #selector(onMenuJumpRunning),
            keyEquivalent: ""
        )
        jumpItem.target = self
        jumpItem.isEnabled = runningCount > 0
        menu.addItem(jumpItem)

        menu.addItem(NSMenuItem.separator())

        let screenSubmenu = NSMenu()
        for (idx, screen) in activeScreens().enumerated() {
            let label = "移至屏幕 \(idx + 1)：\(screen.localizedName)"
            let sItem = NSMenuItem(title: label, action: #selector(onMenuMoveToScreen(_:)), keyEquivalent: "")
            sItem.representedObject = idx
            sItem.target = self
            screenSubmenu.addItem(sItem)
        }
        let moveRoot = NSMenuItem(title: "移动灵动岛到指定屏幕", action: nil, keyEquivalent: "")
        moveRoot.submenu = screenSubmenu
        menu.addItem(moveRoot)

        let refreshItem = NSMenuItem(title: "立即刷新状态", action: #selector(onMenuRefresh), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let settingsItem = NSMenuItem(title: "打开设置…", action: #selector(onMenuSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出 Session 灵动岛", action: #selector(onMenuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func onMenuToggle() {
        if monitor?.presentationMode == .expanded {
            monitor?.collapse(force: true)
        } else {
            lastExpandedAt = Date()
            monitor?.expand()
        }
    }

    @objc private func onMenuJumpRunning() {
        monitor?.jumpToNextRunningSession()
    }

    @objc private func onMenuMoveToScreen(_ sender: NSMenuItem) {
        let screens = activeScreens()
        guard let idx = sender.representedObject as? Int,
              idx >= 0, idx < screens.count else { return }
        moveToScreen(screens[idx])
    }

    @objc private func onMenuRefresh() {
        monitor?.refreshNow()
    }

    @objc private func onMenuSettings() {
        lastExpandedAt = Date()
        monitor?.showSettings = true
        monitor?.expand()
    }

    @objc private func onMenuQuit() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - 状态监听

    private func observeStateChanges(monitor: SessionMonitor) {
        monitor.$presentationMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                guard let self else { return }
                let prev = self.lastPresentationMode
                self.lastPresentationMode = mode
                if mode == .expanded {
                    self.lastExpandedAt = Date()
                }
                self.syncStageAndPanel(previousMode: prev)
            }
            .store(in: &cancellables)

        monitor.$showSettings
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.syncStageAndPanel(previousMode: self.lastPresentationMode)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest(monitor.$activeUpdateBanner, monitor.$items)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in
                guard let self else { return }
                self.syncStageAndPanel(previousMode: self.lastPresentationMode)
                self.updateStatusItemIcon()
            }
            .store(in: &cancellables)
    }
}
