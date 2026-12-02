import AppKit
import ServiceManagement
import SwiftUI

struct SettingsPopoverView: View {
    @ObservedObject var preferences = AppPreferences.shared
    @ObservedObject var monitor = SessionMonitor.shared
    let onBack: () -> Void

    @State private var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    @State private var loginStatusMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("返回列表")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)

                Spacer()

                Text("灵动岛设置")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)

                Spacer()

                Color.clear.frame(width: 60, height: 1)
            }

            Divider().overlay(Color.white.opacity(0.1))

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text("所在屏幕快速归位")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white)
                        Text("也可直接按住灵动岛自由拖动到任意屏幕顶部")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.52))
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        ForEach(Array(NSScreen.screens.enumerated()), id: \.offset) { idx, screen in
                            Button("屏幕\(idx + 1)") {
                                IslandWindowController.shared.moveToScreen(screen)
                            }
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.12)))
                            .buttonStyle(.plain)
                        }
                    }
                }

                settingRow(title: "悬停自动展开面板", subtitle: "鼠标移到灵动岛胶囊上立即展开全部会话列表") {
                    Toggle("", isOn: $preferences.expandOnHover)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                settingRow(title: "更新时胶囊变长播报", subtitle: "有进度变化或新结果时动态加宽显示对应标题") {
                    Toggle("", isOn: $preferences.showToastOnCompletion)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                settingRow(title: "显示客户端前台焦点", subtitle: "同时列出你此刻正在客户端盯着的进行中会话") {
                    Toggle("", isOn: $preferences.includeFocusedRunning)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                settingRow(title: "未看结果回溯窗口", subtitle: "超过此时长的历史已完结会话不再提醒") {
                    Picker("", selection: $preferences.lookbackHours) {
                        Text("12 小时").tag(12)
                        Text("24 小时").tag(24)
                        Text("72 小时").tag(72)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 162)
                }

                settingRow(title: "开机自动启动", subtitle: "登录 macOS 时自动运行 Session 灵动岛") {
                    Toggle("", isOn: $launchAtLogin)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .onChange(of: launchAtLogin) { _, enabled in
                            toggleLaunchAtLogin(enabled)
                        }
                }

                if let loginStatusMessage {
                    Text(loginStatusMessage)
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
            }

            Divider().overlay(Color.white.opacity(0.1))

            HStack(spacing: 9) {
                Image(systemName: monitor.isAXTrusted ? "checkmark.shield.fill" : "hand.raised.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(monitor.isAXTrusted ? Color(red: 0.22, green: 0.83, blue: 0.55) : .orange)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(monitor.isAXTrusted ? "已开启辅助功能精确跳转" : "尚未将 Session 灵动岛加入辅助功能列表")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(monitor.isAXTrusted
                         ? "Anti-gravity 与 DeepSeek 单条会话自动定位已就绪"
                         : "点『加入列表』在系统小窗确认，或点『定位应用』将其拖入辅助功能列表")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.55))
                }

                Spacer()

                if !monitor.isAXTrusted {
                    HStack(spacing: 5) {
                        Button("定位应用") {
                            SessionNavigator.shared.revealAppForDragIntoAccessibility()
                        }
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.12)))
                        .buttonStyle(.plain)

                        Button("加入列表") {
                            SessionNavigator.shared.triggerSystemAccessibilityPrompt()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }
            .padding(9)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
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
        HStack {
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.52))
            }
            Spacer()
            control()
        }
        .padding(.vertical, 1)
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
            loginStatusMessage = "开机启动设置提示：\(error.localizedDescription)"
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }
}
