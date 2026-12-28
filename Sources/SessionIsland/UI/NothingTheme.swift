import AppKit
import SwiftUI

// MARK: - Nothing Design System Tokens (OLED Dark Mode Instrument Panel)

enum NDColor {
    /// OLED 纯黑主画布
    static let black = Color(hex: 0x000000)
    /// 抬升一级表面（卡片、设置块、悬浮态）
    static let surface = Color(hex: 0x111111)
    /// 抬升二级表面（激活行、按压态、次级控件）
    static let surfaceRaised = Color(hex: 0x1A1A1A)
    /// 细分割线（仅用于结构分隔）
    static let border = Color(hex: 0x222222)
    /// 意图边框 / 控件描边 / 树状连接线
    static let borderVisible = Color(hex: 0x333333)

    /// 4 级灰度文字层级
    static let textDisplay = Color(hex: 0xFFFFFF)   // 100% — 主标题、核心数字
    static let textPrimary = Color(hex: 0xE8E8E8)   // 90%  — 正文、会话标题
    static let textSecondary = Color(hex: 0x999999) // 60%  — 标签、摘要、元数据
    static let textDisabled = Color(hex: 0x666666)  // 40%  — 时间戳、禁用意图、提示

    /// 语义与信号色（仅作用于数值、状态点、关键中断边框，不涂满大块背景）
    static let accent = Color(hex: 0xD71921)        // Nothing 信号红：待处理/紧急中断/错误
    static let accentSubtle = Color(hex: 0xD71921).opacity(0.15)
    static let success = Color(hex: 0x4A9E5C)       // 进行中 / 已就绪
    static let warning = Color(hex: 0xD4A843)       // 注意 / 钉住 / 提示
    static let interactive = Color(hex: 0x5B9BF6)   // 未读 / 可点击操作链接
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

// MARK: - Typography (Space Grotesk / Space Mono / Doto with graceful system fallback)

enum NDFont {
    private static let hasSpaceGroteskRegular = NSFont(name: "SpaceGrotesk-Regular", size: 12) != nil
    private static let hasSpaceGroteskMedium = NSFont(name: "SpaceGrotesk-Medium", size: 12) != nil
    private static let hasSpaceMonoRegular = NSFont(name: "SpaceMono-Regular", size: 12) != nil
    private static let hasSpaceMonoBold = NSFont(name: "SpaceMono-Bold", size: 12) != nil
    private static let hasDoto = NSFont(name: "Doto", size: 24) != nil

    /// Hero 数字（优先 Doto，回退等宽系统字体）
    static func display(_ size: CGFloat) -> Font {
        if hasDoto {
            return .custom("Doto", size: size)
        }
        return .system(size: size, weight: .medium, design: .monospaced)
    }

    /// 正文与标题（Space Grotesk，恒定字重避免 hover/selected 抖动）
    static func sans(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        if weight == .medium || weight == .semibold || weight == .bold {
            if hasSpaceGroteskMedium {
                return .custom("SpaceGrotesk-Medium", size: size)
            }
        } else if hasSpaceGroteskRegular {
            return .custom("SpaceGrotesk-Regular", size: size)
        }
        return .system(size: size, weight: weight, design: .default)
    }

    /// 仪器标签、计数、时间戳（Space Mono / SF Mono）
    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        if weight == .medium || weight == .semibold || weight == .bold {
            if hasSpaceMonoBold {
                return .custom("SpaceMono-Bold", size: size)
            }
        } else if hasSpaceMonoRegular {
            return .custom("SpaceMono-Regular", size: size)
        }
        return .system(size: size, weight: weight, design: .monospaced)
    }
}

// MARK: - Motion (Emil Design Engineering + Nothing Percussive Ease-Out)

enum NDMotion {
    /// 微交互（hover、状态切换）：140ms ease-out
    static func micro(reduced: Bool) -> Animation? {
        reduced ? nil : .easeOut(duration: 0.14)
    }

    /// 标准 UI 切换（分段器、展开折叠、视图切换）：180ms ease-out
    static func standard(reduced: Bool) -> Animation? {
        reduced ? nil : .easeOut(duration: 0.18)
    }

