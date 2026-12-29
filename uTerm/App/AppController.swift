import SwiftUI
import SwiftData
import AppKit

/// 整个 App 共用的对象与它们的接线，进程里只有一份，由 `UTermLifecycleDelegate` 持有。
///
/// 入口在 `UTermEntryPoint`：CLI 按需唤起被设置拒绝时要在任何属性初始化（Sparkle、CloudKit、SwiftData）之前退出。
/// 窗口的登记在 `AppController+Windows.swift`，主菜单在 `Menu/MainMenu.swift`。
@MainActor
final class AppController {
    let appUpdater = AppUpdater()
    /// CloudKit 同步可观测器：订阅镜像事件，喂 AppLogger + 给「同步 › iCloud 同步」行实时状态。
    let cloudKitSync: CloudKitSyncMonitor
    /// 普通偏好：本机 UserDefaults 为准，经 iCloud KVS 跨设备保底，局域网同步另按快照传输。
    let sharedPreferences: SharedPreferencesSync
    let lanSync: LANSyncCoordinator
    let forwardingCoordinator: ForwardingCoordinator
    /// 全局端口转发的「启动自动化」编排器（App 级，注入 Welcome 与全局转发窗口）。
    let globalForwarding: GlobalForwardingModel
    /// 应用级共享的 host-key 中转：启动序列与全局转发窗口共用一个，使首连主机的
    /// 信任弹窗能在任一可见窗口里解决 —— `.hostKeySheet` 同时挂在 Welcome（默认启动模式
    /// 常驻可见，承接启动期弹窗）与全局转发窗口（用户打开后亦可解决 / 重连）。
    let launchRelay: HostKeyChallengeRelay
    /// 命令行接口（本机 IPC）的两级门禁开关。进程 init 即接上 `ControlServer`，
    /// 因此无窗口后台模式也能提供 run/SFTP/转发。
    let controlSettings: ControlSettings
    let backgroundSettings = BackgroundServiceSettings()
    /// 跨窗口终端会话注册表 —— CLI 的 `terminals` / `terminal-read` / `terminal-send`
    /// 的枚举面（P3 才真正登记，先注入让接线一次到位）。
    let terminalRegistry: TerminalSessionRegistry
    /// 远控：配对过的手机接入本机已打开的终端。开关在 设置 › 远程控制，默认关闭。
    let remoteSettings: RemoteControlSettings
    let remoteServer: RemoteHostServer
    /// 从这台 Mac 去控制别的 Mac（「我的 Mac」窗口）。不改本机默认中继：它也是本机被控时注册的那台。
    let remoteMacs: RemoteMacDirectory
    /// 「我的设备」（设备组：你的设备各加入一次，之后互相认）。全 App 一个。
    let deviceGroupService: RemoteDeviceGroupService
    /// 别的设备想加入你的设备组时弹的输码面板。
    private let deviceGroupPrompt: RemoteDeviceGroupPrompt?
    /// 本机共享给被控 Mac 的文件夹：那台 Mac 终端里的程序可以经远控链路反过来读写它们。
    let remoteFileSharing: RemoteFileSharingStore
    /// 用户添加的 Provider 与它们的目标（欢迎窗口的 Provider 页、屏幕窗口、设置共用一份）。
    let providerDirectory: ProviderDirectory
    /// 添加 Provider 的进度放在 App 级：切走设置页、或从 `uterm://provider` 链接进来，等批准的那一步都还在。
    let providerEnrollment: ProviderEnrollment
    /// 配对审批面板。独立 NSPanel，无窗口的后台模式下也能弹。
    private let remotePairingPrompt: RemotePairingPrompt?
    private let remoteDesktopIndicator: RemoteDesktopIndicator?
    /// 本机程序操作配对过的 Mac 的屏幕：授权面板与指示条。
    private let controlScreenPanels: (ControlScreenGrantPanel, ControlScreenGrantIndicator)?
    let lockModel: AppLockModel
    let windows = AppWindows.shared
    /// 启动行为每个 app 进程只消费一次；显式重开 Welcome 时不再重复恢复会话。
    let startupBehaviorGate = StartupBehaviorGate()
    private let openWindow = AppWindowOpener()
    private var mainMenu: MainMenu?

