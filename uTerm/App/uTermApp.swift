import SwiftUI
import SwiftData
import AppKit

/// 入口在 `UTermEntryPoint`：CLI 按需唤起被设置拒绝时要在任何属性初始化（Sparkle、
/// CloudKit、SwiftData）之前退出。
struct uTermApp: App {
    @NSApplicationDelegateAdaptor(UTermLifecycleDelegate.self) private var lifecycleDelegate
    @AppStorage(DefaultsKey.appearancePreference)
    private var appearancePreferenceRaw: String = AppearancePreference.system.rawValue

    @AppStorage(DefaultsKey.appLanguage)
    private var appLanguageRaw: String = AppLanguage.system.rawValue

    /// `terminal-open` 需要从 App 层捕获开窗口动作（见 `installTerminalWindowOpener`）。
    @Environment(\.openWindow) private var openWindow

    @State private var appUpdater = AppUpdater()
    /// CloudKit 同步可观测器：订阅镜像事件，喂 AppLogger + 给「同步 › iCloud 同步」行实时状态。
    /// 声明处不给初值：`init` 里赋的才是启动引导真正订阅过的那一份（两处都写时声明处的值会赢）。
    @State private var cloudKitSync: CloudKitSyncMonitor
    /// 普通偏好：本机 UserDefaults 为准，经 iCloud KVS 跨设备保底，局域网同步另按快照传输。
    @State private var sharedPreferences: SharedPreferencesSync
    @State private var lanSync: LANSyncCoordinator
    @State private var forwardingCoordinator: ForwardingCoordinator
    /// 全局端口转发的「启动自动化」编排器（App 级，注入 Welcome 与全局转发窗口）。
    @State private var globalForwarding: GlobalForwardingModel
    /// 应用级共享的 host-key 中转：启动序列与全局转发窗口共用一个，使首连主机的
    /// 信任弹窗能在任一可见窗口里解决 —— `.hostKeySheet` 同时挂在 Welcome（默认启动模式
    /// 常驻可见，承接启动期弹窗）与全局转发窗口（用户打开后亦可解决 / 重连）。
    @State private var launchRelay: HostKeyChallengeRelay
    /// 命令行接口（本机 IPC）的两级门禁开关。进程 init 即接上 `ControlServer`，
    /// 因此无窗口后台模式也能提供 run/SFTP/转发。
    @State private var controlSettings: ControlSettings
    @State private var backgroundSettings = BackgroundServiceSettings()
    /// 跨窗口终端会话注册表 —— CLI 的 `terminals` / `terminal-read` / `terminal-send`
    /// 的枚举面（P3 才真正登记，先注入让接线一次到位）。
    @State private var terminalRegistry: TerminalSessionRegistry
    /// 远控：配对过的手机接入本机已打开的终端。开关在 设置 › 远程控制，默认关闭。
    @State private var remoteSettings: RemoteControlSettings
    @State private var remoteServer: RemoteHostServer
    /// 从这台 Mac 去控制别的 Mac（「我的 Mac」窗口）。不改本机默认中继：它也是本机被控时注册的那台。
    /// 声明处不给初值：`init` 里要传给 `ControlMacSessions` 并挂接共享文件夹，见 `cloudKitSync` 注释。
    @State private var remoteMacs: RemoteMacDirectory
    /// 「我的设备」（设备组：你的设备各加入一次，之后互相认）。全 App 一个。
    @State private var deviceGroupService: RemoteDeviceGroupService
    /// 别的设备想加入你的设备组时弹的输码面板。
    private let deviceGroupPrompt: RemoteDeviceGroupPrompt?
    /// 本机共享给被控 Mac 的文件夹：那台 Mac 终端里的程序可以经远控链路反过来读写它们。
    /// 声明处不给初值：`init` 里要闭入 `remoteMacs.fileSharing` / `onForget`。
    @State private var remoteFileSharing: RemoteFileSharingStore
    /// 用户添加的 Provider 与它们的目标（欢迎窗口的 Provider 页、屏幕窗口、设置共用一份）。
    @State private var providerDirectory: ProviderDirectory
    /// 添加 Provider 的进度放在 App 级：切走设置页、或从 `uterm://provider` 链接进来，等批准的那一步都还在。
    @State private var providerEnrollment: ProviderEnrollment
    /// 配对审批面板。独立 NSPanel，无窗口的后台模式下也能弹。
    private let remotePairingPrompt: RemotePairingPrompt?
    private let remoteDesktopIndicator: RemoteDesktopIndicator?
    /// 本机程序操作配对过的 Mac 的屏幕：授权面板与指示条。
    private let controlScreenPanels: (ControlScreenGrantPanel, ControlScreenGrantIndicator)?
    @State private var lockModel: AppLockModel
    /// 启动行为每个 app 进程只消费一次；显式重开 Welcome 时不再重复恢复会话。
    private let startupBehaviorGate = StartupBehaviorGate()
    /// 应用级服务（iCloud 同步监听 / 局域网同步 / 命令行接口 / 开窗入口）只安装一次。
    /// 挂在每个 Scene 上，谁先出现谁装 —— 见 `AppServicesGate` 的类型文档。
    private let appServicesGate = AppServicesGate()

