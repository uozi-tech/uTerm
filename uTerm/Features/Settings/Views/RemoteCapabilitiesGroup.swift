import AppKit
import SwiftUI
import UDesignKit

/// 设置 › 远程控制 › 需要授权：远程桌面要的两项系统授权（屏幕录制、辅助功能）。都给了就整组不出现，
/// 缺哪项列哪项，各带一个「授权」按钮。
struct RemotePermissionsGroup: View {
    @Environment(RemoteControlSettings.self) private var settings
    @Environment(RemoteHostServer.self) private var server
    @Environment(\.openWindow) private var openWindow
    @State private var permissions = RemoteDesktopPermissionState()

    private var needsAttention: Bool {
        settings.isDesktopEnabled && permissions.isLoaded && (!permissions.screenCapture || !permissions.postEvents)
    }

    var body: some View {
        Group {
            if needsAttention {
                SettingsGroup(title: String(localized: "需要授权", comment: "远程控制设置分组：还缺的系统授权")) {
                    if !permissions.screenCapture {
                        SettingsRow(label: String(localized: "屏幕录制"), hint: String(localized: "查看屏幕")) {
                            permissionControl(request: permissions.requestScreenCapture,
                                              openSettings: RemoteDesktopPermissions.openScreenCaptureSettings)
                        }
                    }
                    if !permissions.postEvents {
                        SettingsRow(label: String(localized: "辅助功能"), hint: accessibilityHint) {
                            permissionControl(request: permissions.requestPostEvents,
                                              openSettings: RemoteDesktopPermissions.openAccessibilitySettings)
                        }
                    }
                    SettingsRow(label: String(localized: "授权后需重启 uTerm")) {
                        UDButton(title: String(localized: "重新启动"), style: permissions.requestedThisRun ? .primary : .secondary) {
                            RemoteDesktopPermissions.relaunch()
                        }
                    }
                }
            }
        }
        // 授权查询要等 tccd，只在这一处、在后台查（见 RemoteDesktopPermissionState）。
        .task(id: settings.isDesktopEnabled) {
            guard settings.isDesktopEnabled else { return }
            permissions.agent = server.agent
            await permissions.refresh()
        }
        // 从系统设置切回来时刷新一次（在本进程里通常仍是未授权，要重启才生效，见 RemoteDesktopPermissions）。
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard settings.isDesktopEnabled else { return }
            permissions.agent = server.agent
            Task { await permissions.refresh() }
        }
    }

    /// 远控进程在服务时，「辅助功能」要在系统设置里打开它那一项（不是 uTerm），这里点名。
    private var accessibilityHint: String {
        server.agent == nil
            ? String(localized: "控制鼠标和键盘")
            : String(localized: "控制鼠标和键盘。在系统设置中打开「uTerm 远程控制」")
    }

    /// 唯一的「授权」主按钮，「打开系统设置」「授权引导」收进更多菜单。
    private func permissionControl(request: @escaping () -> Void, openSettings: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            UDButton(title: String(localized: "授权", comment: "请求系统授权的按钮"), style: .primary, action: request)
            SettingsMoreMenu(items: [
                UDMenuItem(label: String(localized: "打开系统设置"), systemImage: "gearshape", action: openSettings),
                UDMenuItem(label: String(localized: "打开授权引导"), systemImage: "questionmark.circle") {
                    openWindow(id: PermissionGuideWindow.id)
                },
            ])
        }
    }
}

/// 设置 › 远程控制 › 高级：平时不用动的开关（允许对方做什么、担保、自定义直连的端口）。默认收起。
struct RemoteAdvancedGroup: View {
    @Environment(RemoteControlSettings.self) private var settings
    @Environment(RemoteHostServer.self) private var server
    @State private var expanded = false
    @State private var portText = ""
    private let shell = LocalShellService.shared