    /// SwiftData 容器。`.automatic` 让已登录 iCloud 的设备后台持续镜像（保底通道）；
    /// 同网段下 LANSyncDataStore 再做一次手动的最小增量合并（快通道）。
    let modelContainer: ModelContainer

    /// 本机 IPC 服务端。`ControlSettings.observe` 按主开关起停它（起停都幂等）。
    private let controlServer = ControlServer()

    init() {
        WindowMoveBehavior.disableScreenLayoutAdjustment()
        // 「设置 › 外观 › 语言」写进 AppleLanguages 才对 Bundle 生效（下次启动）；同步过来的选择在这里补上。
        AppLanguage.applyStoredPreference()

        // 两端共用的启动引导第 1–4 步（CloudKit 订阅 → 容器 → 偏好 → 局域网发送端），顺序见 `AppBootstrap`。
        let core = AppBootstrap.startCore(lanRole: .sender, makeContainer: AppModelContainer.make)
        cloudKitSync = core.cloudKitSync
        modelContainer = core.modelContainer
        sharedPreferences = core.preferences
        lanSync = core.lanSync

        // uTerm 自己已有工作区/终端标签，禁用 macOS 把独立窗口再合并成系统 Tab。
        // 必须在创建任何窗口之前设置，才能阻止系统按用户偏好自动合并。
        NSWindow.allowsAutomaticWindowTabbing = false
        // Spec 1 之前的单份 workspace.json 已不再使用 —— 启动时清掉。
        WorkspaceStore.purgeLegacyWorkspaceFile()
        // M5 单 anthropic-api-key keychain 条目已被 AIProvider 多 key 取代——清掉旧条目。
        AgentKeychain.purgeLegacy()
        // 启动即应用主题，避免首帧用错外观闪一下。live 切换由 AppAppearanceSync 负责。
        let raw = UserDefaults.standard.string(forKey: DefaultsKey.appearancePreference) ?? ""
        NSApplication.shared.appearance = (AppearancePreference(rawValue: raw) ?? .system).nsAppearance
        // 启动引导第 5–6 步：应用锁（mac 缺键视作开，见 `AppLockPreference`）→ 拉共享偏好。
        // 锁屏遮罩与首次验证由各窗口上的 .appLockGate(lockModel) 驱动。
        let lock = AppBootstrap.finishCore(core)
        lockModel = lock

        let controlSettings = ControlSettings()
        let forwardingCoordinator = ForwardingCoordinator()
        let terminalRegistry = TerminalSessionRegistry()
        TerminalAttentionCenter.shared.start(registry: terminalRegistry)
        let globalForwarding = GlobalForwardingModel()
        let launchRelay = HostKeyChallengeRelay()
        self.controlSettings = controlSettings
        self.forwardingCoordinator = forwardingCoordinator
        self.terminalRegistry = terminalRegistry
        self.globalForwarding = globalForwarding
        self.launchRelay = launchRelay
        let remoteSettings = RemoteControlSettings()
        // 测试宿主不碰真实的 iCloud 钥匙串：它和正式版共用身份与设置，写进去会以正式版的名义同步出去。
        if !BackgroundLaunchMode.isRunningInTestHost {
            // 往主机上放东西（状态栏转接）之前的确认框。
            RemoteInstallConsentAlert.install()
        }
        let remoteServer = RemoteHostServer(registry: terminalRegistry,
                                            relayStore: BackgroundLaunchMode.isRunningInTestHost ? nil : RemoteRelayConfigStore(),
                                            relayUpdates: BackgroundLaunchMode.isRunningInTestHost ? .inert() : RemoteRelayUpdateMonitor(),
                                            desktopEnvironment: .live(settings: remoteSettings),
                                            relayRegistrationBlock: .current(
                                                isTestHost: BackgroundLaunchMode.isRunningInTestHost,
                                                isInstalled: AppInstallLocation.isCurrentInstalled,
                                                arguments: ProcessInfo.processInfo.arguments))
        remoteServer.desktopViewerMemory = RemoteDesktopViewerMemory(defaults: RemoteLocalState.defaults)
        remoteServer.onCustomPortSelected = { [remoteSettings] _, selected in remoteSettings.setCustomPort(selected) }
        remoteServer.internetAccessPolicy = { [remoteSettings] in remoteSettings.allowsInternetAccess($0) }
        remoteServer.grantInternetAccess = { [remoteSettings] in remoteSettings.internetDevices.insert($0) }
        remoteServer.vouchPolicy = { [remoteSettings] in remoteSettings.isDeviceVouchingEnabled }
        remoteServer.groupControllerPolicy = { [remoteSettings] in
            remoteSettings.isEnabled && remoteSettings.isDeviceVouchingEnabled
        }
        remoteServer.onDeviceVouched = { [localID = remoteServer.localID] in RemoteVouchNotifier.post($0, hostID: localID) }
        remoteServer.rdmaBridge = LocalShellService.shared.client
        self.remoteSettings = remoteSettings
        self.remoteServer = remoteServer
        let remoteMacs = RemoteMacDirectory(
            relayStore: BackgroundLaunchMode.isRunningInTestHost ? nil : RemoteRelayConfigStore(),
            adoptsRelayAsDefault: false)
        let remoteFileSharing = RemoteFileSharingStore()
        self.remoteMacs = remoteMacs
        self.remoteFileSharing = remoteFileSharing
        let providers = ProviderDirectory()
        self.providerDirectory = providers
        let enrollment = ProviderEnrollment(directory: providers)
        self.providerEnrollment = enrollment
        // 远控服务跑在常驻的远控进程里（App 更新、崩溃时远控连接不断）：配对审批框与被控指示条也由它显示。
        // 不能用时（开发构建、测试宿主、用户关了它的后台运行）照旧跑在 App 里。
        // 注册放到第一次要连时（远控打开时）：系统会提示「添加了后台项目」，没开远控的人不该看到。注册不上会退回 App 内服务。
        let usesRemoteHostAgent = RemoteHostAgentBridge.isEligible()
        let showsRemotePanels = !BackgroundLaunchMode.isRunningInTestHost && !usesRemoteHostAgent
        remotePairingPrompt = showsRemotePanels ? RemotePairingPrompt(server: remoteServer) : nil
        let deviceGroup = RemoteDeviceGroupService()
        self.deviceGroupService = deviceGroup
        deviceGroupPrompt = BackgroundLaunchMode.isRunningInTestHost ? nil : RemoteDeviceGroupPrompt(service: deviceGroup)
        remoteDesktopIndicator = showsRemotePanels ? RemoteDesktopIndicator(server: remoteServer) : nil
        // 命令行里的程序要看 / 操作配对过的 Mac 的屏幕：每次一问的面板与「正在操作」指示条。点「允许」时 uTerm 锁着就先解锁。
        let screenGrants = ControlScreenGrants()
        // 远端要终端时让掉了首验（`AppLockRemoteAccess`）：本人点 Dock、再次打开 uTerm 时补上。
        UTermLifecycleDelegate.onUserReopen = { Task { await lock.resumeDeferredInitialAuth() } }
        screenGrants.confirmUnlocked = {
            if !lock.isUnlocked { await lock.authenticate() }
            return lock.isUnlocked
        }
        controlScreenPanels = BackgroundLaunchMode.isRunningInTestHost
            ? nil : (ControlScreenGrantPanel(grants: screenGrants), ControlScreenGrantIndicator(grants: screenGrants))
        // 面板上点「允许并观看」：在本机开那台 Mac 的屏幕窗口旁观；授权结束时还在旁观的窗口随之关掉。
        screenGrants.onWatch = { RemoteDesktopWatchRouter.shared.watch(macID: $0) }
        screenGrants.onWatchEnded = { RemoteDesktopWatchRouter.shared.grantEnded(macID: $0) }

        // 一扇窗口都没有时命令行接口也要在。
        if !BackgroundLaunchMode.isRunningInTestHost {
            // 上次在帘幕期间退出（崩溃、强制退出）：把帘幕静音的输出设备恢复回去。
            RemoteCurtainMute.shared.restoreLeftovers()
            StartupMaintenance.run(container: modelContainer)
            // 技能链接直接指向 app 包内：升级后首次启动 / app 搬家后把旧链接改指过来，
            // 与命令行接口开没开无关（技能文档先读得到，接口没开时 utermctl 会照实报错）。
            SkillInstaller.reconcileOnLaunch()
            Self.startControlInterface(
                server: controlServer,
                settings: controlSettings,
                modelContainer: modelContainer,
                forwardingCoordinator: forwardingCoordinator,
                registry: terminalRegistry,
                relay: remoteServer,
                macs: ControlMacSessions(directory: remoteMacs, host: remoteServer, screenGrants: screenGrants),
                providers: ControlProviders(directory: providers, enrollment: enrollment)
            )
            LaunchForwardingBootstrap.start(
                modelContainer: modelContainer,
                model: globalForwarding,
                coordinator: forwardingCoordinator,
                relay: launchRelay
            )
            remoteServer.localShellOpener = .live(settings: remoteSettings, registry: terminalRegistry)
            remoteServer.consoleActions = .live(settings: remoteSettings)
            remoteServer.agentActions = .live(settings: remoteSettings, container: modelContainer)
            RemoteRegistrySessions.consoleCatalog = { [weak remoteSettings] in
                ConsoleRemote.catalog(allowed: remoteSettings?.isLocalShellEnabled ?? false)
            }
            RemoteRegistrySessions.chatAttentionCatalog = { [weak remoteSettings] in
                remoteSettings?.isLocalShellEnabled == true ? CodeTabChatHost.live.host.attentions : []
            }
            remoteServer.fileAccess = .live(settings: remoteSettings)
            remoteMacs.fileSharing = { [remoteFileSharing] macID in remoteFileSharing.access(for: macID) }
            remoteMacs.onForget = { [remoteFileSharing] macID in
                remoteFileSharing.removeAll(for: macID)
                RemoteScreenBridgeCoordinator.shared.forget(macID: macID, peerID: UUID(uuidString: macID))
            }
            let restoration: @MainActor () async -> Void = {
                // 后台唤起、还没露过界面：是远端要接回终端（App 自己在前台时一启动就接回，不走这里），别在这台 Mac 上弹
                // Touch ID，接回的窗口锁着也挂内容（`AppLockRemoteAccess`）。
                if BackgroundLaunchMode.shouldStartHidden, !UTermLifecycleDelegate.hasShownGUI {
                    AppLockRemoteAccess.shared.begin(lock)
                }
                await LocalShellRestorer.shared.finished()
                await SSHSessionRestorer.shared.finished()
            }
            remoteServer.sessionRestoration = restoration
            // 先接上远控进程再观察设置：观察会立刻回调一次，那时 `remoteServer.agent` 必须已经设好，否则 App 里也会开一份服务。
            let hostBridge = usesRemoteHostAgent ? RemoteHostAgentBridge(
                server: remoteServer, registry: terminalRegistry, settings: remoteSettings, restoration: restoration,
                transport: RemoteHostAgentBridge.production) : nil
            let applyRemoteSettings: @MainActor (RemoteControlSettings) -> Void = { settings in
                // 远控进程在服务时设置整份推给它；下面这些在 App 里的服务端上是空操作或转发。
                if let bridge = RemoteHostAgentBridge.current {
                    bridge.settingsChanged()
                    return
                }
                if settings.isEnabled { remoteServer.start(customPort: settings.customPort) } else { remoteServer.stop() }
                remoteServer.updateInternetAccess(enabled: settings.isEnabled && settings.isInternetEnabled,
                                                  keepAwake: settings.keepsAwakeForInternet)
                if !settings.isDesktopEnabled {
                    remoteServer.endDesktop(reason: String(localized: "Mac 上关闭了远程桌面"))
                    remoteServer.endComputerUse()
                }
                remoteServer.desktopSettingsChanged()
                if !settings.isDesktopAudioEnabled { remoteServer.endDesktopAudio(reason: String(localized: "Mac 上关闭了「允许传输声音」")) }
            }
            // 用户在系统设置里关掉了远控进程的后台运行：远控服务改回在 App 里跑（审批框与指示条也由 App 显示）。
            hostBridge?.onFallback = { [remoteServer, remoteSettings] in
                RemoteHostAgentBridge.current = nil
                RemoteHostAgentBridge.fallbackPanels = [RemotePairingPrompt(server: remoteServer),
                                                        RemoteDesktopIndicator(server: remoteServer)]
                applyRemoteSettings(remoteSettings)
            }
            RemoteHostAgentBridge.current = hostBridge
            hostBridge?.start()
            remoteSettings.observe(applyRemoteSettings)
            // 开发构建和装好的那份是同一个身份：它也连过去，对端会把键鼠、窗口交给它，鼠标就「过不去」了。
            if AppInstallLocation.actsAsThisMac(arguments: ProcessInfo.processInfo.arguments) {
                RemoteScreenBridgeCoordinator.shared.start(directory: remoteMacs, server: remoteServer)
            }
            let server = controlServer
            NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { _ in
                server.stop()
                MainActor.assumeIsolated {
                    // 帘幕要在这里同步收：断连接后的拆除是异步的，等不到它进程就退了。gamma 系统会自己复位，
                    // 扬声器的静音不会（只能等下次启动 restoreLeftovers）。
                    RemoteCurtain.shared.disable()
                    RemoteScreenBridgeCoordinator.shared.stop()
                    RemoteWindowProxyHub.shared.closeAll()
                    remoteServer.stop()
                    // 远控进程：更新时继续服务（宽限期内等新版本回来），用户退出时随之结束。
                    hostBridge?.depart(TerminalQuitPolicy.shared.isRelaunchingForUpdate ? .update : .quit)
                    TerminalQuitPolicy.shared.applicationWillTerminate()
                }
                Task { await ControlConnectionPool.shared.disconnectAll() }
            }
        }
    }

