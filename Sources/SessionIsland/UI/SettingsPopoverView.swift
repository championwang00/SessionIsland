import AppKit
import ServiceManagement
import SwiftUI

private struct LookbackOption: Hashable, Identifiable {
    let hours: Int
    var id: Int { hours }
    var label: String { "\(hours)H" }
}

struct SettingsPopoverView: View {
    @ObservedObject var preferences = AppPreferences.shared
    @ObservedObject var monitor = SessionMonitor.shared
    var dockProgress: CGFloat = 1.0
    let onBack: () -> Void

    private var wallInset: CGFloat { 11 * dockProgress }
    private var contentInset: CGFloat { wallInset + 16 }

    @State private var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    @State private var loginStatusMessage: String?

    private let lookbackOptions: [LookbackOption] = [
        LookbackOption(hours: 12),
        LookbackOption(hours: 24),
        LookbackOption(hours: 72)
    ]

    private var selectedLookbackBinding: Binding<LookbackOption> {
        Binding(
            get: {
                lookbackOptions.first(where: { $0.hours == preferences.lookbackHours }) ?? lookbackOptions[1]
            },
            set: { newValue in
                preferences.lookbackHours = newValue.hours
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top bar
            HStack(spacing: 8) {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("返回")
                            .font(NDFont.mono(10, weight: .medium))
                    }
                    .foregroundStyle(NDColor.textPrimary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(NDColor.surface))
                    .overlay(Capsule().strokeBorder(NDColor.borderVisible, lineWidth: 0.75))
                }
                .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))
                .accessibilityLabel("返回会话列表")

                Spacer()

                HStack(spacing: 5) {
                    Text("SETTINGS")
                        .font(NDFont.mono(11, weight: .bold))
                        .tracking(1.1)
                        .foregroundStyle(NDColor.textDisplay)
                    Text("/")
                        .font(NDFont.mono(10))
                        .foregroundStyle(NDColor.textDisabled)
                    Text("设置")
                        .font(NDFont.sans(11, weight: .regular))
                        .foregroundStyle(NDColor.textSecondary)
                }

                Spacer()