    /// 按压回弹：110ms ease-out（无 bounce）
    static func press(reduced: Bool) -> Animation? {
        reduced ? nil : .easeOut(duration: 0.11)
    }
}

// MARK: - Hairline Divider (0.5pt on Retina)

struct NDHairline: View {
    var color: Color = NDColor.border
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(height: 1.0 / max(displayScale, 1.0))
    }
}

// MARK: - Dot-Matrix Background Motif (Non-interactive decorative grid)

struct NDDotMatrixOverlay: View {
    var spacing: CGFloat = 12
    var dotRadius: CGFloat = 0.65
    var color: Color = NDColor.borderVisible.opacity(0.45)

    var body: some View {
        Canvas { context, size in
            let cols = Int(size.width / spacing)
            let rows = Int(size.height / spacing)
            let diameter = dotRadius * 2
            for row in 0...rows {
                let y = CGFloat(row) * spacing + spacing * 0.5
                guard y < size.height else { continue }
                for col in 0...cols {
                    let x = CGFloat(col) * spacing + spacing * 0.5
                    guard x < size.width else { continue }
                    let rect = CGRect(
                        x: x - dotRadius,
                        y: y - dotRadius,
                        width: diameter,
                        height: diameter
                    )
                    context.fill(Path(ellipseIn: rect), with: .color(color))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Emil Tactile Press Button Style (scale 0.97 on active, zero layout shift)

struct NDTactileButtonStyle: ButtonStyle {
    var pressScale: CGFloat = 0.97
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressScale : 1.0)
            .opacity(configuration.isPressed ? 0.86 : 1.0)
            .animation(NDMotion.press(reduced: reduceMotion), value: configuration.isPressed)
    }
}

// MARK: - Nothing Hardware Pill Toggle Switch

struct NDHardwareToggleStyle: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let isOn = configuration.isOn
        Button {
            if reduceMotion {
                configuration.isOn.toggle()
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    configuration.isOn.toggle()
                }
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(isOn ? NDColor.textDisplay : NDColor.surfaceRaised)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                isOn ? NDColor.textDisplay : NDColor.borderVisible,
                                lineWidth: 1
                            )
                    )
                    .frame(width: 34, height: 18)

                Circle()
                    .fill(isOn ? NDColor.black : NDColor.textDisabled)
                    .frame(width: 12, height: 12)
                    .padding(.horizontal, 3)
            }
            .frame(minWidth: 38, minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isOn ? "已开启" : "已关闭")
    }
}

// MARK: - Nothing Segmented Control

struct NDSegmentedControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = (selection == option)
                Button {
                    if reduceMotion {
                        selection = option
                    } else {
                        withAnimation(.easeOut(duration: 0.16)) {
                            selection = option
                        }
                    }
                } label: {
                    Text(label(option))
                        .font(NDFont.mono(10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? NDColor.black : NDColor.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(isSelected ? NDColor.textDisplay : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(NDColor.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(NDColor.borderVisible, lineWidth: 0.75)
        )
    }
}

// MARK: - Icon Circle Action Button (with hover border brighten, no scale/shadow)

struct NDIconButton: View {
    let systemName: String
    let accessibilityLabel: String
    var helpText: String
    var tint: Color = NDColor.textSecondary
    var activeTint: Color? = nil
    var isActive: Bool = false
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let fg: Color = isActive
            ? (activeTint ?? NDColor.textDisplay)
            : (isHovered ? NDColor.textDisplay : tint)
        let border: Color = isActive
            ? (activeTint ?? NDColor.textDisplay).opacity(0.6)
            : (isHovered ? NDColor.borderVisible : NDColor.border)

        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .regular))
                .foregroundStyle(fg)
                .frame(width: 24, height: 24)
                .background(
                    Circle()
                        .fill(isHovered ? NDColor.surfaceRaised : NDColor.surface)
                )
                .overlay(
                    Circle()
                        .strokeBorder(border, lineWidth: 0.75)
                )
                .contentShape(Circle())
        }
        .buttonStyle(NDTactileButtonStyle(pressScale: 0.94))
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
        }
        .help(helpText)
        .accessibilityLabel(accessibilityLabel)
    }
}
