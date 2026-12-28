import AppKit
import UDesignKit

/// 设置 › 远程控制 › 需要授权：远程桌面还缺的系统授权（屏幕录制、键盘与鼠标、锁屏接入）。都给了整组由页面藏起来。
///
/// 前两项的「去授权」都打开授权引导：各版本 macOS 的步骤不同，说明、状态更新与重启退路只在引导里有一份。
final class RemotePermissionsGroup: SettingsSectionView {
    init(permissions: RemoteDesktopPermissionState) {
        super.init()
        let screen = UDSettingsRowView(String(localized: "屏幕录制", comment: "系统权限名称"),
                                       hint: String(localized: "让配对过的设备看到屏幕"), trailing: Self.guideButton())
        let input = UDSettingsRowView(String(localized: "键盘与鼠标", comment: "授权引导：允许远程操作这台 Mac 的键盘和鼠标"),
                                      hint: String(localized: "不授权时只能查看，不能操作"), trailing: Self.guideButton())
        let unlock = UDButtonView("") { permissions.requestLockUnlock() }
        let lock = UDSettingsRowView(String(localized: "锁屏接入"), hint: "", trailing: unlock)
        install([UDSettingsGroupView(title: String(localized: "需要授权", comment: "远程控制设置分组：还缺的系统授权"), rows: [screen, input, lock])])
        observe { [weak screen, weak input, weak lock, weak unlock] in
            screen?.isHidden = permissions.screenCapture
            input?.isHidden = permissions.postEvents
            lock?.isHidden = !permissions.lockUnlockNeedsAttention
            lock?.hint = Self.lockHint(permissions)
            unlock?.title = Self.lockButtonTitle(permissions)
            unlock?.isEnabled = !permissions.installingLockUnlock
        }
    }

    private static func guideButton() -> UDButtonView {
        UDButtonView(String(localized: "去授权", comment: "授权引导：开始给一项系统授权的按钮")) {
            AppWindowOpener()(id: PermissionGuideWindow.id)
        }
    }

    private static func lockHint(_ permissions: RemoteDesktopPermissionState) -> String {
        if let error = permissions.lockUnlockError { return error }
        switch permissions.lockUnlockState {
        case .outdated: return String(localized: "插件版本过旧或未通过校验，请更新")
        case .notInstalled, .installed: return String(localized: "锁屏时免密解锁并开启帘幕")
        }
    }

    private static func lockButtonTitle(_ permissions: RemoteDesktopPermissionState) -> String {
        let outdated = permissions.lockUnlockState == .outdated
        if permissions.installingLockUnlock { return outdated ? String(localized: "更新中…") : String(localized: "授权中…") }
        return outdated ? String(localized: "更新插件") : String(localized: "授权", comment: "请求系统授权的按钮")
    }
}

/// 设置 › 远程控制 › 高级：平时不用动的开关（允许对方做什么、担保、自定义直连的端口）。默认收起。
final class RemoteAdvancedGroup: SettingsSectionView {
    @MainActor @Observable
    fileprivate final class State {
        var expanded = false
        var lockUnlock: RemoteLockUnlockInstallState = .notInstalled
        var uninstalling = false
        var lockUnlockError: String?

        func refreshLockUnlock() async {
            let state = await RemoteLockUnlockClient.shared.installState()
            if lockUnlock != state { lockUnlock = state }
            if state == .notInstalled { lockUnlockError = nil }
        }

        func uninstallLockUnlock() {
            guard !uninstalling else { return }
            uninstalling = true
            lockUnlockError = nil
            Task {
                let (ok, error) = await RemoteLockUnlockClient.shared.uninstall()
                uninstalling = false
                if !ok { lockUnlockError = error }
                await refreshLockUnlock()
                NotificationCenter.default.post(name: .remoteLockUnlockStateDidChange, object: nil)
            }
        }
    }

    private let settings: RemoteControlSettings
    private let server: RemoteHostServer
    private let state = State()
    private let shell = LocalShellService.shared

