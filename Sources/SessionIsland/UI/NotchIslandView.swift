import AppKit
import SwiftUI

/// 统一液态灵动岛根视图：单一液态黑盒外壳，配合 `IslandMotionState` 实现
/// 贴顶水滴 <-> 自由圆角矩形连续变形、顶部吸合果冻拍击，以及紧凑 <-> 展开高帧率液态过渡
/// C8：根视图仅订阅 `motionState` 与轻量 `summary`，不再订阅整个 `SessionMonitor`（`lastUpdated` 等变化零重算外壳）
struct IslandRootView: View {
    let monitor: SessionMonitor
    @ObservedObject var motionState: IslandMotionState
    @ObservedObject var summary: IslandSummaryState

    var body: some View {
        let isExpanded = motionState.isContentExpanded
        let dock = min(max(motionState.dockProgress, 0), 1)

        let topFlareRadius: CGFloat = isExpanded ? 11 : 7
        let detachedCornerRadius: CGFloat = isExpanded ? 20 : 11
        let bottomCornerRadius: CGFloat = isExpanded
            ? (20 + 2 * dock)
            : (11 + 3 * dock)

        let islandShape = LiquidIslandShape(
            dockProgress: dock,
            topFlareRadius: topFlareRadius,
            detachedCornerRadius: detachedCornerRadius,
            bottomCornerRadius: bottomCornerRadius
        )

        let fillColor = isExpanded
            ? Color(red: 0.055, green: 0.06, blue: 0.075).opacity(0.97)
            : Color.black.opacity(0.96)

        islandShape
            .fill(fillColor)
            .frame(width: motionState.stageSize.width, height: motionState.stageSize.height)
            .overlay(alignment: .top) {
                if !isExpanded || motionState.isTransitioning {
                    CompactNotchContentView(summary: summary, dockProgress: dock)
                        .frame(
                            width: motionState.stageSize.width,
                            height: min(32, motionState.stageSize.height)
                        )
                        .opacity(isExpanded ? 0.0 : 1.0)
                        .scaleEffect(isExpanded ? 0.90 : 1.0, anchor: .top)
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
                    .frame(width: 412, height: motionState.expandedHeight, alignment: .top)
                    .opacity(isExpanded ? 1.0 : 0.0)
                    .scaleEffect(isExpanded ? 1.0 : 0.92, anchor: .top)
                    .allowsHitTesting(isExpanded)
                }
            }
            .clipShape(islandShape)
            .overlay(
                islandShape.strokeBorder(borderColor(isExpanded: isExpanded), lineWidth: 0.85)
            )
            .scaleEffect(motionState.squishScale, anchor: .top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func borderColor(isExpanded: Bool) -> Color {
        if !isExpanded, let banner = summary.activeUpdateBanner {
            return banner.item.provider.accentColor.opacity(0.55)
        }
        if motionState.isDragging {
            return Color.white.opacity(0.22)
        }
        return Color.white.opacity(0.16)
    }
}

/// 1. 紧凑态灵动岛内容（仅订阅轻量 `IslandSummaryState`，避免列表/时间更新引发紧凑态重建）
struct CompactNotchContentView: View {
    @ObservedObject var summary: IslandSummaryState
    let dockProgress: CGFloat

    var body: some View {
        let running = summary.runningCount
        let pending = summary.waitingInputCount + summary.unreadCount
        let hasRunningOrWaiting = (running + summary.waitingInputCount) > 0

        HStack(spacing: 6) {
            if let banner = summary.activeUpdateBanner {
                ProviderAppIconView(provider: banner.item.provider, size: 17)

                Text(banner.item.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text("·")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.4))

                Text(banner.statusSummary)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(banner.item.phase.badgeColor)
                    .lineLimit(1)
                    .fixedSize()
            } else {
                if summary.waitingInputCount > 0 {
                    PulseDotView(color: SessionPhase.waitingInput.badgeColor, isPulsing: true, size: 6)
                } else if running > 0 {
                    PulseDotView(color: SessionPhase.running.badgeColor, isPulsing: true, size: 6)
                } else if pending > 0 {
                    Circle()
                        .fill(SessionPhase.completedUnread.badgeColor)
                        .frame(width: 6.5, height: 6.5)
                        .frame(width: 13, height: 13)
                } else {
                    Circle()
                        .fill(Color.white.opacity(0.32))
                        .frame(width: 5.5, height: 5.5)
                        .frame(width: 11, height: 11)
                }

                if running > 0 && pending > 0 {
                    Text("\(running)进行 · \(pending)待处理")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.numericText())
                        .fixedSize()
                } else if running > 0 {
                    Text("\(running) 进行中")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.numericText())
                        .fixedSize()
                } else if pending > 0 {
                    Text("\(pending) 待处理")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 0.56, green: 0.82, blue: 1.0))
                        .contentTransition(.numericText())
                        .fixedSize()
                } else {
                    Text("Session 空闲")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .fixedSize()
                }
            }

            Spacer(minLength: 2)

            if hasRunningOrWaiting {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color(red: 0.25, green: 0.88, blue: 0.60))
                    .frame(width: 22, height: 20)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color(red: 0.22, green: 0.83, blue: 0.55).opacity(0.18))
                    )
            } else {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(.horizontal, 11 + 3 * dockProgress)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: summary.activeUpdateBanner)
    }
}