    /// 在 `NSApplication.run()` 之前：AppKit 启动时会往里补系统项。
    func installMainMenu(on app: NSApplication) {
        registerWindows()   // 「窗口」菜单列单实例窗口
        let mainMenu = MainMenu(updater: appUpdater)
        mainMenu.install(on: app)
        self.mainMenu = mainMenu
    }

    /// 接好各处的开窗口入口。启动时调用一次，后台唤起也一样：进程级 IPC、局域网同步与自动转发在 `init` 里已经启动。
    /// 返回 Dock 菜单。
    func installWindows() -> DockMenuController {
        windows.onFirstWindow = { [weak self] in
            // 推到下一轮：现在正开着第一扇窗口，接回终端、弹授权引导都会再开窗口。
            DispatchQueue.main.async { self?.startForegroundServices() }
        }
        return installWindowOpeners()
    }

    /// 有界面之后才做的事，第一扇窗口开出来时跑一次；后台唤起、一直没露过界面时不跑。
    private func startForegroundServices() {
        presentPermissionGuideIfNeeded()
        // 「我的设备」后台轮询：别的设备想加入时弹面板输码，推进本机的加入、补签与移除（登记本机也在这里）。
        // 这台 Mac 自己的被控端也交进去：组里的别的设备自动记成它的主控端（§7.3「组里的 Mac 互认」）。
        if !BackgroundLaunchMode.isRunningInTestHost {
            deviceGroupService.start(hosts: remoteMacs, localHost: remoteServer)
        }
        // 后台唤起时等界面露出来再接回（露出时 `revealForNewWindow` 也会调，两边都幂等）。
        LocalShellRestorer.shared.restoreIfNeeded()
        SSHSessionRestorer.shared.restoreIfNeeded()
        // bot：旧控制台迁过来，把还在 `agentd` 里跑着的接回来（不开窗口）。
        BotRuntime.shared.startIfNeeded()
        Task { await AgentdDaemon.shared.resumeIfRunning() }
        if ToloHost.isBundled, !BackgroundLaunchMode.isRunningInTestHost {
            Task {
                await ToloHost.shared.resume()
                try? await Task.sleep(for: .seconds(3)) // 让开 uTerm 自己启动的那一会儿。
                await ToloHost.shared.warmUp()
            }
        }
        ConsoleNotifier.shared.start()
    }