    private var currentAppearance: AppearancePreference {
        AppearancePreference(rawValue: appearancePreferenceRaw) ?? .system
    }

    private var currentLocale: Locale? {
        (AppLanguage(rawValue: appLanguageRaw) ?? .system).locale
    }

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
        _cloudKitSync = State(initialValue: core.cloudKitSync)
        modelContainer = core.modelContainer
        _sharedPreferences = State(initialValue: core.preferences)
        _lanSync = State(initialValue: core.lanSync)

        // uTerm 自己已有工作区/终端标签，禁用 macOS 把独立窗口再合并成系统 Tab。
        // 必须在任何 Scene 创建 NSWindow 前设置，才能阻止系统按用户偏好自动合并。
        NSWindow.allowsAutomaticWindowTabbing = false
        // Spec 1 之前的单份 workspace.json 已不再使用 —— 启动时清掉。
        WorkspaceStore.purgeLegacyWorkspaceFile()
        // M5 单 anthropic-api-key keychain 条目已被 AIProvider 多 key 取代——清掉旧条目。
        AgentKeychain.purgeLegacy()
        // 启动即应用主题：读 UserDefaults（@AppStorage 此刻还不能保证可读 wrappedValue），
        // 写 NSApp.appearance，避免首帧用错外观闪一下。live 切换由 AppAppearanceSync 负责。
        let raw = UserDefaults.standard.string(forKey: DefaultsKey.appearancePreference) ?? ""
        NSApplication.shared.appearance = (AppearancePreference(rawValue: raw) ?? .system).nsAppearance
        // 启动引导第 5–6 步：应用锁（mac 缺键视作开，见 `AppLockPreference`）→ 拉共享偏好。
        // 锁屏遮罩与首次验证由各 Scene 上的 .appLockGate(lockModel) 驱动。
        let lock = AppBootstrap.finishCore(core)
        _lockModel = State(initialValue: lock)

        // App.init runs before SwiftUI installs State storage. Bootstrap with local
        // references, then give the same instances to the scenes through State.
        let controlSettings = ControlSettings()
        let forwardingCoordinator = ForwardingCoordinator()
        let terminalRegistry = TerminalSessionRegistry()
        TerminalAttentionCenter.shared.start(registry: terminalRegistry)
        let globalForwarding = GlobalForwardingModel()
        let launchRelay = HostKeyChallengeRelay()
        _controlSettings = State(initialValue: controlSettings)
        _forwardingCoordinator = State(initialValue: forwardingCoordinator)
        _terminalRegistry = State(initialValue: terminalRegistry)
        _globalForwarding = State(initialValue: globalForwarding)
        _launchRelay = State(initialValue: launchRelay)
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
        remoteServer.onCustomPortSelected = { [remoteSettings] _, selected in remoteSettings.setCustomPort(selected) }
        remoteServer.internetAccessPolicy = { [remoteSettings] in remoteSettings.allowsInternetAccess($0) }
        remoteServer.grantInternetAccess = { [remoteSettings] in remoteSettings.internetDevices.insert($0) }
        remoteServer.vouchPolicy = { [remoteSettings] in remoteSettings.isDeviceVouchingEnabled }
        remoteServer.groupControllerPolicy = { [remoteSettings] in
            remoteSettings.isEnabled && remoteSettings.isDeviceVouchingEnabled
        }
        remoteServer.onDeviceVouched = { [localID = remoteServer.localID] in RemoteVouchNotifier.post($0, hostID: localID) }
        remoteServer.rdmaBridge = LocalShellService.shared.client
        _remoteSettings = State(initialValue: remoteSettings)
        _remoteServer = State(initialValue: remoteServer)
        let remoteMacs = RemoteMacDirectory(
            relayStore: BackgroundLaunchMode.isRunningInTestHost ? nil : RemoteRelayConfigStore(),
            adoptsRelayAsDefault: false)
        let remoteFileSharing = RemoteFileSharingStore()
        _remoteMacs = State(initialValue: remoteMacs)
        _remoteFileSharing = State(initialValue: remoteFileSharing)
        let providers = ProviderDirectory()
        _providerDirectory = State(initialValue: providers)
        let enrollment = ProviderEnrollment(directory: providers)
        _providerEnrollment = State(initialValue: enrollment)
        // 远控服务跑在常驻的远控进程里（App 更新、崩溃时远控连接不断）：配对审批框与被控指示条也由它显示。
        // 不能用时（开发构建、测试宿主、用户关了它的后台运行）照旧跑在 App 里。
        // 注册放到第一次要连时（远控打开时）：系统会提示「添加了后台项目」，没开远控的人不该看到。注册不上会退回 App 内服务。
        let usesRemoteHostAgent = RemoteHostAgentBridge.isEligible()
        let showsRemotePanels = !BackgroundLaunchMode.isRunningInTestHost && !usesRemoteHostAgent
        remotePairingPrompt = showsRemotePanels ? RemotePairingPrompt(server: remoteServer) : nil
        let deviceGroup = RemoteDeviceGroupService()
        _deviceGroupService = State(initialValue: deviceGroup)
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