    var body: some View {
        SettingsGroup(title: nil) {
            SettingsRow(label: String(localized: "高级", comment: "设置分组：不常用的选项")) {
                UDButton(title: expanded ? String(localized: "收起", comment: "收起展开的内容") : String(localized: "显示", comment: "展开收起的内容"),
                         style: .secondary) { expanded.toggle() }
            }
            if expanded {
                SettingsRow(label: String(localized: "允许打开本机终端")) {
                    UDToggle(Bindable(settings).isLocalShellEnabled)
                }
                // 辅助程序正常时不占一行；起不来才列出来给「重试」。
                if settings.isLocalShellEnabled, case .failed(let reason) = shell.helperState {
                    SettingsRow(label: String(localized: "辅助程序", comment: "本机终端的辅助程序"), hint: reason) {
                        UDButton(title: String(localized: "重试", comment: "重新检查辅助程序"), style: .secondary) {
                            Task { await shell.checkHelper() }
                        }
                    }
                    .settingsNested()
                }
                SettingsRow(label: String(localized: "允许远程桌面")) {
                    UDToggle(Bindable(settings).isDesktopEnabled)
                }
                if settings.isDesktopEnabled {
                    SettingsRow(label: String(localized: "允许传输声音")) {
                        UDToggle(Bindable(settings).isDesktopAudioEnabled)
                    }
                    .settingsNested()
                    SettingsRow(label: String(localized: "允许远程解锁"), hint: String(localized: "锁屏时可用登录密码解锁。")) {
                        UDToggle(Bindable(settings).isDesktopUnlockEnabled)
                    }
                    .settingsNested()
                }
                SettingsRow(label: String(localized: "允许已配对的设备开通主人的其它设备")) {
                    UDToggle(Bindable(settings).isDeviceVouchingEnabled)
                }
                if let status = server.customStatus {
                    portRow
                    if case .failed(let message) = status {
                        SettingsRow(label: String(localized: "连接失败"), hint: message) {
                            UDButton(title: String(localized: "选择可用端口"), style: .secondary) {
                                server.chooseCustomPort()
                            }
                        }
                        .settingsNested()
                    }
                }
            }
        }
        .task(id: settings.isLocalShellEnabled) {
            if settings.isLocalShellEnabled, shell.helperState == .unknown { await shell.checkHelper() }
        }
    }

    private var portRow: some View {
        let port = RemoteConstants.parseCustomPort(portText)
        return SettingsRow(label: String(localized: "自定义直连端口"),
                           hint: port == nil ? String(localized: "端口需在 1–65535 之间") : nil) {
            HStack(spacing: 8) {
                UDTextField(placeholder: String(RemoteConstants.customPort), text: $portText,
                            errorMessage: port == nil ? "" : nil)
                    .frame(width: 88)
                UDButton(title: String(localized: "保存"), style: .secondary) {
                    if let port { settings.setCustomPort(port) }
                }
                .disabled(port == nil || port == settings.customPort)
            }
        }
        .onChange(of: settings.customPort, initial: true) { _, port in portText = String(port) }
    }
}

/// 有设备在看屏幕时的一行：谁、在做什么，和「断开」。放在页面第一组里，开着就看得到。
struct RemoteDesktopViewerRow: View {
    @Environment(RemoteHostServer.self) private var server

    var body: some View {
        if let viewer = server.desktopViewer {
            SettingsListRow(icon: settingsDeviceSymbol(for: viewer.deviceName), tint: UD.caution,
                            title: viewer.deviceName, subtitle: subtitle(viewer)) {
                UDButton(title: String(localized: "断开", comment: "断开远程桌面连接"), style: .danger) {
                    server.endDesktop(reason: String(localized: "已在 Mac 上断开"))
                }
            }
        }
    }

    private func subtitle(_ viewer: RemoteHostServer.DesktopViewer) -> String {
        if viewer.isWatching { return String(localized: "正在观看", comment: "远程桌面：主控 Mac 前的人在旁观程序操作这台 Mac") }
        var parts = [viewer.isControlling ? String(localized: "正在控制") : String(localized: "正在查看")]
        if viewer.hasAudio { parts.append(String(localized: "含声音", comment: "远程桌面观看者：同时在传声音")) }
        if !viewer.canControl { parts.append(String(localized: "只能查看（没有「辅助功能」授权）")) }
        return parts.joined(separator: " · ")
    }
}