    /// 第一次启动（或引导加了新项之后的第一次启动）自动打开授权引导，只弹一次。
    private func presentPermissionGuideIfNeeded() {
        let defaults = UserDefaults.standard
        guard PermissionGuideWindow.shouldPresentAtLaunch(
            presentedRevision: defaults.integer(forKey: PermissionGuideWindow.presentedRevisionKey),
            startsHidden: BackgroundLaunchMode.shouldStartHidden,
            isTestHost: BackgroundLaunchMode.isRunningInTestHost
        ) else { return }
        defaults.set(PermissionGuideWindow.revision, forKey: PermissionGuideWindow.presentedRevisionKey)
        openWindow(id: PermissionGuideWindow.id)
    }

    /// 注册表、路由、恢复器和链接都不直接认识窗口，经这里装的闭包来开。
    private func installWindowOpeners() -> DockMenuController {
        let open = openWindow
        UTermLifecycleDelegate.openWelcome = { open(id: "welcome") }
        UTermLifecycleDelegate.openPairingLink = { [remoteMacs] invitation in
            remoteMacs.pendingInvitation = invitation
            open(id: "welcome")
        }
        UTermLifecycleDelegate.openGroupInvitation = { [deviceGroupService] invitation in
            deviceGroupService.pendingInvitation = invitation
            UserDefaults.standard.set(SettingsSection.remote.rawValue, forKey: SettingsTabSelection.key)
            open(id: SettingsWindow.id)
        }
        // 确认与核对码都在「Provider」页的管理面板里：欢迎窗看到 `needsAttention` 会切过去、打开它。
        UTermLifecycleDelegate.openProviderLink = { [providerEnrollment] endpoint in
            providerEnrollment.ask(endpoint: endpoint) { NSWorkspace.shared.open($0) }
            open(id: "welcome")
        }
        RemoteRelayUpdateMonitor.openSettings = {
            UTermLifecycleDelegate.showGUI()
            open(id: SettingsWindow.id)
        }
        RemoteDesktopWatchRouter.shared.openWindow = { open(value: $0) }
        terminalRegistry.openTerminal = { serverID in
            UTermLifecycleDelegate.revealForNewWindow()
            // 刚唤起时上次的终端窗口正在接回：等它们出来，标签才有窗口可进。
            await LocalShellRestorer.shared.windowsOpened()
            await SSHSessionRestorer.shared.windowsOpened()
            return TerminalWindowRouter.shared.openTab(serverID: serverID) { open(value: $0) }
        }
        terminalRegistry.openCLITerminal = { serverID in
            let windowID = UUID()
            let paneID = UUID()
            CLIBorrowedWindowFocus.shared.beginWindow(windowID: windowID)
            open(value: TerminalWindowID(id: windowID, serverID: serverID, firstPaneID: paneID, isStandaloneCLI: true))
            return paneID
        }
        let lock = lockModel
        terminalRegistry.openLocalShell = { directory, requester in
            // 远端要的：别在这台 Mac 上弹 Touch ID（Mac 前可能没有人，远端也按不了）。先让掉首验再露出界面——
            // 露出时接回的旧窗口也会挂上应用锁，它们一挂上就会去验。新窗口锁着也挂内容，shell 照起。
            if requester == .remote { AppLockRemoteAccess.shared.begin(lock) }
            UTermLifecycleDelegate.revealForNewWindow()
            return open.newLocalShell(directory: directory, forRemote: requester == .remote)
        }
        BotWindowRouter.shared.openWindow = { windowID in
            AppLockRemoteAccess.shared.admitIfActive(windowID.id)
            UTermLifecycleDelegate.revealForNewWindow()
            open(value: windowID)
        }
        ToloSSHHosts.container = modelContainer
        ToloServerWindowID.open = {
            UTermLifecycleDelegate.revealForNewWindow()
            open(value: $0)
        }
        ToloAppCall.openWelcome = { open(id: "welcome") }
        ToloAppCall.openSettings = { open(id: SettingsWindow.id) }
        ToloAppCall.openShell = { open.newLocalShell() }
        ToloHost.openWindow = {
            UTermLifecycleDelegate.revealForNewWindow()
            open(value: ToloWindowID())
        }
        // 点了 bot 的通知：打开 bot 窗口、选中它。
        ConsoleNotifier.openBot = { id in
            UTermLifecycleDelegate.revealForNewWindow()
            BotWindowRouter.shared.showBot(id)
        }
        AgentdSSHHost.didMake = { AgentChatNotifier.shared.watch($0.host, on: $1.uuidString) }
        AgentChatNotifier.openChat = { session, server in
            UTermLifecycleDelegate.revealForNewWindow()
            if server == nil { BotWindowRouter.shared.showChat(session) } else { OldSessionNotice.show() }
        }
        // 上次退出时留下的本机终端接回来。
        LocalShellRestorer.shared.install(openWindow: { windowID, firstPaneID in
            AppLockRemoteAccess.shared.admitIfActive(windowID)
            UTermLifecycleDelegate.revealForNewWindow()
            open(value: LocalShellWindowID(id: windowID, firstPaneID: firstPaneID))
        })
        let container = modelContainer
        SSHSessionRestorer.shared.install(
            knownServerIDs: {
                let profiles = (try? container.mainContext.fetch(FetchDescriptor<ServerProfile>())) ?? []
                return Set(profiles.map(\.id))
            },
            openWindow: { kind, windowID, serverID in
                AppLockRemoteAccess.shared.admitIfActive(windowID)
                UTermLifecycleDelegate.revealForNewWindow()
                if kind == TerminalWindowKind.workspace {
                    open(value: WorkspaceWindowID(id: windowID, serverID: serverID))
                } else {
                    open(value: TerminalWindowID(id: windowID, serverID: serverID))
                }
            })
        let context = modelContainer.mainContext
        // 不走 showGUI：它在没有窗口时会多开一个欢迎窗口。
        return DockMenuController(
            isLocked: { !lock.isUnlocked },
            recentServers: { DockMenuController.recentServers(in: context) },
            onOpenWelcome: {
                NSApp.activate(ignoringOtherApps: true)
                open(id: "welcome")
            },
            onNewLocalShell: {
                NSApp.activate(ignoringOtherApps: true)
                open.newLocalShellAskingFirst()
            },
            onOpenServer: { serverID in
                let descriptor = FetchDescriptor<ServerProfile>(predicate: #Predicate { $0.id == serverID })
                guard let profile = try? context.fetch(descriptor).first else { return }
                NSApp.activate(ignoringOtherApps: true)
                ServerWindowOpener.connect(profile, context: context, openWindow: open)
            })
    }

    /// 把命令行接口的开关接到服务端起停上。
    ///
    /// `observe` 设置后立刻回调一次，所以开关本来就是开的话这里就把服务端起起来了。
    /// `start()` 返回非 nil 表示**不会自愈**的启动失败（目前只有 socket 路径超过
    /// `sun_path` 上限），写进 `startupError` 让设置页显示出来。
    private static func startControlInterface(
        server: ControlServer,
        settings: ControlSettings,
        modelContainer: ModelContainer,
        forwardingCoordinator: ForwardingCoordinator,
        registry: TerminalSessionRegistry,
        relay: any ControlRelayManaging,
        macs: any ControlRemoteMacs,
        providers: ControlProviders
    ) {
        let handler = ControlHandler.shared
        handler.attach(ControlHandler.Dependencies(
            settings: settings,
            modelContainer: modelContainer,
            forwardingCoordinator: forwardingCoordinator,
            pool: ControlConnectionPool.shared,
            registry: registry,
            relay: relay,
            macs: macs,
            providers: providers
        ))
        settings.observe { settings in
            if settings.isEnabled {
                settings.startupError = server.start()
            } else {
                server.stop()
                settings.startupError = nil
                // 关掉主开关必须连 CLI 自己持有的连接一起松开：`ControlConnectionPool`
                // 与窗口无关，没有这一步的话 socket 关了、SSH 连接却还挂着。
                Task { await ControlConnectionPool.shared.disconnectAll() }
            }
        }
    }
}