        // IPC must exist even when no SwiftUI scene is visible. The opener is installed later,
        // because `openWindow` is a scene environment action; all headless operations are ready now.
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
                // 后台唤起、开窗入口还没装上（窗口在视图出现前就藏起来了）：先露出界面，入口装上后才接得回终端。
                // 装上了的话不必：接回时有会话才开窗口（开窗口时会露出界面）。
                if BackgroundLaunchMode.shouldStartHidden, !LocalShellRestorer.shared.isInstalled {
                    UTermLifecycleDelegate.showGUI()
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

    /// 安装必须从 Scene 环境取得的开窗口入口。进程级 IPC、局域网同步与自动转发已经
    /// 在 init 启动；这里不承载后台服务 readiness。
    @MainActor
    private func bootstrapAppServices() {
        appServicesGate.install {
            installTerminalWindowOpener()
            presentPermissionGuideIfNeeded()
            // 「我的设备」后台轮询：别的设备想加入时弹面板输码，推进本机的加入、补签与移除（登记本机也在这里）。
            // 这台 Mac 自己的被控端也交进去：组里的别的设备自动记成它的主控端（§7.3「组里的 Mac 互认」）。
            if !BackgroundLaunchMode.isRunningInTestHost {
                deviceGroupService.start(hosts: remoteMacs, localHost: remoteServer)
            }
        }
    }

    /// 第一次启动（或引导加了新项之后的第一次启动）自动打开授权引导，只弹一次。
    @MainActor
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

    /// `terminal-open` 的开窗口入口：`TerminalWindowID` 只能在 Scene 环境里开，
    /// 所以把 App 层的 `openWindow` 捕成闭包塞进注册表（与 `WelcomeView.handleConfigDrop`
    /// 里 `let open = openWindow` 同款写法）。返回的是会话 id，会话要等它自己注册上来。
    @MainActor
    private func installTerminalWindowOpener() {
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
        // Code 窗口（每台主机一扇）。
        CodeWindowRouter.shared.openWindow = { windowID in
            AppLockRemoteAccess.shared.admitIfActive(windowID.id)
            UTermLifecycleDelegate.revealForNewWindow()
            open(value: windowID)
        }
        CodeWindowRouter.shared.openTerminalWindow = { windowID in
            UTermLifecycleDelegate.revealForNewWindow()
            open(value: windowID)
        }
        ToloSSHHosts.container = modelContainer
        ToloHost.openWindow = {
            UTermLifecycleDelegate.revealForNewWindow()
            open(value: ToloWindowID())
        }
        // 点了控制台的通知：打开这台 Mac 的 Code 窗口、选中那个控制台。
        ConsoleNotifier.openBot = { id in
            UTermLifecycleDelegate.revealForNewWindow()
            CodeWindowRouter.shared.showBot(id)
        }
        AgentdSSHHost.didMake = { AgentChatNotifier.shared.watch($0.host, on: $1.uuidString) }
        AgentChatNotifier.openChat = { session, server in
            UTermLifecycleDelegate.revealForNewWindow()
            CodeWindowRouter.shared.showChat(session, on: server.map(CodeWindowHost.server) ?? .local)
        }
        // 上次退出时留下的本机终端接回来。`open` 只能在 Scene 环境里拿到，所以在这里装；后台隐藏启动时等 GUI 打开。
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
        // 后台唤起时等界面露出来再接回；如果入口装上之前界面已经被要求露出（用户打开了 uTerm、远控要终端），现在就接回。
        if !BackgroundLaunchMode.shouldStartHidden || UTermLifecycleDelegate.hasShownGUI {
            LocalShellRestorer.shared.restoreIfNeeded()
            SSHSessionRestorer.shared.restoreIfNeeded()
        }
        // bot：旧控制台迁过来，把还在 `agentd` 里跑着的接回来（不开窗口）。
        BotRuntime.shared.startIfNeeded()
        Task { await AgentdDaemon.shared.resumeIfRunning() }
        if ToloHost.isBundled, !BackgroundLaunchMode.isRunningInTestHost { Task { await ToloHost.shared.resume() } }
        ConsoleNotifier.shared.start()
        let context = modelContainer.mainContext
        // 不走 showGUI：它在没有窗口时会多开一个欢迎窗口。
        lifecycleDelegate.dockMenu = DockMenuController(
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
    @MainActor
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

    var body: some Scene {
        // 服务器管理 —— 单实例 Welcome 窗口。自动出现在「窗口」菜单，可重开。
        // 主题由 AppAppearanceSync 驱动（colorScheme env + NSApp.appearance 两路），
        // 不挂 .preferredColorScheme——原因见 AppearancePreference 类型文档。
        Window("uTerm", id: "welcome") {
            WelcomeView(startupBehaviorGate: startupBehaviorGate)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                // 注入转发协调器 + 全局自启编排器 + 共享 host-key 中转。
                // 自动转发由 App init 触发，Welcome 只承接需要用户确认的 host-key sheet。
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
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        // 自绘扁平 chrome：隐藏系统标题栏，红绿灯浮在自绘 WelcomeTitleBar 上、内容铺到顶。
        // 否则系统暗夜标题栏（更浅的灰）盖在设计稿底色 UD.bg 之上 —— 即「chrome 还是系统默认
        // 暗夜配色」的根因。与 workspace / SFTP 窗口一致。
        .windowStyle(.hiddenTitleBar)
        .routesNewWindowToWelcome()
        .commands { BackgroundLifecycleCommands() }

        // 密钥管理 —— 单实例独立窗口（设计稿 keys.jsx）。从 Welcome 工具栏或
        // 新建服务器表单的「打开密钥管理…」用 openWindow(id:"keys") 打开。
        Window("密钥管理", id: "keys") {
            KeyManagerView()
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        // 同上：隐藏系统标题栏，让密钥管理窗口走自绘扁平 chrome（KeyManagerView 顶部自绘标题栏）。
        .windowStyle(.hiddenTitleBar)
        .routesNewWindowToWelcome()

        Window("分组管理", id: "groups") {
            GroupsManagerView()
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        .windowStyle(.hiddenTitleBar)
        .routesNewWindowToWelcome()

        // 设置 · 安全 的「已知主机指纹 › 打开…」用 openWindow(id:"known-hosts") 打开。
        Window("已知主机指纹", id: "known-hosts") {
            KnownHostsManagerView()
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        .windowStyle(.hiddenTitleBar)
        .routesNewWindowToWelcome()

        Window("导入 SSH 配置", id: "import") {
            SSHConfigImportView()
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        .windowStyle(.hiddenTitleBar)
        .routesNewWindowToWelcome()

        // 工作区窗口 —— 每个绑定一台服务器，可多实例。
        WindowGroup(for: WorkspaceWindowID.self) { $windowID in
            WorkspaceWindowView(windowID: windowID)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel, mountsContentWhileLocked: AppLockRemoteAccess.shared.mountsWhileLocked(windowID?.id))
                .environment(forwardingCoordinator)
                .environment(controlSettings)
                .environment(terminalRegistry)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        // 自绘 Cursor 式标题栏：隐藏系统标题栏（红绿灯浮在内容上、内容铺满到顶），
        // 标题栏内容由 WorkspaceTitleBar 自绘。比在 NSWindow 上手动设
        // titlebarAppearsTransparent 可靠 —— 后者在 SwiftUI WindowGroup 下不稳定，
        // 会被系统不透明标题栏盖住（user 实测）。
        .windowStyle(.hiddenTitleBar)
        // 不挂 .windowResizability(.contentMinSize)：macOS 26 实测它把窗口
        // 整个禁止 resize（cursor 都不显示），跟文档说的"只限制 min"不符。
        // 单独写 .frame(minWidth:) on view body 已经能把 contentMinSize 推到
        // AppKit（已 probe 验证 NSWindow.contentMinSize=(1280, 772)），不必加这条。
        .routesNewWindowToWelcome()
        .commands {
            // 所有工作区级快捷键的唯一注册点 —— 工具栏按钮不再挂 .keyboardShortcut，
            // 避免双重注册导致的双触发 no-op（Fix #4 + #10）。
            CommandGroup(after: .newItem) {
                Button("新建终端标签页") {
                    NotificationCenter.default.post(name: .newTerminalTab, object: nil)
                }
                .keyboardShortcut("t", modifiers: .command)
            }
            // ⌘S 保存预览区当前 tab。Spec 2A §3 / T18。
            CommandGroup(after: .saveItem) {
                Button("保存") {
                    NotificationCenter.default.post(name: .savePreviewBuffer, object: nil)
                }
                .keyboardShortcut("s", modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Button("向下分屏") {
                    NotificationCenter.default.post(name: .splitFocusedPaneVertical, object: nil)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Button("向右分屏") {
                    NotificationCenter.default.post(name: .splitFocusedPaneHorizontal, object: nil)
                }
                .keyboardShortcut("d", modifiers: .command)

                Divider()

                Button("显示/隐藏文件") {
                    NotificationCenter.default.post(name: .toggleLeftSidebar, object: nil)
                }
                .keyboardShortcut("1", modifiers: [.command, .option])

                Button("显示/隐藏 Agent") {
                    NotificationCenter.default.post(name: .toggleRightInspector, object: nil)
                }
                .keyboardShortcut("2", modifiers: [.command, .option])
            }
        }

        // SFTP 独立窗口 —— 每个绑定一台服务器的纯文件浏览器，可多实例。
        WindowGroup(for: SFTPWindowID.self) { $sftpID in
            SFTPWindowView(windowID: sftpID)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        // 同工作区窗口：隐藏系统标题栏，红绿灯浮在标题栏的标签条（TerminalWindowTabBar）上、内容铺到顶。
        // 这一句是关键修复 —— 仅靠 WorkspaceWindowChrome 的 NSWindow.titlebarAppearsTransparent
        // 在 SwiftUI WindowGroup 下不稳定，会被系统不透明标题栏盖住（即「自定义 header 被遮挡」）。
        .windowStyle(.hiddenTitleBar)
        .routesNewWindowToWelcome()

        // 终端窗口 —— SSH 标签、本机 shell 标签与配对的 Mac 的标签混在标题栏的一条标签条上（同浏览器），标签里可分屏，可多实例。
        // SSH 标签复用 WorkspaceModel 的会话 + Agent，但不含 SFTP 侧栏 / 预览区；本机 shell 由不带沙盒的辅助进程起。
        WindowGroup(for: TerminalWindowID.self) { $termID in
            TerminalWindowView(windowID: termID)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel, mountsContentWhileLocked: AppLockRemoteAccess.shared.mountsWhileLocked(termID?.id))
                .background(CLIBorrowedWindowProbe(windowID: termID?.id))
                .environment(forwardingCoordinator)
                .environment(controlSettings)
                .environment(terminalRegistry)
                .environment(remoteMacs)
                .environment(providerDirectory)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        .windowStyle(.hiddenTitleBar)
        // 默认尺寸足够容纳 Agent 空状态（分组示例）不出现滚动；用户可自由缩放。
        .defaultSize(width: 1000, height: 720)
        // 不用系统的窗口恢复：会话的真值在 holder 里，由 `SSHSessionRestorer` / `LocalShellRestorer` 接回（两边按同一个
        // 窗口 id 开窗口，落到同一个窗口里）。系统恢复的窗口里值可能是空的，还原出来是没有标签的空窗口；已关闭的会话也会
        // 被它按旧 id 新开。
        .restorationBehavior(.disabled)
        .routesNewWindowToWelcome()

        // 一台远程 Mac 的文件一个窗口：SFTP 窗口的那套浏览器，文件走远控链路，与终端窗口共用连接。
        WindowGroup(for: RemoteMacFilesWindowID.self) { $macID in
            RemoteMacFilesWindowView(windowID: macID)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .environment(remoteMacs)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 980, height: 620)
        .restorationBehavior(.disabled)
        .routesNewWindowToWelcome()

        // Code 窗口：每台主机一扇（本机、一台 SSH 主机、一台配对的 Mac），里面是那台主机编码工具的会话，没有标签条。
        // 会话由 `agentd` 跑，不随窗口走；重启后不替用户打开它。
        WindowGroup(for: CodeWindowID.self) { $codeID in
            CodeWindowView(windowID: codeID)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel, mountsContentWhileLocked: AppLockRemoteAccess.shared.mountsWhileLocked(codeID?.id))
                .environment(forwardingCoordinator)
                .environment(controlSettings)
                .environment(terminalRegistry)
                .environment(remoteMacs)
                .environment(providerDirectory)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 760)
        .restorationBehavior(.disabled)
        .routesNewWindowToWelcome()

        // 内嵌的 Tolo：只有一扇；包里带着它才有入口。网页归 `ToloHost` 所有，关窗口、上锁都不丢没写完的。
        WindowGroup(for: ToloWindowID.self) { _ in
            ToloWindowView(host: .shared)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .bootstrapsAppServices(bootstrapAppServices)
        } defaultValue: { ToloWindowID() }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .restorationBehavior(.disabled)
        .routesNewWindowToWelcome()

        // Claude 历史会话：只剩老版本配对的 Mac（不报 Code）还开它，一台主机一个目录一个窗口。内容只读、只在内存里。
        WindowGroup(for: ClaudeHistoryWindowID.self) { $historyID in
            ClaudeHistoryWindowView(windowID: historyID)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .environment(terminalRegistry)
                .environment(remoteMacs)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 720)
        .restorationBehavior(.disabled)
        .routesNewWindowToWelcome()

        // 一台远程 Mac 的屏幕一个窗口：黑底、一条细工具栏，和手机上的远程桌面一样，与终端窗口共用连接。
        WindowGroup(for: RemoteDesktopWindowID.self) { $macID in
            RemoteDesktopWindowView(windowID: macID)
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .environment(remoteMacs)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 840)
        .restorationBehavior(.disabled)
        .routesNewWindowToWelcome()

        // Provider 的一个目标一个窗口：黑底、一条细栏，同远程 Mac 的屏幕窗口。
        WindowGroup(for: ProviderViewerWindowID.self) { $windowID in
            ProviderViewerWindow(windowID: windowID)
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .environment(providerDirectory)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 780)
        .restorationBehavior(.disabled)
        .routesNewWindowToWelcome()

        // Provider 的一个目标的文件一个窗口：同远程 Mac 的文件窗口，文件走目标的文件通道。
        WindowGroup(for: ProviderFilesWindowID.self) { $windowID in
            ProviderFilesWindowView(windowID: windowID)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .environment(providerDirectory)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 980, height: 620)
        .restorationBehavior(.disabled)
        .routesNewWindowToWelcome()

        // 一台远程 Mac 的网络诊断：各条路逐一测，看实际会走哪条。
        WindowGroup(for: RemoteDiagnosticsWindowID.self) { $windowID in
            RemoteDiagnosticsWindowView(windowID: windowID)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .environment(remoteMacs)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 640, height: 720)
        .restorationBehavior(.disabled)
        .routesNewWindowToWelcome()

        // 端口转发独立窗口 —— 每个绑定一台服务器的转发规则管理器，可多实例。
        WindowGroup(for: PortForwardWindowID.self) { $pfID in
            PortForwardWindowView(windowID: pfID)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .environment(forwardingCoordinator)
                .environment(controlSettings)
                .environment(terminalRegistry)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        .windowStyle(.hiddenTitleBar)
        .routesNewWindowToWelcome()

        // 全局端口转发 —— 单实例跨主机统一管理面 + 应用级自启编排。从 Welcome 工具栏
        // 「全局转发」或命令面板用 openWindow(id:"global-forwarding") 打开。与单主机端口转发
        // 窗口共享同一份规则（SwiftData）与 forwardingCoordinator 运行态。
        Window("全局端口转发", id: "global-forwarding") {
            GlobalForwardingWindowView()
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .environment(forwardingCoordinator)
                .environment(globalForwarding)
                .environment(launchRelay)
                .environment(controlSettings)
                .environment(terminalRegistry)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 760, height: 620)
        .routesNewWindowToWelcome()

        // 并行执行窗口 —— 一条快捷命令在其绑定的多台服务器上「广播」执行，可多实例
        //（按 commandID 去重）。Shell 广播网格 / AI 自然语言自愈两视图，标题栏可切。
        WindowGroup(for: ParallelRunWindowID.self) { $parallelID in
            ParallelRunWindowView(windowID: parallelID)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .modelContainer(modelContainer)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 720)
        .routesNewWindowToWelcome()

        // 设置窗口（⌘,）—— AI provider 等配置面板。
        // 用普通 Window 而非 macOS `Settings` 场景：后者不可靠地忽略
        // `.windowStyle(.hiddenTitleBar)`、始终画系统标题栏，自绘 chrome 盖不住。
        // 普通 Window + hiddenTitleBar 与 Welcome / Keys / Groups 同构，
        // WorkspaceWindowChrome 才能真正接管标题栏。⌘, 由 SettingsWindowCommands 重绑。
        Window("设置", id: SettingsWindow.id) {
            SettingsView()
                .modelContainer(modelContainer)
                .environment(lanSync)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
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
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 940, height: 640)   // 初始尺寸（侧栏 200 + 内容列 640 + 边距）；内容用 minHeight 铺满，避免底部露出浅色窗底
        .routesNewWindowToWelcome()
        .commands {
            AppInfoCommands(appUpdater: appUpdater)
            SettingsWindowCommands()
        }

        // 授权引导 —— 系统权限集中在一处说明与授权。第一次启动自动弹一次，之后从「uTerm › 授权引导…」打开。
        Window("授权引导", id: PermissionGuideWindow.id) {
            PermissionGuideView()
                .environment(appUpdater)
                .environment(controlSettings)
                .environment(backgroundSettings)
                .environment(remoteSettings)
                .environment(remoteServer)
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
                .appLockGate(lockModel)
                .bootstrapsAppServices(bootstrapAppServices)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .routesNewWindowToWelcome()

        #if DEBUG
        // 仅 DEBUG：Tweaks 调试窗口 + 顶部「Debug」菜单（⌃⌘T 打开）。
        // 不挂 .appLockGate / .modelContainer —— 调试窗口免锁，且不直接查询 SwiftData。
        Window("Tweaks", id: "tweaks") {
            TweaksWindow()
                .modifier(AppAppearanceSync(preference: currentAppearance))
                .modifier(LocaleOverride(locale: currentLocale))
                .modifier(TitlebarDragRegion())
        }
        .windowStyle(.hiddenTitleBar)
        .routesNewWindowToWelcome()
        .commands { DebugCommands() }
        #endif
    }
}

/// 应用级服务（局域网同步、命令行接口、`terminal-open` 的开窗入口）的
/// **一次性**安装闸门。
///
/// 这三样原本只挂在 Welcome 窗的 `.task` 里，而 Welcome 窗**不一定出现**：
/// 启动行为设成「上次会话 / 上次主机」时它会被 dismiss，macOS 恢复窗口状态时也
/// 可能只恢复工作区 / 终端窗口。那些情况下 `ControlSettings.observe` 从来没装上，
/// 用户在设置里打开命令行开关**什么都不发生、也没有任何报错**。
///
/// 改成挂在每个 Scene 的根视图上（`bootstrapsAppServices`），谁先出现谁装，
/// 由这个闸门保证只跑一次。
@MainActor
final class AppServicesGate {
    private(set) var hasInstalled = false

    /// 幂等安装：第一次真跑 `body` 并返回 true，之后一律 no-op 并返回 false。
    @discardableResult
    func install(_ body: () -> Void) -> Bool {
        guard !hasInstalled else { return false }
        hasInstalled = true
        body()
        return true
    }
}

private extension View {
    /// 应用级服务的启动钩子。挂在**每个** Scene 的根视图上，幂等性由
    /// `AppServicesGate` 负责，不要在这里再加条件。
    func bootstrapsAppServices(_ run: @escaping @MainActor () -> Void) -> some View {
        task { run() }
    }
}
