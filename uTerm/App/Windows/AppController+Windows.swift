import SwiftData
import SwiftUI

/// 全部普通窗口的登记。快捷键与菜单在 `Menu/MainMenu.swift`。
extension AppController {
    func registerWindows() {
        registerManagementWindows()
        registerSessionWindows()
        registerRemoteWindows()
    }

    /// 主题、语言、应用锁和数据库；各窗口自己的环境对象由调用方再加。
    private func root(_ window: AppWindowState, mountsContentWhileLocked: Bool = false, followsAppearance: Bool = true,
                      @ViewBuilder _ content: () -> some View) -> some View {
        AppWindowRoot(window: window, lock: lockModel, mountsContentWhileLocked: mountsContentWhileLocked,
                      followsAppearance: followsAppearance, content: content)
            .modelContainer(modelContainer)
    }

    // MARK: - 单实例的管理窗口

    private func registerManagementWindows() {
        // 首连主机的信任弹窗（`launchRelay`）挂在欢迎窗和全局转发窗，自动转发由 `init` 触发，这里只承接确认。
        windows.register(AppWindowKind(id: "welcome", title: "uTerm")) { [self] window in
            root(window) { WelcomeView(startupBehaviorGate: startupBehaviorGate) }
                .environment(forwardingCoordinator)
                .environment(globalForwarding)
                .environment(launchRelay)
                .environment(controlSettings)
                .environment(backgroundSettings)
                .environment(terminalRegistry)
                .environment(remoteMacs)
                .environment(remoteFileSharing)
                .environment(providerDirectory)
                .environment(remoteSettings)
                .environment(remoteServer)
                .environment(deviceGroupService)
                .environment(providerEnrollment)
        }
        windows.register(AppWindowKind(id: "keys", title: String(localized: "密钥管理"))) { [self] window in
            root(window) { KeyManagerView() }
        }
        windows.register(AppWindowKind(id: "groups", title: String(localized: "分组管理"))) { [self] window in
            root(window) { GroupsManagerView() }
        }
        windows.register(AppWindowKind(id: "known-hosts", title: String(localized: "已知主机指纹"))) { [self] window in
            root(window) { KnownHostsManagerView() }
        }
        windows.register(AppWindowKind(id: "import", title: String(localized: "导入 SSH 配置"))) { [self] window in
            root(window) { SSHConfigImportView() }
        }
        // 与单主机端口转发窗口共享同一份规则（SwiftData）与 forwardingCoordinator 运行态。
        windows.register(AppWindowKind(id: "global-forwarding", title: String(localized: "全局端口转发"),
                                       size: CGSize(width: 760, height: 620))) { [self] window in
            root(window) { GlobalForwardingWindowView() }
                .environment(forwardingCoordinator)
                .environment(globalForwarding)
                .environment(launchRelay)
                .environment(controlSettings)
                .environment(terminalRegistry)
        }
        // 侧栏 200 + 内容列 640 + 边距。
        windows.register(AppWindowKind(id: SettingsWindow.id, title: String(localized: "设置"),
                                       size: CGSize(width: 940, height: 640))) { [self] window in
            root(window) { SettingsView() }
                .environment(lanSync)
                .environment(appUpdater)
                .environment(cloudKitSync)
                .environment(controlSettings)
                .environment(backgroundSettings)
                .environment(remoteSettings)
                .environment(remoteServer)
                .environment(remoteMacs)
                .environment(deviceGroupService)
                .environment(terminalRegistry)
                .environment(providerDirectory)
                .environment(providerEnrollment)
        }
        // 系统权限集中在一处说明与授权。第一次启动自动弹一次，之后从「uTerm › 授权引导…」打开。
        windows.register(AppWindowKind(id: PermissionGuideWindow.id, title: String(localized: "授权引导"),
                                       isRestorable: false, fitsContent: true)) { [self] window in
            root(window) { PermissionGuideView() }
                .environment(appUpdater)
                .environment(controlSettings)
                .environment(backgroundSettings)
                .environment(remoteSettings)
                .environment(remoteServer)
        }
        #if DEBUG
        windows.register(AppWindowKind(id: "tweaks", title: "Tweaks")) { window in
            AppWindowRoot(window: window, lock: nil) { TweaksWindow() }
        }
        #endif
    }

    // MARK: - 主机与终端

