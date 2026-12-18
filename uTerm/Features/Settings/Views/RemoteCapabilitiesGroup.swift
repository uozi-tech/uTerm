import AppKit
import SwiftUI
import UDesignKit

/// 设置 › 远程控制 › 需要授权：远程桌面要的系统授权（屏幕录制、辅助功能、锁屏直操）。都给了就整组不出现，
/// 缺哪项列哪项，各带一个「授权」按钮。
///
/// 刷新生命周期挂在宿主页面始终挂载的 `SettingsScroll` 上，避免 `Group { if false { ... } }.task` 在子视图为空时不触发。
struct RemotePermissionsGroup: View {
    @Environment(RemoteHostServer.self) private var server
    @Environment(\.openWindow) private var openWindow
    let permissions: RemoteDesktopPermissionState

    var body: some View {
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
            if permissions.lockUnlockNeedsAttention {
                SettingsRow(label: String(localized: "锁屏直操"),
                            hint: lockUnlockHint) {
                    UDButton(title: lockUnlockButtonTitle,
                             style: .primary) {
                        permissions.requestLockUnlock()
                    }
                    .disabled(permissions.installingLockUnlock)
                }
            }
            if !permissions.screenCapture || !permissions.postEvents {
                SettingsRow(label: String(localized: "授权后需重启 uTerm")) {
                    UDButton(title: String(localized: "重新启动"), style: permissions.requestedThisRun ? .primary : .secondary) {
                        RemoteDesktopPermissions.relaunch()
                    }
                }
            }
        }
    }

    private var lockUnlockHint: String {
        if let error = permissions.lockUnlockError {
            return error
        }
        switch permissions.lockUnlockState {
        case .outdated:
            return String(localized: "已安装的锁屏直操插件版本过旧或校验不完整，需更新")
        case .notInstalled, .installed:
            return String(localized: "锁屏时免密码直接操作，物理屏显示隐私幕帘")
        }
    }

    private var lockUnlockButtonTitle: String {
        if permissions.installingLockUnlock {
            return permissions.lockUnlockState == .outdated
                ? String(localized: "更新中…")
                : String(localized: "授权中…")
        }
        return permissions.lockUnlockState == .outdated
            ? String(localized: "更新插件")
            : String(localized: "授权", comment: "请求系统授权的按钮")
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
    @State private var lockUnlockState: RemoteLockUnlockInstallState = .notInstalled
    @State private var uninstallingLockUnlock = false
    @State private var lockUnlockError: String?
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
                    if lockUnlockState != .notInstalled {
                        SettingsRow(label: String(localized: "锁屏直操插件"),
                                    hint: lockUnlockStatusHint) {
                            UDButton(title: uninstallingLockUnlock
                                     ? String(localized: "卸载中…")
                                     : String(localized: "卸载"),
                                     style: .danger) {
                                uninstallLockUnlock()
                            }
                            .disabled(uninstallingLockUnlock)
                        }
                        .settingsNested()
                    }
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
        .task(id: expanded && settings.isDesktopEnabled) {
            guard expanded, settings.isDesktopEnabled else { return }
            await refreshLockUnlockState()
        }
        .onReceive(NotificationCenter.default.publisher(for: .remoteLockUnlockStateDidChange)) { _ in
            guard expanded, settings.isDesktopEnabled else { return }
            Task { await refreshLockUnlockState() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard expanded, settings.isDesktopEnabled else { return }
            Task { await refreshLockUnlockState() }
        }
    }

    private var lockUnlockStatusHint: String {
        if let lockUnlockError {
            return lockUnlockError
        }
        switch lockUnlockState {
        case .installed:
            return String(localized: "已安装到系统授权插件目录")
        case .outdated:
            return String(localized: "已安装（版本过旧或校验不完整）")
        case .notInstalled:
            return ""
        }
    }

    private func refreshLockUnlockState() async {
        let state = await RemoteLockUnlockClient.shared.installState()
        if lockUnlockState != state { lockUnlockState = state }
        if state == .notInstalled { lockUnlockError = nil }
    }

    private func uninstallLockUnlock() {
        guard !uninstallingLockUnlock else { return }
        uninstallingLockUnlock = true
        lockUnlockError = nil
        Task {
            let (ok, err) = await RemoteLockUnlockClient.shared.uninstall()
            uninstallingLockUnlock = false
            if !ok { lockUnlockError = err }
            await refreshLockUnlockState()
            NotificationCenter.default.post(name: .remoteLockUnlockStateDidChange, object: nil)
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