                Color.clear.frame(width: 54, height: 1)
            }
            .padding(.horizontal, contentInset)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .background(
                NDDotMatrixOverlay(spacing: 12, dotRadius: 0.55, color: NDColor.borderVisible.opacity(0.28))
                    .padding(.horizontal, wallInset)
            )

            NDHairline(color: NDColor.border)
                .padding(.horizontal, contentInset)

            // Settings list
            VStack(spacing: 0) {
                // Multi-screen anchor
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("所在屏幕快速归位")
                            .font(NDFont.sans(11.5, weight: .medium))
                            .foregroundStyle(NDColor.textPrimary)
                        Text("也可按住灵动岛自由拖动至任意屏幕顶部")
                            .font(NDFont.sans(9.5, weight: .regular))
                            .foregroundStyle(NDColor.textDisabled)
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        ForEach(Array(NSScreen.screens.enumerated()), id: \.offset) { idx, screen in
                            Button {
                                IslandWindowController.shared.moveToScreen(screen)
                            } label: {
                                Text("屏 \(idx + 1)")
                                    .font(NDFont.mono(10, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(NDColor.textPrimary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(NDColor.surface)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .strokeBorder(NDColor.borderVisible, lineWidth: 0.75)
                                    )
                            }
                            .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))
                            .accessibilityLabel("移动到屏幕 \(idx + 1)")
                        }
                    }
                }
                .padding(.vertical, 8)

                NDHairline(color: NDColor.border)

                settingRow(title: "悬停自动展开面板", subtitle: "鼠标移到灵动岛胶囊上立即展开全部会话列表") {
                    Toggle("", isOn: $preferences.expandOnHover)
                        .labelsHidden()
                        .toggleStyle(NDHardwareToggleStyle())
                }

                NDHairline(color: NDColor.border)

                settingRow(title: "更新时胶囊变长播报", subtitle: "有进度变化或新结果时动态加宽显示对应标题") {
                    Toggle("", isOn: $preferences.showToastOnCompletion)
                        .labelsHidden()
                        .toggleStyle(NDHardwareToggleStyle())
                }

                NDHairline(color: NDColor.border)

                settingRow(title: "显示客户端前台焦点", subtitle: "同时列出此刻正在客户端盯着的进行中会话") {
                    Toggle("", isOn: $preferences.includeFocusedRunning)
                        .labelsHidden()
                        .toggleStyle(NDHardwareToggleStyle())
                }

                NDHairline(color: NDColor.border)

                settingRow(title: "未看结果回溯窗口", subtitle: "超过此时长的历史已完结会话不再提醒") {
                    NDSegmentedControl(
                        options: lookbackOptions,
                        selection: selectedLookbackBinding,
                        label: { $0.label }
                    )
                }

                NDHairline(color: NDColor.border)

                settingRow(title: "开机自动启动", subtitle: "登录 macOS 时自动运行 Session 灵动岛") {
                    Toggle("", isOn: $launchAtLogin)
                        .labelsHidden()
                        .toggleStyle(NDHardwareToggleStyle())
                        .onChange(of: launchAtLogin) { _, enabled in
                            toggleLaunchAtLogin(enabled)
                        }
                }

                if let loginStatusMessage {
                    HStack(spacing: 4) {
                        Text("[ERROR]")
                            .font(NDFont.mono(9.5, weight: .bold))
                            .foregroundStyle(NDColor.accent)
                        Text(loginStatusMessage)
                            .font(NDFont.sans(9.5, weight: .regular))
                            .foregroundStyle(NDColor.accent)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 6)
                }
            }
            .padding(.horizontal, contentInset)

            Spacer(minLength: 6)

            // Accessibility status card (Nothing bordered surface)
            HStack(spacing: 10) {
                Circle()
                    .fill(monitor.isAXTrusted ? NDColor.success : NDColor.accent)
                    .frame(width: 7, height: 7)

                VStack(alignment: .leading, spacing: 2) {
                    Text(monitor.isAXTrusted ? "辅助功能精确跳转已就绪" : "尚未授权辅助功能权限")
                        .font(NDFont.sans(11, weight: .medium))
                        .foregroundStyle(monitor.isAXTrusted ? NDColor.textPrimary : NDColor.textDisplay)
                    Text(monitor.isAXTrusted
                         ? "Anti-gravity 与 DeepSeek 单条会话自动定位正常"
                         : "点击授权在系统弹窗确认，或定位应用手动拖入")
                        .font(NDFont.sans(9.5, weight: .regular))
                        .foregroundStyle(NDColor.textSecondary)
                }

                Spacer(minLength: 4)

                if !monitor.isAXTrusted {
                    HStack(spacing: 5) {
                        Button("定位") {
                            SessionNavigator.shared.revealAppForDragIntoAccessibility()
                        }
                        .font(NDFont.mono(9.5, weight: .medium))
                        .foregroundStyle(NDColor.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(NDColor.surfaceRaised))
                        .overlay(Capsule().strokeBorder(NDColor.borderVisible, lineWidth: 0.75))
                        .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))

                        Button("授权") {
                            SessionNavigator.shared.triggerSystemAccessibilityPrompt()
                        }
                        .font(NDFont.mono(9.5, weight: .bold))
                        .foregroundStyle(NDColor.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(NDColor.textDisplay))
                        .buttonStyle(NDTactileButtonStyle(pressScale: 0.96))
                    }
                } else {
                    Text("OK")
                        .font(NDFont.mono(9.5, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(NDColor.success)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(NDColor.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        monitor.isAXTrusted ? NDColor.borderVisible : NDColor.accent.opacity(0.65),
                        lineWidth: 0.75
                    )
            )
            .padding(.horizontal, contentInset)
            .padding(.bottom, 12)
        }
        .onAppear {
            monitor.refreshAXTrustState(forceWriteSnapshot: true)
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    private func settingRow<Control: View>(
        title: String,
        subtitle: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(NDFont.sans(11.5, weight: .medium))
                    .foregroundStyle(NDColor.textPrimary)
                Text(subtitle)
                    .font(NDFont.sans(9.5, weight: .regular))
                    .foregroundStyle(NDColor.textDisabled)
            }
            Spacer(minLength: 6)
            control()
        }
        .padding(.vertical, 7.5)
    }

    private func toggleLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginStatusMessage = nil
        } catch {
            loginStatusMessage = "开机启动设置失败：\(error.localizedDescription)"
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }
}