    private func registerSessionWindows() {
        let mountsWhileLocked = { AppLockRemoteAccess.shared.mountsWhileLocked($0) }

        windows.register(WorkspaceWindowID.self, AppWindowKind(id: "WorkspaceWindowID", title: "uTerm")) { [self] id, window in
            root(window, mountsContentWhileLocked: mountsWhileLocked(id.id)) { WorkspaceWindowView(windowID: id) }
                .environment(forwardingCoordinator)
                .environment(controlSettings)
                .environment(terminalRegistry)
        }
        windows.register(SFTPWindowID.self, AppWindowKind(id: "SFTPWindowID", title: "uTerm")) { [self] id, window in
            root(window) { SFTPWindowView(windowID: id) }
        }
        // SSH 标签、本机 shell 标签与配对的 Mac 的标签混在标题栏的一条标签条上（同浏览器），标签里可分屏。
        // 默认尺寸足够容纳 Agent 空状态（分组示例）不出现滚动。
        // 不用系统的窗口恢复：会话的真值在 holder 里，由 `SSHSessionRestorer` / `LocalShellRestorer` 接回（两边按同一个
        // 窗口 id 开窗口，落到同一个窗口里）；系统按旧身份还原会把已关闭的会话又开一遍。
        windows.register(TerminalWindowID.self,
                         AppWindowKind(id: "TerminalWindowID", title: "uTerm", size: CGSize(width: 1000, height: 720),
                                       isRestorable: false),
                         onOpen: { id, window in CLIBorrowedWindowFocus.shared.attach(window: window, windowID: id.id) }
        ) { [self] id, window in
            root(window, mountsContentWhileLocked: mountsWhileLocked(id.id)) { TerminalWindowView(windowID: id) }
                .environment(forwardingCoordinator)
                .environment(controlSettings)
                .environment(terminalRegistry)
                .environment(remoteMacs)
                .environment(providerDirectory)
        }
        // bot 窗口：只有一扇。会话由 `agentd` 跑，不随窗口走；重启后不替用户打开它。
        windows.register(BotWindowID.self,
                         AppWindowKind(id: "BotWindowID", title: "uTerm", size: CGSize(width: 1180, height: 760),
                                       isRestorable: false)) { [self] id, window in
            root(window, mountsContentWhileLocked: mountsWhileLocked(id.id)) { BotWindowView(windowID: id) }
                .environment(forwardingCoordinator)
                .environment(controlSettings)
                .environment(terminalRegistry)
                .environment(remoteMacs)
                .environment(providerDirectory)
        }
        // 内嵌的 Tolo：只有一扇；包里带着它才有入口。界面归 `ToloHost` 所有，关窗口、上锁都不丢没写完的。
        windows.register(ToloWindowID.self,
                         AppWindowKind(id: "ToloWindowID", title: "uTerm", size: CGSize(width: 1280, height: 820),
                                       isRestorable: false)) { [self] _, window in
            root(window) { ToloWindowView(host: .shared) }
        }
        // 登录别处的 Tolo 服务器：填地址的一扇，每台服务器各一扇。
        windows.register(ToloServerWindowID.self,
                         AppWindowKind(id: "ToloServerWindowID", title: "uTerm", size: CGSize(width: 1180, height: 780),
                                       isRestorable: false)) { [self] id, window in
            root(window) { ToloServerWindow(id: id) }
        }
        windows.register(PortForwardWindowID.self, AppWindowKind(id: "PortForwardWindowID", title: "uTerm")) { [self] id, window in
            root(window) { PortForwardWindowView(windowID: id) }
                .environment(forwardingCoordinator)
                .environment(controlSettings)
                .environment(terminalRegistry)
        }
        windows.register(ParallelRunWindowID.self,
                         AppWindowKind(id: "ParallelRunWindowID", title: "uTerm", size: CGSize(width: 1080, height: 720))
        ) { [self] id, window in
            root(window) { ParallelRunWindowView(windowID: id) }
        }
    }

    // MARK: - 别的 Mac 与 Provider 的目标

    private func registerRemoteWindows() {
        windows.register(RemoteMacFilesWindowID.self,
                         AppWindowKind(id: "RemoteMacFilesWindowID", title: "uTerm", size: CGSize(width: 980, height: 620),
                                       isRestorable: false)) { [self] id, window in
            root(window) { RemoteMacFilesWindowView(windowID: id) }
                .environment(remoteMacs)
        }
        windows.register(RemoteDesktopWindowID.self,
                         AppWindowKind(id: "RemoteDesktopWindowID", title: "uTerm", size: CGSize(width: 1280, height: 840),
                                       isRestorable: false)) { [self] id, window in
            root(window, followsAppearance: false) { RemoteDesktopWindowView(windowID: id) }
                .environment(remoteMacs)
        }
        windows.register(RemoteDiagnosticsWindowID.self,
                         AppWindowKind(id: "RemoteDiagnosticsWindowID", title: "uTerm", size: CGSize(width: 640, height: 720),
                                       isRestorable: false)) { [self] id, window in
            root(window) { RemoteDiagnosticsWindowView(windowID: id) }
                .environment(remoteMacs)
        }
        windows.register(ProviderViewerWindowID.self,
                         AppWindowKind(id: "ProviderViewerWindowID", title: "uTerm", size: CGSize(width: 1180, height: 780),
                                       isRestorable: false)) { [self] id, window in
            root(window, followsAppearance: false) { ProviderViewerWindow(windowID: id) }
                .environment(providerDirectory)
        }
        windows.register(ProviderFilesWindowID.self,
                         AppWindowKind(id: "ProviderFilesWindowID", title: "uTerm", size: CGSize(width: 980, height: 620),
                                       isRestorable: false)) { [self] id, window in
            root(window) { ProviderFilesWindowView(windowID: id) }
                .environment(providerDirectory)
        }
    }
}
