import SwiftUI

struct SessionRowView: View {
    let item: SessionItem
    var showLastUsedTime: Bool = false
    var depth: Int = 0
    var isLastChild: Bool = true
    var childCount: Int = 0
    var activeChildCount: Int = 0
    var isCollapsed: Bool = false
    var isContextParent: Bool = false
    var wallInset: CGFloat = 11
    var innerInset: CGFloat = 16
    var onToggleCollapse: (() -> Void)? = nil
    let onOpenSession: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isChild: Bool { depth > 0 }

    var body: some View {
        HStack(spacing: 0) {
            if isChild {
                TreeBranchConnectorView(isLastChild: isLastChild)
                    .frame(width: 24)
                    .padding(.leading, innerInset + CGFloat(min(max(0, depth - 1), 3)) * 16)
            }

            rowContent
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isHovered ? NDColor.surface : Color.clear)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(isHovered ? item.phase.badgeColor : Color.clear)
                .frame(width: 2)
        }
        .padding(.horizontal, wallInset)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
        }
        .contextMenu {
            Button("打开此对话") { onOpenSession() }
            if childCount > 0, let onToggleCollapse {
                Button(isCollapsed ? "展开子任务 (\(childCount))" : "折叠子任务 (\(childCount))") {
                    onToggleCollapse()
                }
            }
            if item.fallbackWebURL != nil {
                Button("在浏览器打开") {
                    SessionNavigator.shared.openFallbackWeb(item)
                }
            }
        }
    }

    private var rowContent: some View {
        let iconSize: CGFloat = isChild ? 20 : 26
        let dotSize: CGFloat = isChild ? 5.5 : 6.5
        let titleSize: CGFloat = isChild ? 11.5 : 12

        return Button(action: onOpenSession) {
            HStack(spacing: isChild ? 8 : 10) {
                ZStack(alignment: .bottomTrailing) {
                    ProviderAppIconView(provider: item.provider, size: iconSize)
                        .opacity(isContextParent ? 0.72 : 1.0)

                    Circle()
                        .fill(item.phase.badgeColor)
                        .frame(width: dotSize, height: dotSize)
                        .overlay(Circle().stroke(NDColor.black, lineWidth: 1.25))
                        .offset(x: 1.5, y: 1.5)
                }

                VStack(alignment: .leading, spacing: isChild ? 2 : 3) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(NDFont.sans(titleSize, weight: .medium))
                            .foregroundStyle(
                                isHovered
                                    ? NDColor.textDisplay
                                    : (isContextParent ? NDColor.textSecondary : NDColor.textPrimary)
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        if childCount > 0, let onToggleCollapse {
                            collapseTag(action: onToggleCollapse)
                        }

                        statusIndicator
                    }

                    HStack(spacing: 5) {
                        Text(item.provider.shortName.uppercased())
                            .font(NDFont.mono(9, weight: .medium))
                            .tracking(0.5)
                            .foregroundStyle(NDColor.textSecondary)

                        Text("/")
                            .font(NDFont.mono(9))
                            .foregroundStyle(NDColor.borderVisible)

                        Text(item.subtitle)
                            .font(NDFont.sans(isChild ? 9.5 : 10, weight: .regular))
                            .foregroundStyle(isContextParent ? NDColor.textDisabled : NDColor.textSecondary.opacity(0.85))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 6)

                        Text(showLastUsedTime ? item.lastUsedRelativeText : item.relativeTimeText)
                            .font(NDFont.mono(9.5, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(NDColor.textDisabled)
                            .fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, isChild ? 6.5 : 9)
            .padding(.leading, isChild ? 4 : innerInset)
            .padding(.trailing, innerInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(NDTactileButtonStyle(pressScale: 0.99))
    }

    private func collapseTag(action: @escaping () -> Void) -> some View {
        let hasActive = activeChildCount > 0
        let fg: Color = hasActive ? NDColor.interactive : NDColor.textSecondary

        return Button {
            if reduceMotion {
                action()
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    action()
                }
            }
        } label: {
            HStack(spacing: 2.5) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 7, weight: .semibold))
                Text("\(childCount)")
                    .font(NDFont.mono(9, weight: .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(fg)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(NDColor.surfaceRaised)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(hasActive ? NDColor.interactive.opacity(0.45) : NDColor.borderVisible, lineWidth: 0.75)
            )
        }
        .buttonStyle(NDTactileButtonStyle(pressScale: 0.94))
        .help(isCollapsed ? "展开 \(childCount) 个子任务" : "折叠 \(childCount) 个子任务")
        .accessibilityLabel(isCollapsed ? "展开 \(childCount) 个子任务" : "折叠 \(childCount) 个子任务")
    }

    /// Nothing 数据状态色：状态色仅作用于圆点与数值标签本身，无彩色填充背景
    private var statusIndicator: some View {
        HStack(spacing: 4) {
            if item.phase == .running {
                PulseDotView(color: item.phase.badgeColor, isPulsing: true, size: 5)
            } else if item.phase == .waitingInput {
                PulseDotView(color: item.phase.badgeColor, isPulsing: true, size: 5)
            } else {
                Circle()
                    .fill(item.phase.badgeColor)
                    .frame(width: 4.5, height: 4.5)
            }
            Text(item.effectiveStatusLabel)
                .font(NDFont.mono(9.5, weight: .medium))
                .foregroundStyle(item.phase.badgeColor)
                .lineLimit(1)
                .fixedSize()
        }
        .fixedSize()
    }
}

/// 树状层级左侧竖折线：中间子节点绘制 `├─`（竖线贯通到底部），末位子节点绘制圆角 `└─`
private struct TreeBranchConnectorView: View {
    let isLastChild: Bool

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let stemX: CGFloat = 10
            let branchY = h * 0.5
            let radius: CGFloat = min(5, max(2, h * 0.22))
            let endX = max(stemX + radius + 1, w - 2)

            Path { path in
                if isLastChild {
                    path.move(to: CGPoint(x: stemX, y: 0))
                    path.addLine(to: CGPoint(x: stemX, y: max(0, branchY - radius)))
                    path.addQuadCurve(
                        to: CGPoint(x: stemX + radius, y: branchY),
                        control: CGPoint(x: stemX, y: branchY)
                    )
                    path.addLine(to: CGPoint(x: endX, y: branchY))
                } else {
                    path.move(to: CGPoint(x: stemX, y: 0))
                    path.addLine(to: CGPoint(x: stemX, y: h))
                    path.move(to: CGPoint(x: stemX, y: max(0, branchY - radius)))
                    path.addQuadCurve(
                        to: CGPoint(x: stemX + radius, y: branchY),
                        control: CGPoint(x: stemX, y: branchY)
                    )
                    path.addLine(to: CGPoint(x: endX, y: branchY))
                }
            }
            .stroke(
                NDColor.borderVisible,
                style: StrokeStyle(lineWidth: 1.0, lineCap: .round, lineJoin: .round)
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
