import SwiftUI

struct SessionRowView: View {
    let item: SessionItem
    var showLastUsedTime: Bool = false
    let onOpenSession: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onOpenSession) {
            HStack(spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    ProviderAppIconView(provider: item.provider, size: 30)

                    Circle()
                        .fill(item.phase.badgeColor)
                        .frame(width: 7.5, height: 7.5)
                        .overlay(Circle().stroke(Color.black, lineWidth: 1.4))
                        .offset(x: 2, y: 2)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        statusBadge
                    }

                    HStack(spacing: 4) {
                        Text(item.provider.displayName)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(item.provider.accentColor.opacity(0.95))

                        Text("·")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.35))

                        Text(item.subtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)

                        Spacer(minLength: 6)

                        Text(showLastUsedTime ? item.lastUsedRelativeText : item.relativeTimeText)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHovered ? Color.white.opacity(0.115) : Color.white.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isHovered ? item.provider.accentColor.opacity(0.45) : Color.white.opacity(0.08),
                    lineWidth: 0.8
                )
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            Button("打开此对话") { onOpenSession() }
            if item.fallbackWebURL != nil {
                Button("在浏览器打开") {
                    SessionNavigator.shared.openFallbackWeb(item)
                }
            }
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 4) {
            if item.phase == .running {
                PulseDotView(color: item.phase.badgeColor, isPulsing: true, size: 5.5)
            } else {
                Circle()
                    .fill(item.phase.badgeColor)
                    .frame(width: 5, height: 5)
            }
            Text(item.phase.displayName)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(item.phase.badgeColor)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2.5)
        .background(
            Capsule(style: .continuous)
                .fill(item.phase.badgeColor.opacity(item.phase == .idleRead ? 0.12 : 0.16))
        )
        .fixedSize()
    }
}
