import AppKit
import SwiftUI

/// 统一液态灵动岛根视图：OLED 纯黑仪器外壳，配合 `IslandMotionState` 实现
/// 贴顶水滴 <-> 自由圆角矩形连续变形与紧凑 <-> 展开克制过渡。
/// 仅订阅 `motionState` 与轻量 `summary`，避免 `lastUpdated` 等变化引发外壳重算。
struct IslandRootView: View {
    let monitor: SessionMonitor
    @ObservedObject var motionState: IslandMotionState
    @ObservedObject var summary: IslandSummaryState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isExpanded = motionState.isContentExpanded
        let dock = min(max(motionState.dockProgress, 0), 1)

        let topFlareRadius: CGFloat = isExpanded ? 11 : 7
        let detachedCornerRadius: CGFloat = isExpanded ? 16 : 11
        let bottomCornerRadius: CGFloat = isExpanded
            ? (16 + 2 * dock)
            : (11 + 3 * dock)

        let islandShape = LiquidIslandShape(
            dockProgress: dock,
            topFlareRadius: topFlareRadius,
            detachedCornerRadius: detachedCornerRadius,
            bottomCornerRadius: bottomCornerRadius
        )

        islandShape
            .fill(NDColor.black)
            .frame(width: motionState.stageSize.width, height: motionState.stageSize.height)
            .overlay(alignment: .top) {
                if !isExpanded || motionState.isTransitioning {
                    CompactNotchContentView(summary: summary, dockProgress: dock)
                        .frame(
                            width: motionState.stageSize.width,
                            height: min(32, motionState.stageSize.height)
                        )
                        .opacity(isExpanded ? 0.0 : 1.0)
                        .scaleEffect(isExpanded && !reduceMotion ? 0.95 : 1.0, anchor: .top)
                        .allowsHitTesting(!isExpanded)
                }
            }
            .overlay(alignment: .top) {
                if isExpanded || motionState.isTransitioning {
                    ExpandedIslandContentView(
                        monitor: monitor,
                        dockProgress: dock,
                        isActive: isExpanded
                    )
                    .frame(width: 424, height: motionState.expandedHeight, alignment: .top)
                    .opacity(isExpanded ? 1.0 : 0.0)
                    .scaleEffect(isExpanded || reduceMotion ? 1.0 : 0.95, anchor: .top)
                    .allowsHitTesting(isExpanded)
                }
            }
            .clipShape(islandShape)
            .overlay(
                islandShape.strokeBorder(borderColor(isExpanded: isExpanded), lineWidth: 0.75)
            )
            .scaleEffect(motionState.squishScale, anchor: .top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func borderColor(isExpanded: Bool) -> Color {
        if !isExpanded, let banner = summary.activeUpdateBanner {
            return banner.item.phase.badgeColor.opacity(0.75)
        }
        if motionState.isDragging {
            return NDColor.borderVisible
        }
        return Color(hex: 0x2A2A2A)
    }
}

/// 1. 紧凑态灵动岛内容（仪器微型状态条，仅订阅轻量 `IslandSummaryState`）
struct CompactNotchContentView: View {
    @ObservedObject var summary: IslandSummaryState
    let dockProgress: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let running = summary.runningCount
        let waiting = summary.waitingInputCount
        let pending = waiting + summary.unreadCount

        HStack(spacing: 6) {
            if let banner = summary.activeUpdateBanner {
                ProviderAppIconView(provider: banner.item.provider, size: 15)

                Text(banner.item.title)
                    .font(NDFont.sans(11, weight: .medium))
                    .foregroundStyle(NDColor.textDisplay)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text("/")
                    .font(NDFont.mono(9.5))
                    .foregroundStyle(NDColor.textDisabled)

                Text(banner.statusSummary)
                    .font(NDFont.mono(10, weight: .medium))
                    .foregroundStyle(banner.item.phase.badgeColor)
                    .lineLimit(1)
                    .fixedSize()
            } else {
                compactStatusIndicator(running: running, waiting: waiting, pending: pending)
                compactStatusLabel(running: running, waiting: waiting, pending: pending)
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(NDColor.textDisabled)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 11 + 3 * dockProgress)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(NDMotion.standard(reduced: reduceMotion), value: summary.activeUpdateBanner)
    }