    init(_ context: RemoteSettingsContext) {
        settings = context.settings
        server = context.server
        super.init()
        let settings = self.settings, state = self.state, shell = self.shell
        let expand = UDButtonView("", style: .secondary) { state.expanded.toggle() }
        let terminal = UDSettingsRowView(String(localized: "允许打开本机终端"),
                                         trailing: toggle(get: { settings.isLocalShellEnabled }, set: { settings.isLocalShellEnabled = $0 }))
        let desktop = UDSettingsRowView(String(localized: "允许远程桌面"),
                                        trailing: toggle(get: { settings.isDesktopEnabled }, set: { settings.isDesktopEnabled = $0 }))
        let audio = UDSettingsRowView(String(localized: "允许传输声音"), isNested: true,
                                      trailing: toggle(get: { settings.isDesktopAudioEnabled }, set: { settings.isDesktopAudioEnabled = $0 }))
        let vouching = UDSettingsRowView(String(localized: "允许已配对的设备开通主人的其它设备"),
                                         trailing: toggle(get: { settings.isDeviceVouchingEnabled }, set: { settings.isDeviceVouchingEnabled = $0 }))
        let helper = helperRow(), plugin = pluginRow(), port = portRow(), portFailure = portFailureRow()
        install([UDSettingsGroupView(rows: [
            UDSettingsRowView(String(localized: "高级", comment: "设置分组：不常用的选项"), trailing: expand),
            terminal, helper, desktop, audio, plugin, vouching, port, portFailure,
        ])])
        observe { [weak expand, weak terminal, weak desktop, weak audio, weak vouching] in
            let expanded = state.expanded
            expand?.title = expanded ? String(localized: "收起", comment: "收起展开的内容") : String(localized: "显示", comment: "展开收起的内容")
            for row in [terminal, desktop, vouching] { row?.isHidden = !expanded }
            audio?.isHidden = !(expanded && settings.isDesktopEnabled)
        }

        observe({ settings.isLocalShellEnabled }, apply: { enabled in
            if enabled, shell.helperState == .unknown { Task { await shell.checkHelper() } }
        })
        observe({ state.expanded && settings.isDesktopEnabled }, apply: { [weak self] _ in self?.refreshLockUnlock() })
        on(.remoteLockUnlockStateDidChange) { [weak self] in self?.refreshLockUnlock() }
        on(NSApplication.didBecomeActiveNotification) { [weak self] in self?.refreshLockUnlock() }
    }

    private func refreshLockUnlock() {
        guard state.expanded, settings.isDesktopEnabled else { return }
        Task { [state] in await state.refreshLockUnlock() }
    }

    /// 辅助程序正常时不占一行；起不来才列出来给「重试」。
    private func helperRow() -> NSView {
        let retry = UDButtonView(String(localized: "重试", comment: "重新检查辅助程序"), style: .secondary) { [shell] in
            Task { await shell.checkHelper() }
        }
        let row = UDSettingsRowView(String(localized: "辅助程序", comment: "本机终端的辅助程序"), hint: "", isNested: true, trailing: retry)
        observe { [weak row, state, settings, shell] in
            guard state.expanded, settings.isLocalShellEnabled, case .failed(let reason) = shell.helperState else {
                row?.isHidden = true
                return
            }
            row?.hint = reason
            row?.isHidden = false
        }
        return row
    }

    private func pluginRow() -> NSView {
        let uninstall = UDButtonView("", style: .danger) { [state] in state.uninstallLockUnlock() }
        let row = UDSettingsRowView(String(localized: "锁屏接入插件"), hint: "", isNested: true, trailing: uninstall)
        observe { [weak row, weak uninstall, state, settings] in
            row?.isHidden = !(state.expanded && settings.isDesktopEnabled && state.lockUnlock != .notInstalled)
            row?.hint = state.lockUnlockError
                ?? (state.lockUnlock == .outdated ? String(localized: "版本过旧或未通过校验") : String(localized: "已安装"))
            uninstall?.title = state.uninstalling ? String(localized: "卸载中…") : String(localized: "卸载")
            uninstall?.isEnabled = !state.uninstalling
        }
        return row
    }

    private func portRow() -> NSView {
        let field = UDTextFieldView(placeholder: String(RemoteConstants.customPort)).pinned(width: 88)
        field.setAccessibilityLabel(String(localized: "自定义直连端口"))
        let save = UDButtonView(String(localized: "保存"), style: .secondary)
        let row = UDSettingsRowView(String(localized: "自定义直连端口"), trailing: UDDialogStack.row([field, save], spacing: 8))
        let validate = { [weak field, weak save, weak row, settings] in
            let port = RemoteConstants.parseCustomPort(field?.text ?? "")
            field?.errorMessage = port == nil ? "" : nil
            row?.hint = port == nil ? String(localized: "端口需在 1–65535 之间") : nil
            save?.isEnabled = port != nil && port != settings.customPort
        }
        field.onChange = { _ in validate() }
        save.onPress = { [weak field, settings] in
            if let port = RemoteConstants.parseCustomPort(field?.text ?? "") { settings.setCustomPort(port) }
        }
        observe { [weak field, settings] in
            field?.text = String(settings.customPort)
            validate()
        }
        observe { [weak row, state, server] in row?.isHidden = !(state.expanded && server.customStatus != nil) }
        return row
    }

    private func portFailureRow() -> NSView {
        let choose = UDButtonView(String(localized: "选择可用端口"), style: .secondary) { [server] in server.chooseCustomPort() }
        let row = UDSettingsRowView(String(localized: "连接失败"), hint: "", isNested: true, trailing: choose)
        observe { [weak row, state, server] in
            guard state.expanded, case .failed(let message)? = server.customStatus else {
                row?.isHidden = true
                return
            }
            row?.hint = message
            row?.isHidden = false
        }
        return row
    }
}