/// 2. 展开态灵动岛控制面板内容
struct ExpandedIslandContentView: View {
    @ObservedObject var monitor: SessionMonitor
    let dockProgress: CGFloat
    let isActive: Bool

    var body: some View {
        Group {
            if monitor.showSettings {
                SettingsPopoverView {
                    monitor.showSettings = false
                }
            } else {
                VStack(spacing: 9) {
                    headerBar
                    if monitor.axPermissionHintVisible && !monitor.isAXTrusted {
                        axPermissionBanner
                    }
                    statusFilterBar
                    providerFilterBar
                    sessionListArea
                    footerBar
                }
                .padding(.horizontal, 14 + 4 * dockProgress)
                .padding(.top, 11)
                .padding(.bottom, 11)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                PulseDotView(
                    color: (monitor.runningCount + monitor.waitingInputCount) > 0
                        ? SessionPhase.running.badgeColor
                        : Color(red: 0.35, green: 0.68, blue: 1.0),
                    isPulsing: isActive && (monitor.runningCount + monitor.waitingInputCount) > 0,
                    size: 5.5
                )
                Text("Session 灵动岛")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.white)
                Text("按住可拖动")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.32))
            }

            Spacer()

            // 一键跳转进行中
            let runningTotal = monitor.runningItems.count
            Button {
                monitor.jumpToNextRunningSession()
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9.5, weight: .bold))
                    Text(runningTotal > 0 ? "跳进行中(\(runningTotal))" : "暂无进行中")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(runningTotal > 0 ? .black : .white.opacity(0.45))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(runningTotal > 0
                              ? Color(red: 0.28, green: 0.88, blue: 0.62)
                              : Color.white.opacity(0.08))
                )
            }
            .buttonStyle(.plain)
            .disabled(runningTotal == 0)
            .help("直接跳转到进行中的 Session（连点轮询）")

            // 切屏瞬移菜单
            Menu {
                ForEach(Array(NSScreen.screens.enumerated()), id: \.offset) { idx, screen in
                    Button("移到屏幕 \(idx + 1)：\(screen.localizedName)") {
                        IslandWindowController.shared.moveToScreen(screen)
                    }
                }
            } label: {
                Image(systemName: "display.2")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.78))
                    .frame(width: 23, height: 23)
                    .background(Circle().fill(Color.white.opacity(0.09)))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("把灵动岛移动到其他显示器")

            // 钉住
            Button {
                monitor.isPinned.toggle()
            } label: {
                Image(systemName: monitor.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
                    .foregroundStyle(monitor.isPinned ? .orange : .white.opacity(0.75))
                    .frame(width: 23, height: 23)
                    .background(Circle().fill(Color.white.opacity(0.09)))
            }
            .buttonStyle(.plain)
            .help(monitor.isPinned ? "取消固定" : "固定展开")

            // 设置
            Button {
                monitor.showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 23, height: 23)
                    .background(Circle().fill(Color.white.opacity(0.09)))
            }
            .buttonStyle(.plain)
            .help("设置")
        }
    }

    private var axPermissionBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
            Text("点『加入辅助功能』并在系统小窗点打开设置，或点『定位拖入』")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.84))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button("定位拖入") {
                SessionNavigator.shared.revealAppForDragIntoAccessibility()
            }
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color.white.opacity(0.16)))
            .buttonStyle(.plain)

            Button("加入辅助功能") {
                SessionNavigator.shared.triggerSystemAccessibilityPrompt()
            }
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color.orange))
            .buttonStyle(.plain)

            Button {
                monitor.setAXPermissionHint(false)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(3)
            }
            .buttonStyle(.plain)
            .help("关闭提示")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.14))
        )
    }

    private var statusFilterBar: some View {
        HStack(spacing: 6) {
            ForEach(StatusFilter.allCases) { filter in
                let selected = monitor.statusFilter == filter
                let cnt = monitor.count(for: filter)
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        monitor.statusFilter = filter
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(filter.title)
                            .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                            .fixedSize()
                        Text("\(cnt)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(selected ? Color.black.opacity(0.22) : Color.white.opacity(0.12))
                            )
                    }
                    .foregroundStyle(selected ? .black : .white.opacity(0.80))
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(selected ? Color.white : Color.white.opacity(0.08))
                    )
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }

    private var providerFilterBar: some View {
        HStack(spacing: 5) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    providerPill(provider: nil, label: "全平台", count: monitor.count(for: nil))
                    ForEach(monitor.availableProviders) { provider in
                        providerPill(
                            provider: provider,
                            label: provider.displayName,
                            count: monitor.count(for: provider)
                        )
                    }
                }
            }

            if let activeProvider = monitor.providerFilter {
                Button {
                    monitor.openFilterPage(for: activeProvider)
                } label: {
                    HStack(spacing: 3) {
                        Text("筛选页")
                            .font(.system(size: 10, weight: .semibold))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    .foregroundStyle(activeProvider.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(activeProvider.accentColor.opacity(0.16))
                    )
                }
                .buttonStyle(.plain)
            } else {
                Menu {
                    ForEach(monitor.availableProviders) { p in
                        Button("打开 \(p.displayName) 筛选页") {
                            monitor.openFilterPage(for: p)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text("筛选页")
                            .font(.system(size: 10, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(.white.opacity(0.78))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.10))
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    private func providerPill(provider: SessionProviderKind?, label: String, count: Int) -> some View {
        let selected = monitor.providerFilter == provider
        let tint = provider?.accentColor ?? .white
        return Button {
            withAnimation(.easeOut(duration: 0.14)) {
                monitor.providerFilter = provider
            }
        } label: {
            HStack(spacing: 3.5) {
                if let provider {
                    ProviderAppIconView(provider: provider, size: 13)
                }
                Text(label)
                    .font(.system(size: 10, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize()
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(selected ? tint : .white.opacity(0.5))
                }
            }
            .foregroundStyle(selected ? .white : .white.opacity(0.68))
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(selected ? tint.opacity(0.22) : Color.white.opacity(0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(selected ? tint.opacity(0.5) : Color.clear, lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    private var sessionListArea: some View {
        let list = monitor.filteredDisplayItems
        let isRecentTab = (monitor.statusFilter == .recent)
        return Group {
            if list.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: isRecentTab ? "clock.arrow.circlepath" : "checkmark.seal.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(isRecentTab ? Color.white.opacity(0.35) : Color(red: 0.25, green: 0.82, blue: 0.56))
                    Text(isRecentTab ? "当前筛选条件下暂无最近使用的会话" : "当前没有进行中或待处理的会话")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                    if !isRecentTab {
                        Button("查看最近使用的会话") {
                            monitor.statusFilter = .recent
                            monitor.refreshNow()
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color(red: 0.40, green: 0.72, blue: 1.0))
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 5) {
                        ForEach(list) { item in
                            SessionRowView(
                                item: item,
                                showLastUsedTime: isRecentTab,
                                onOpenSession: { monitor.openSession(item) }
                            )
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerBar: some View {
        HStack {
            Text("每 2s 同步 · \(formattedTime(monitor.lastUpdated))")
                .font(.system(size: 9.5))
                .foregroundStyle(.white.opacity(0.42))

            Spacer()

            if monitor.locallyAcknowledgeableCount > 0 && monitor.statusFilter != .recent {
                Button("全部标为已看") {
                    monitor.acknowledgeAllUnread()
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color(red: 0.45, green: 0.74, blue: 1.0))
                .buttonStyle(.plain)
                .padding(.trailing, 8)
            }

            Button {
                monitor.refreshNow()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
            }
            .buttonStyle(.plain)
            .help("立即刷新")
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