    @ViewBuilder
    private func compactStatusIndicator(running: Int, waiting: Int, pending: Int) -> some View {
        if waiting > 0 {
            PulseDotView(color: NDColor.accent, isPulsing: true, size: 5.5)
        } else if running > 0 {
            PulseDotView(color: NDColor.success, isPulsing: true, size: 5.5)
        } else if pending > 0 {
            Circle()
                .fill(NDColor.interactive)
                .frame(width: 6, height: 6)
                .frame(width: 11, height: 11)
        } else {
            Circle()
                .fill(NDColor.textDisabled)
                .frame(width: 5, height: 5)
                .frame(width: 10, height: 10)
        }
    }

    @ViewBuilder
    private func compactStatusLabel(running: Int, waiting: Int, pending: Int) -> some View {
        if running > 0 && pending > 0 {
            HStack(spacing: 4) {
                HStack(spacing: 2.5) {
                    Text("\(running)")
                        .font(NDFont.mono(11, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(NDColor.textDisplay)
                        .contentTransition(.numericText())
                    Text("进行")
                        .font(NDFont.sans(10.5, weight: .regular))
                        .foregroundStyle(NDColor.textSecondary)
                }
                Text("·")
                    .font(NDFont.mono(10))
                    .foregroundStyle(NDColor.textDisabled)
                HStack(spacing: 2.5) {
                    Text("\(pending)")
                        .font(NDFont.mono(11, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(waiting > 0 ? NDColor.accent : NDColor.interactive)
                        .contentTransition(.numericText())
                    Text("待处理")
                        .font(NDFont.sans(10.5, weight: .regular))
                        .foregroundStyle(NDColor.textSecondary)
                }
            }
            .fixedSize()
        } else if running > 0 {
            HStack(spacing: 3) {
                Text("\(running)")
                    .font(NDFont.mono(11, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(NDColor.textDisplay)
                    .contentTransition(.numericText())
                Text("进行中")
                    .font(NDFont.sans(10.5, weight: .regular))
                    .foregroundStyle(NDColor.textPrimary)
            }
            .fixedSize()
        } else if pending > 0 {
            HStack(spacing: 3) {
                Text("\(pending)")
                    .font(NDFont.mono(11, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(waiting > 0 ? NDColor.accent : NDColor.interactive)
                    .contentTransition(.numericText())
                Text("待处理")
                    .font(NDFont.sans(10.5, weight: .regular))
                    .foregroundStyle(NDColor.textPrimary)
            }
            .fixedSize()
        } else {
            Text("IDLE")
                .font(NDFont.mono(10, weight: .medium))
                .tracking(1.0)
                .foregroundStyle(NDColor.textSecondary)
                .fixedSize()
        }
    }
}

/// 2. 展开态灵动岛控制面板内容（Nothing 工业仪器三层架构）
struct ExpandedIslandContentView: View {
    @ObservedObject var monitor: SessionMonitor
    let dockProgress: CGFloat
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var wallInset: CGFloat { 11 * dockProgress }
    private var innerInset: CGFloat { 16 }
    private var contentInset: CGFloat { wallInset + innerInset }

    var body: some View {
        Group {
            if monitor.showSettings {
                SettingsPopoverView(dockProgress: dockProgress) {
                    monitor.showSettings = false
                }
            } else {
                VStack(spacing: 0) {
                    headerBar
                        .padding(.leading, contentInset - 1)
                        .padding(.trailing, contentInset)
                        .padding(.top, 12)
                        .padding(.bottom, 10)
                        .background(
                            NDDotMatrixOverlay(spacing: 12, dotRadius: 0.55, color: NDColor.borderVisible.opacity(0.32))
                                .padding(.horizontal, wallInset)
                        )

                    if monitor.axPermissionHintVisible && !monitor.isAXTrusted {
                        axPermissionBanner
                            .padding(.horizontal, contentInset)
                            .padding(.bottom, 8)
                    }

                    VStack(spacing: 7) {
                        statusFilterBar
                            .padding(.horizontal, contentInset)
                        providerFilterBar
                    }
                    .padding(.bottom, 9)

                    NDHairline(color: NDColor.border)
                        .padding(.horizontal, contentInset)

                    sessionListArea

                    NDHairline(color: NDColor.border)
                        .padding(.horizontal, contentInset)

                    footerBar
                        .padding(.leading, contentInset + 2)
                        .padding(.trailing, contentInset)
                        .padding(.top, 8)
                        .padding(.bottom, 10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Primary Header

    private var headerBar: some View {
        let waitingCount = monitor.waitingInputCount
        let hasActive = (monitor.runningCount + waitingCount) > 0

        return HStack(spacing: 6) {
            HStack(spacing: 6) {
                PulseDotView(
                    color: waitingCount > 0 ? NDColor.accent : (hasActive ? NDColor.success : NDColor.textDisabled),
                    isPulsing: isActive && hasActive,
                    size: 5.5
                )
                VStack(alignment: .leading, spacing: 0.5) {
                    HStack(spacing: 5) {
                        Text("SESSION")
                            .font(NDFont.mono(11.5, weight: .bold))
                            .tracking(1.1)
                            .foregroundStyle(NDColor.textDisplay)
                        Text("ISLAND")
                            .font(NDFont.mono(10, weight: .regular))
                            .tracking(0.9)
                            .foregroundStyle(NDColor.textDisabled)
                    }
                }
            }

            Spacer(minLength: 6)

            // 切屏瞬移菜单
            Menu {
                ForEach(Array(NSScreen.screens.enumerated()), id: \.offset) { idx, screen in
                    Button("移到屏幕 \(idx + 1)：\(screen.localizedName)") {
                        IslandWindowController.shared.moveToScreen(screen)
                    }
                }
            } label: {
                Image(systemName: "display.2")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(NDColor.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(NDColor.surface))
                    .overlay(Circle().strokeBorder(NDColor.border, lineWidth: 0.75))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("把灵动岛移动到其他显示器")
            .accessibilityLabel("移动灵动岛到其他显示器")

            // 钉住
            NDIconButton(
                systemName: monitor.isPinned ? "pin.fill" : "pin",
                accessibilityLabel: monitor.isPinned ? "取消固定展开" : "固定展开",
                helpText: monitor.isPinned ? "取消固定" : "固定展开",
                activeTint: NDColor.warning,
                isActive: monitor.isPinned
            ) {
                monitor.isPinned.toggle()
            }

            // 设置
            NDIconButton(
                systemName: "gearshape",
                accessibilityLabel: "打开设置",
                helpText: "设置"
            ) {
                monitor.showSettings = true
            }
        }
    }

    // MARK: - Accessibility Banner (Nothing Inline Border Alert, No Filled Orange Box)

    private var axPermissionBanner: some View {
        HStack(spacing: 6) {
            Text("[AX]")
                .font(NDFont.mono(9.5, weight: .bold))
                .foregroundStyle(NDColor.accent)
            Text("需开启辅助功能以精确跳转单条会话")
                .font(NDFont.sans(10.5, weight: .regular))
                .foregroundStyle(NDColor.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button("定位") {
                SessionNavigator.shared.revealAppForDragIntoAccessibility()
            }
            .font(NDFont.mono(9.5, weight: .medium))
            .foregroundStyle(NDColor.textPrimary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(NDColor.surfaceRaised))
            .overlay(Capsule().strokeBorder(NDColor.borderVisible, lineWidth: 0.75))
            .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))

            Button("授权") {
                SessionNavigator.shared.triggerSystemAccessibilityPrompt()
            }
            .font(NDFont.mono(9.5, weight: .bold))
            .foregroundStyle(NDColor.black)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(NDColor.textDisplay))
            .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))

            Button {
                monitor.setAXPermissionHint(false)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(NDColor.textDisabled)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("关闭提示")
            .accessibilityLabel("关闭辅助功能提示")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(NDColor.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(NDColor.accent.opacity(0.65), lineWidth: 0.85)
        )
    }

    // MARK: - Secondary Filters (Nothing Segmented Control + Technical Chips)

    private var statusFilterBar: some View {
        HStack(spacing: 2) {
            ForEach(StatusFilter.allCases) { filter in
                let selected = monitor.statusFilter == filter
                let cnt = monitor.count(for: filter)
                let countColor: Color = {
                    if selected { return NDColor.black.opacity(0.75) }
                    if cnt == 0 { return NDColor.textDisabled }
                    switch filter {
                    case .running: return NDColor.success
                    case .waitingInput: return monitor.waitingInputCount > 0 ? NDColor.accent : NDColor.interactive
                    case .allAttention, .recent: return NDColor.textSecondary
                    }
                }()

                Button {
                    if reduceMotion {
                        monitor.statusFilter = filter
                    } else {
                        withAnimation(.easeOut(duration: 0.14)) {
                            monitor.statusFilter = filter
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(filter.title)
                            .font(NDFont.sans(10.5, weight: .medium))
                            .lineLimit(1)
                            .fixedSize()
                        Text("\(cnt)")
                            .font(NDFont.mono(9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(countColor)
                    }
                    .foregroundStyle(selected ? NDColor.black : NDColor.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(selected ? NDColor.textDisplay : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(NDTactileButtonStyle(pressScale: 0.98))
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(NDColor.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(NDColor.borderVisible, lineWidth: 0.75)
        )
    }

    private var providerFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                providerChip(provider: nil, label: "ALL", count: monitor.count(for: nil))
                ForEach(monitor.availableProviders) { provider in
                    providerChip(
                        provider: provider,
                        label: provider.shortName,
                        count: monitor.count(for: provider)
                    )
                }
            }
            .padding(.vertical, 0.5)
        }
        .defaultScrollAnchor(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, contentInset + 2)
        .padding(.trailing, contentInset)
    }

    private func providerChip(provider: SessionProviderKind?, label: String, count: Int) -> some View {
        let selected = monitor.providerFilter == provider
        return Button {
            if reduceMotion {
                monitor.providerFilter = provider
            } else {
                withAnimation(.easeOut(duration: 0.14)) {
                    monitor.providerFilter = provider
                }
            }
        } label: {
            HStack(spacing: 3) {
                if let provider {
                    ProviderAppIconView(provider: provider, size: 11)
                        .opacity(selected ? 1.0 : 0.82)
                }
                Text(label)
                    .font(provider == nil ? NDFont.mono(9.5, weight: .medium) : NDFont.sans(9.5, weight: .medium))
                    .tracking(provider == nil ? 0.4 : 0)
                    .lineLimit(1)
                    .fixedSize()
                if count > 0 {
                    Text("\(count)")
                        .font(NDFont.mono(8.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(selected ? NDColor.textDisplay : NDColor.textDisabled)
                }
            }
            .foregroundStyle(selected ? NDColor.textDisplay : NDColor.textSecondary)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(selected ? NDColor.surfaceRaised : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(selected ? NDColor.textDisplay : NDColor.border, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))
        .fixedSize(horizontal: true, vertical: false)
        .help(provider?.displayName ?? "全部平台")
        .contextMenu {
            if let provider {
                Button("打开 \(provider.displayName) 筛选页") {
                    monitor.openFilterPage(for: provider)
                }
            }
        }
    }

    // MARK: - Session List Area

    private var sessionListArea: some View {
        let nodes = monitor.filteredTreeNodes
        let isRecentTab = (monitor.statusFilter == .recent)
        let globalActiveCount = monitor.runningItems.count

        return Group {
            if nodes.isEmpty {
                ZStack {
                    NDDotMatrixOverlay(spacing: 14, dotRadius: 0.6, color: NDColor.borderVisible.opacity(0.28))

                    VStack(spacing: 10) {
                        Spacer()
                        Text(isRecentTab ? "[ NO RECENT ]" : "[ ALL CLEAR ]")
                            .font(NDFont.mono(11, weight: .medium))
                            .tracking(1.4)
                            .foregroundStyle(isRecentTab ? NDColor.textDisabled : NDColor.success)

                        Text(emptyStateTitle(isRecentTab: isRecentTab, globalActiveCount: globalActiveCount))
                            .font(NDFont.sans(11.5, weight: .regular))
                            .foregroundStyle(NDColor.textSecondary)

                        if !isRecentTab && globalActiveCount > 0 {
                            Button {
                                if reduceMotion {
                                    monitor.statusFilter = .allAttention
                                    monitor.providerFilter = nil
                                } else {
                                    withAnimation(.easeOut(duration: 0.14)) {
                                        monitor.statusFilter = .allAttention
                                        monitor.providerFilter = nil
                                    }
                                }
                            } label: {
                                Text("查看进行中 (\(globalActiveCount))")
                                    .font(NDFont.mono(10, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(NDColor.textDisplay)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(NDColor.surface))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(NDColor.borderVisible, lineWidth: 0.75))
                            }
                            .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))
                            .padding(.top, 2)
                        } else if !isRecentTab {
                            Button {
                                monitor.statusFilter = .recent
                                monitor.refreshNow()
                            } label: {
                                Text("查看最近会话")
                                    .font(NDFont.mono(10, weight: .medium))
                                    .foregroundStyle(NDColor.interactive)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(NDColor.surface))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(NDColor.borderVisible, lineWidth: 0.75))
                            }
                            .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))
                            .padding(.top, 2)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            Color.clear
                                .frame(height: 0)
                                .id("session-list-top")

                            ForEach(Array(nodes.enumerated()), id: \.element.id) { idx, node in
                                if idx > 0 && node.depth == 0 {
                                    NDHairline(color: NDColor.border)
                                        .padding(.horizontal, contentInset)
                                }
                                SessionRowView(
                                    item: node.item,
                                    showLastUsedTime: isRecentTab,
                                    depth: node.depth,
                                    isLastChild: node.isLastChild,
                                    childCount: node.childCount,
                                    activeChildCount: node.activeChildCount,
                                    isCollapsed: node.isCollapsed,
                                    isContextParent: node.isContextParent,
                                    wallInset: wallInset,
                                    innerInset: innerInset,
                                    onToggleCollapse: node.childCount > 0
                                        ? { monitor.toggleParentExpanded(node.item.key) }
                                        : nil,
                                    onOpenSession: { monitor.openSession(node.item) }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onChange(of: monitor.scrollToTopToken) { _, _ in
                        if reduceMotion {
                            proxy.scrollTo("session-list-top", anchor: .top)
                        } else {
                            withAnimation(.easeOut(duration: 0.14)) {
                                proxy.scrollTo("session-list-top", anchor: .top)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyStateTitle(isRecentTab: Bool, globalActiveCount: Int) -> String {
        if isRecentTab {
            return "当前筛选条件下暂无最近使用的会话"
        }
        if let provider = monitor.providerFilter {
            switch monitor.statusFilter {
            case .running:
                return "\(provider.displayName) 当前没有进行中的会话"
            case .waitingInput:
                return "\(provider.displayName) 当前没有待处理的会话"
            case .allAttention, .recent:
                return "\(provider.displayName) 当前没有进行中或待处理的会话"
            }
        }
        switch monitor.statusFilter {
        case .running:
            return "当前没有进行中的会话"
        case .waitingInput:
            return globalActiveCount > 0 ? "当前没有待处理的会话" : "当前没有进行中或待处理的会话"
        case .allAttention, .recent:
            return "当前没有进行中或待处理的会话"
        }
    }

    // MARK: - Tertiary Footer

    private var footerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Text("SYNC")
                    .font(NDFont.mono(9, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(NDColor.textDisabled)
                Text("·")
                    .font(NDFont.mono(9))
                    .foregroundStyle(NDColor.borderVisible)
                Text(formattedTime(monitor.lastUpdated))
                    .font(NDFont.mono(9.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(NDColor.textSecondary)
            }

            Spacer()

            let unreadCount = monitor.filteredUnreadCount
            if unreadCount > 0 && monitor.statusFilter != .recent {
                Button {
                    if reduceMotion {
                        monitor.markFilteredUnreadAsRead()
                    } else {
                        withAnimation(.easeOut(duration: 0.16)) {
                            monitor.markFilteredUnreadAsRead()
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text("一键已读 \(unreadCount)")
                            .font(NDFont.mono(9.5, weight: .medium))
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(NDColor.interactive)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(NDColor.surface))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(NDColor.interactive.opacity(0.45), lineWidth: 0.75)
                    )
                }
                .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))
                .help("将当前筛选出的 \(unreadCount) 条未读标为已读（进行中与待输入会话始终保留显示）")
                .accessibilityLabel("一键将 \(unreadCount) 条未读标为已读")
            }

            Button {
                monitor.refreshNow()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(NDColor.textSecondary)
                    .frame(width: 22, height: 22, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NDTactileButtonStyle(pressScale: 0.92))
            .help("立即刷新")
            .accessibilityLabel("立即刷新会话列表")
        }
    }

    private static let footerTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func formattedTime(_ date: Date) -> String {
        Self.footerTimeFormatter.string(from: date)
    }
}
