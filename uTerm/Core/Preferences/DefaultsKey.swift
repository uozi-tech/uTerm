import Foundation

/// 全部 `UserDefaults` / `@AppStorage` / iCloud KVS 键名的唯一出处（iOS 与 macOS 共用一份）。
///
/// 不叫 `PreferenceKey`：那会在本模块里遮住 SwiftUI 的 `PreferenceKey` 协议。
///
/// **字符串值一个字都不能改**：已安装用户的设置就存在这些键下，跨设备同步（iCloud KVS、
/// 局域网快照）也按键名对齐——改了等于把用户设置清零、并让两端各说各话。
/// `DefaultsKeyTests` 把每个值钉死；`DefaultsKeyLintTests` 拦生产代码里新写的裸
/// `@AppStorage("…")`。新增键加在这里，再在用到的地方引用常量。
///
/// 两端共用同名设置时就是**同一个键**（如 `activeProviderID`、`agentSafety`、`appearancePreference`），
/// 默认值有意不同的见各常量注释（目前只有 `requireAuthAtLaunch`）。
nonisolated enum DefaultsKey {

    // MARK: - 跨设备同步（`SharedPreferencesSync` 的清单，iCloud KVS + 局域网）

    static let appearancePreference = "appearancePreference"
    static let appLanguage = "appLanguage"
    /// 读写在 UDesignKit 的 `AccentState`（共享包），这里只供同步清单引用。
    static let accentColor = "accentColor"
    static let startupBehavior = "startupBehavior"
    static let restoreTerminalSession = "restoreTerminalSession"
    /// 编辑远程文件后自动写回主机（默认开）。
    static let editorAutoSave = "editorAutoSave"
    /// Markdown 标签看预览还是源码（`MarkdownViewMode` 的 rawValue）。
    static let markdownViewMode = "markdownViewMode"
    static let sshConnectTimeout = "sshConnectTimeout"
    static let sshHostKeyPolicy = "sshHostKeyPolicy"
    static let logLevel = "logLevel"
    static let sftpMaxConcurrentTransfers = "sftpMaxConcurrentTransfers"
    static let terminalCursorShape = "terminalCursorShape"
    static let terminalCursorBlink = "terminalCursorBlink"
    static let terminalScrollback = "terminalScrollback"
    static let terminalCopyOnSelect = "terminalCopyOnSelect"
    /// Agent 里选中的模型服务（两端同一个键，空串 = 没选过）。
    static let activeProviderID = "activeProviderID"
    /// 「自然语言 → 执行」信任档位（两端同一个键）。
    static let agentSafety = "agentSafety"
    static let globalForwardingLaunchAtAppStart = "globalForwarding.launchAtAppStart.enabled"
    static let chatRetentionDays = "chatRetentionDays"

    /// iOS 早期版本的私有键，启动时由 `SharedPreferencesSync` 迁到 `activeProviderID` / `agentSafety` 后删除。
    static let legacyMobileAgentActiveProviderID = "mobileAgentActiveProviderID"
    static let legacyMobileAgentSafety = "mobileAgentSafety"

    /// 每个同步键的修改时间戳存在 `前缀 + 键名` 下（本机 UserDefaults 与 iCloud KVS 各一份）。
    static let syncModifiedPrefix = "lanSync.preferenceModified."

    // MARK: - 本机设置（刻意不跨设备同步）

    /// 「启动时要求验证身份」。缺键默认值**两端有意相反**：mac 开、iOS 关，见 `AppLockPreference.defaultValue`。
    static let requireAuthAtLaunch = "requireAuthAtLaunch"
    static let terminalQuitBehavior = "terminalQuitBehavior"
    /// 隐藏开关，没有这个键 = 关：新终端经终端管家起，见 `TerminalKeeperPreference`。
    static let terminalUsesKeeper = "terminalUsesKeeper"
    /// uTerm 启动时，有定时任务或聊天渠道开着就拉起内嵌的 Tolo。没有这个键 = 开。
    static let toloStartsByItself = "toloStartsByItself"
    /// 上次打开 Tolo 窗口的时间：最近用过才在 uTerm 启动后先准备好。
    static let toloLastOpened = "toloLastOpened"
    /// 内嵌的 Tolo 能不能用 SSH 主机（试验，缺省关），和用着的主机在它那里登记成了哪台电脑。只存本机。
    static let toloUsesSSHHosts = "toloUsesSSHHosts"
    static let toloSSHHosts = "toloSSHHosts"
    static let toloServers = "toloServers"
    static let settingsTabSelection = "settingsTabSelection"
    static let trueColorOfferDismissedHosts = "trueColorOfferDismissedHosts"
    /// 同意过用 SHA-1 时代的旧算法连的主机（`host:port` 的字符串数组，`LegacyAlgorithmConsent`）。只存本机。
    static let sshLegacyAlgorithmHosts = "ssh.legacyAlgorithmHosts"
    /// 往主机上放东西（会话保持进程、状态栏转接）的回答，`[「东西|主机」: 同不同意]`（`RemoteInstallConsentStore`）。只存本机。
    static let remoteInstallConsent = "remoteInstall.consent"
    static let externalOpenAppByExtension = "externalOpen.appByExtension"
    static let permissionGuidePresentedRevision = "permissionGuide.presentedRevision"

    static let localShellKeepsLANConnections = "localShellKeepsLANConnections"
    static let localShellRecentDirectories = "localShell.recentDirectories"
    /// 历史会话列表的分组方式（`AgentHistoryGrouping` 的原始值）。只存本机。
    static let agentHistoryGrouping = "agentHistory.grouping"
    /// 历史会话列表「显示」里勾的工具（`AgentHistoryTool` 的原始值，逗号分隔；空串 = 全部）。只存本机。
    static let agentHistoryShownTools = "agentHistory.shownTools"
    /// 历史会话列表里置顶的会话：主机 → 有序的（工具 + 会话 ID、置顶时间），JSON（`AgentHistoryPins`）。
    /// 不存标题、路径、对话内容。不在 `SharedPreferencesSync` 的清单里：由 `AgentHistoryPinsSync` 按主机合并后
    /// 经 iCloud KVS 同步（KVS 里用同一个键名），不走局域网。
    static let agentHistoryPinnedSessions = "agentHistory.pinnedSessions"
    /// 上面每台主机的置顶最后一次改动的时间：主机 → 时间，JSON。同步按它逐台主机挑新的那份；全取消了也留着（别的设备据此删掉）。
    static let agentHistoryPinnedSessionsModified = "agentHistory.pinnedSessionsModified"
    /// 会话总览里看过哪些结果、标了哪些已解决：主机 → （工具 + 会话 ID → 时间），JSON（`AgentOverviewMarks`）。只存本机。
    static let agentOverviewMarks = "agentOverview.marks"
    /// 从什么时候开始记「看过」：在这之前的结果都算看过。只存本机。
    static let agentOverviewSince = "agentOverview.since"
    /// macOS：Code 右侧面板开没开、各个标签多宽（`CodePanelModel`）。只存本机。
    static let codePanelOpen = "codePanel.open"
    static let codePanelSessionsWidth = "codePanel.width.sessions"
    static let codePanelProcessWidth = "codePanel.width.process"
    static let codePanelFilesWidth = "codePanel.width.files"
    static let codePanelChatWidth = "codePanel.width.chat"
    /// macOS：每个项目、bot 在右侧面板里开着哪些标签（`CodePanelArchive`，JSON）。只存本机。
    static let codePanelTabs = "codePanel.tabs"
    /// Code 标签页新开会话上一次用的编码工具（`AgentHistoryTool` 的原始值）。只存本机，不进同步。
    static let codeNewSessionTool = "code.newSessionTool"
    /// macOS：在 Code 里经 `agentd` 跑过的会话 ID（`AgentChatLedger`）。只存本机，不存标题与内容。
    static let codeChatSessions = "code.chatSessions"
    /// Code 里各个项目上次选的审批方式（`AgentApprovalChoices`）。只存本机。
    static let codeApprovalChoices = "code.approvalChoices"
    /// iOS 键盘条面板里的启动命令 / 提示词 / 斜杠命令（`TerminalPhrases` 的 JSON，空串 = 默认值）。
    static let terminalKeyBarPhrases = "terminalKeyBar.phrases"

    static let controlEnabled = "control.enabled"
    static let controlAllowMutations = "control.allowMutations"
    static let controlLinkToLocalBin = "control.linkToLocalBin"
    /// 允许命令行 `run --sudo` 的主机（`ServerProfile.id` 的字符串数组）。只存本机、不进同步：
    /// 「这台 Mac 上的命令行可以替我输 sudo 密码」是按设备给的授权，不该经 iCloud 带到别的设备。
    static let controlSudoHosts = "control.sudoHosts"

    static let backgroundLaunchAtLogin = "background.launchAtLogin"
    static let backgroundAllowOnDemandLaunch = "background.allowOnDemandLaunch"

    static let remoteEnabled = "remote.enabled"
    static let remoteCustomPort = "remote.customPort"
    static let remoteDesktopEnabled = "remote.desktopEnabled"
    /// macOS：允许手机远程解锁锁屏并进入帘幕模式（需在远程桌面之上单独开）。
    static let remoteDesktopUnlockEnabled = "remote.desktopUnlockEnabled"
    /// macOS：看桌面时允许把声音传到手机。
    static let remoteDesktopAudioEnabled = "remote.desktopAudioEnabled"
    /// macOS：帘幕模式改过静音的输出设备与原值（崩溃后下次启动据此恢复）。只在本机，不同步。
    static let remoteCurtainMutedOutputs = "remote.curtainMutedOutputs"
    /// iOS：看桌面时要声音的 Mac（设备 ID）。
    static let remoteDesktopAudioMacs = "remote.desktopAudioMacs"
    static let remoteLocalShellEnabled = "remote.localShellEnabled"
    /// macOS：「本机终端与远程桌面默认开」这次默认值变更处理过了（老用户没动过的两项已写成关）。只在本机。
    static let remoteCapabilityDefaultsMigrated = "remote.capabilityDefaultsMigrated"
    /// 打开 Provider 的可控制会话之前不做本机验证（默认做）。只在本机，不同步。
    static let providerSkipsLocalConfirm = "provider.skipsLocalConfirm"
    /// macOS：本机（主控端）共享给各台被控 Mac 的文件夹（JSON：Mac 的 id → 路径与读写权限）。只在本机，不同步。
    static let remoteSharedFolders = "remote.sharedFolders"
    static let remoteDeviceID = "remote.deviceID"
    /// macOS：允许经公网（中继 / 打洞）接入。
    static let remoteInternetEnabled = "remote.internetEnabled"
    /// macOS：允许经公网接入的设备 ID。
    static let remoteInternetDevices = "remote.internetDevices"
    /// macOS：开着公网接入时保持唤醒。
    static let remoteKeepAwakeForInternet = "remote.keepAwakeForInternet"
    /// macOS：允许已配对的设备为它主人的其它设备开通（担保，默认开）。
    static let remoteDeviceVouching = "remote.deviceVouching"
    /// iOS：只走公网（网络诊断）。
    static let remoteInternetOnly = "remote.internetOnly"
    /// iOS：网络诊断的记录、备注、轮数与测试项。
    static let remotePathMatrixLog = "remote.pathMatrixLog"
    static let remoteIceProbeNote = "remote.iceProbeNote"
    static let remotePathMatrixRounds = "remote.pathMatrixRounds"
    /// 不测的路（存「跳过哪些」而不是「测哪些」：以后加了新路，默认就会测）。
    static let remotePathMatrixSkippedModes = "remote.pathMatrixSkippedModes"
    /// 最近 20 次建连的时间线（本机诊断数据，不同步）。
    static let remoteConnectTraces = "remote.connectTraces"
    /// 按网络类型记的最近几次打洞成败，决定下次等直连多久（本机，不同步）。
    static let remoteDirectOutcomes = "remote.directOutcomes"
    /// 按屏幕大小记的上次开屏实际要的画面尺寸，点「查看并控制屏幕」时就能开流（本机，不同步）。
    static let remoteDesktopRequestSizes = "remote.desktopRequestSizes.settled"
    /// macOS（被控端）：每台配对设备上次开屏要的画面，连上来时据此预建虚拟屏（`RemoteDesktopViewerMemory`，本机，不同步）。
    static let remoteDesktopViewerSizes = "remote.desktop.viewerSizes"
    /// iOS：用户点过「控制我的 Mac」之后才在启动时浏览（要「本地网络」授权）。
    static let remoteBrowseActivated = "remote.browseActivated"
    /// iOS：远程桌面里手机键盘上次用的输入语言（`KeyboardLanguageMemory`）。
    static let remoteDesktopKeyboardLanguage = "remote.desktop.keyboardLanguage"
    /// macOS：控制另一台 Mac 时把系统快捷键（⌘Tab、⌘空格、⌘W…）也发过去。
    static let remoteDesktopSendSystemShortcuts = "remote.desktop.sendSystemShortcuts"
    /// 远程桌面的性能 HUD 用完整版（曲线加明细）还是简单版（一行）。
    static let remoteDesktopStatsExpanded = "remote.desktop.statsExpanded"
    /// 远程桌面的性能 HUD 拖到了画面的哪里（`RemoteDesktopHUDPosition`）；没拖过就没有。
    static let remoteDesktopHUDPosition = "remote.desktop.hudPosition"
    /// 操作手机类目标时悬浮快捷操作按钮停在哪里（`RemoteDesktopHUDPosition`）。
    static let remoteDesktopAssistPosition = "remote.desktop.assistPosition"
    /// macOS：独立投影单窗口时默认使用无边框 1:1 原生窗口模式（去掉 uTerm 顶栏与双红绿灯，支持双向实时缩放）。
    static let remoteDesktopNativeWindowMode = "remote.desktop.nativeWindowMode"
    /// macOS：从窗口选择器新开独立 App 窗口时，默认以独立 Dock 图标与 ⌘Tab 代理 App（`uTermWindowProxy.app`）启动。
    static let remoteDesktopIndependentDockApp = "remote.desktop.independentDockApp"
    /// 独立窗口里关了声音的远端 App（Bundle ID，没有时是 App 名）；默认都开着。
    static let remoteWindowMutedApps = "remote.desktop.mutedWindowApps"
    /// macOS：双机跨屏拖拽窗口配置表（JSON：`peerDeviceID` → `RemoteScreenBridgeConfig`）。只存本机，不同步。
    static let remoteScreenBridgeConfigs = "remote.desktop.screenBridgeConfigs"
    /// macOS：不许用它的键鼠操作本机的那些 Mac（设备 ID 数组）；没列进来的都允许。只存本机、只在本机界面上改，绝不从对端同步。
    static let remoteScreenBridgePointerBlocked = "remote.desktop.screenBridgePointerBlocked"
    /// macOS：此刻停泊在屏幕外、借给对端的窗口与它们的原位（`RemoteScreenBridgeLedger`）。进程没来得及放回去时，下次启动据此找回。
    static let remoteScreenBridgeParkedWindows = "remote.desktop.screenBridgeParkedWindows"
    /// iOS：远程桌面只看一个窗口时，请 Mac 把那个窗口调成手机画布的大小（默认开）。
    static let remoteDesktopFitWindow = "remote.desktop.fitWindow"
    /// iOS：调窗口大小时字要多大（`RemoteDesktopWindowFit.textScales` 里的一个，1 = 和在 Mac 上一样大；
    /// 0 = 「最清晰」，像素一一对应，也是默认值）。
    static let remoteDesktopWindowTextScale = "remote.desktop.windowTextScale"
    /// 整屏远程桌面（无头虚拟屏 / 虚拟扩展屏）的原生 HiDPI 界面与文字缩放倍率（1.0 = 标准 100%，1.25 = 大 125%，1.5 = 特大 150%）。只存本机。
    static let remoteDesktopTextScale = "remote.desktop.textScale"
    /// macOS：非全屏窗口看整屏远程桌面时，让无头虚拟屏的逻辑点尺寸与宽高比跟随当前窗口画布大小（默认关）。只存本机。
    static let remoteDesktopFitCanvas = "remote.desktop.fitCanvas"
    /// 窗口模式下用触摸屏的方式操作（点哪里就是哪里、不显示指针），不用触控板式的指针。默认关。只存本机。
    static let remoteDesktopWindowTouchMode = "remote.desktop.windowTouchMode"
    /// iOS：看整个屏幕时用触摸屏的方式操作，和窗口模式的那个开关分开记。默认关。只存本机。
    static let remoteDesktopTouchMode = "remote.desktop.touchMode"
    /// iOS：打开原生触摸要登录密码，用户关掉过密码框的 Mac（设备 ID 列表，`RemoteNativeTouchMemory`）。只存本机。
    static let remoteDesktopNativeTouchDeclined = "remote.desktop.nativeTouchDeclined"
    /// iOS：说过「没开屏幕共享，用不了原生触摸」的 Mac（设备 ID 列表）。只存本机。
    static let remoteDesktopNativeTouchSharingTold = "remote.desktop.nativeTouchSharingTold"
    /// iOS：触控板模式、触摸屏模式的手势引导各看过没有（`RemoteDesktopGestureIntro`）。只存本机。
    static let remoteDesktopTrackpadIntroSeen = "remote.desktop.gestureIntro.trackpad"
    static let remoteDesktopTouchIntroSeen = "remote.desktop.gestureIntro.touch"
    /// iOS：手势引导里「快捷面板」那一步看过没有（比前两个晚加，看过前面的只补这一步）。只存本机。
    static let remoteDesktopPanelIntroSeen = "remote.desktop.gestureIntro.panel"
    /// 窗口模式下鼠标键盘直接投给那个窗口所在的进程，不动 Mac 上的指针、不占 Mac 的键鼠。默认开；个别 App
    /// 不吃这样投来的事件时关掉。只存本机。
    static let remoteDesktopWindowIndependentInput = "remote.desktop.windowIndependentInput"
    /// iOS：远程桌面里手机键盘的触控板（长按空格键滑动）移动什么（`RemoteKeyboardTrackpadMode` 的 rawValue，
    /// 默认移动文字光标）。只存本机。
    static let remoteDesktopKeyboardTrackpad = "remote.desktop.keyboardTrackpad"
    /// macOS：中继 relayID → 装着它的已保存主机（ServerProfile.id），本机自己管，不同步。
    static let remoteRelayManagedHosts = "remote.relay.managedHosts"
    /// macOS：最近一次从 OSS 取到的中继最新版本与取的时间。
    static let remoteRelayLatestVersion = "remote.relay.latestVersion"
    static let remoteRelayLatestCheckedAt = "remote.relay.latestCheckedAt"
    /// macOS：已经为哪个中继新版本发过通知（每个版本只提醒一次）。
    static let remoteRelayNotifiedVersion = "remote.relay.notifiedVersion"
    /// macOS：还没被中继确认的成员证书吊销（中继 ID → 成员公钥），注册上中继时补发。
    static let remoteRelayPendingRevocations = "remote.relay.pendingRevocations"
    /// macOS：不用远控进程、远控服务留在 App 里（排查问题时的退路，默认没有这个键）。
    static let remoteHostAgentDisabled = "remote.hostAgent.disabled"
    /// macOS：上次注册远控进程时 launchd plist 的摘要。plist 变了要先注销再注册（launchd 在注册时缓存任务定义）。
    static let remoteHostAgentPlistDigest = "remote.hostAgent.plistDigest"

    static let lanSyncDeviceID = "lanSync.deviceID"
    static let lanSyncHostPairingCode = "lanSync.hostPairingCode"
    static let lanSyncPairingCode = "lanSync.pairingCode"
    static let lanSyncReceiverActivated = "lanSync.receiverActivated"
    /// iOS：用户主动连过 SSH 主机，之后在线探测可以碰局域网地址（见 `LocalNetworkUse`）。
    static let localNetworkUsed = "localNetwork.used"
    /// iOS：重新打开 App 后要恢复的终端标签（`MobileTerminalTabArchive`，JSON）。只存本机。
    static let mobileRestorableTerminalTabs = "mobile.restorableTerminalTabs"
    /// iOS：终端里手机键盘上次用的输入语言（`KeyboardLanguageMemory`）。只存本机。
    static let mobileTerminalKeyboardLanguage = "mobile.terminal.keyboardLanguage"
    /// iOS：终端状态上灵动岛和锁屏（`TerminalActivityCenter`，Bool，缺省开）。只存本机。
    static let mobileLiveActivity = "mobile.liveActivity"
    /// iOS：Code 页上次看的是哪台设备（`AgentHistoryPinHost.stored`），进 Code 页默认打开它。只存本机。
    static let mobileCodeLastDevice = "mobile.codeLastDevice"
    /// iOS：接管着、还没手动断开的 Mac（设备 ID 的字符串数组，`MobileTakeoverMemory`）。只存本机。
    static let mobileTakenOverMacs = "mobile.takenOverMacs"
    /// macOS：旧版的控制台列表（JSON）。只读：迁成 bot 时用（`BotMigration`），留给旧版 App。
    static let consoleProfiles = "console.profiles"
    /// macOS：bot 列表（`BotStore`，JSON）。只存本机：目录与编码工具都是这台 Mac 上的。
    static let botProfiles = "bot.profiles"
    /// macOS：已经迁成 bot 的控制台 ID。
    static let botMigratedConsoles = "bot.migratedConsoles"

    /// macOS SFTP 浏览器的排序 / 过滤偏好（`fileBrowserShowHidden` 缺键默认 true，显示隐藏文件）。
    static let fileBrowserSortKey = "fileBrowser.sortKey"
    static let fileBrowserSortAscending = "fileBrowser.sortAscending"
    static let fileBrowserFoldersFirst = "fileBrowser.foldersFirst"
    static let fileBrowserShowHidden = "fileBrowser.showHidden"
    /// iOS：免费体验期的本机记录（开始时间、见过的最晚时间；`FreeTrialTracker`）。钥匙串里另有一份，读不出来时用这份。
    static let freeTrialLocalRecord = "subscription.freeTrial.record"
    /// iOS：主机页「免费体验还剩 N 天」的提示上次被关掉的时间（当天不再出现）。
    static let freeTrialReminderDismissedAt = "subscription.freeTrial.reminderDismissedAt"

    // MARK: - 调试开关（`defaults write` 手动设，界面上没有）

    static let sshTimingProbe = "sshTimingProbe"
    static let remoteDebugOpenDesktop = "RemoteDebugOpenDesktop"
    /// 调试（iOS，只在 Debug 构建里认）：启动参数 `-LiveActivityDebugDemo YES` 开一个按时间表报程序状态的演示终端，
    /// 真机上不连主机也能看灵动岛（`TerminalActivityDemo`）。
    static let liveActivityDebugDemo = "LiveActivityDebugDemo"
    static let remoteDebugEndpoint = "RemoteDebugEndpoint"
    /// iOS 调试：启动即对第一台在中继上的 Mac 跑 N 轮链路矩阵，结果打到标准输出。
    static let remoteDebugPathMatrix = "RemoteDebugPathMatrix"
    static let debugLayoutDiagnostics = "debug.layoutDiagnostics"
    /// iOS 调试（只在 Debug 构建里认）：启动参数 `-UTermSubscriptionOverride active|inactive` 固定订阅状态，
    /// 不碰 StoreKit（`SubscriptionStore.live()`）。
    static let subscriptionOverride = "UTermSubscriptionOverride"
    /// iOS 调试（只在 Debug 构建里认）：启动参数 `-UTermTrialOverride active|ended|<剩余天数>` 固定免费体验期的状态，
    /// 不读不写钥匙串（`SubscriptionStore.live()`）。
    static let freeTrialOverride = "UTermTrialOverride"
    /// iOS 调试（只在 Debug 构建里认）：启动参数 `-GhosttySyncDrawDuringScroll YES|touching|moving`，系统滚动途中引擎的
    /// wakeup 要不要在主线程同步重画（libghostty-spm 补丁 #20 的 A/B，`GhosttyScrollDebugSwitch`）。
    static let ghosttySyncDrawDuringScroll = "GhosttySyncDrawDuringScroll"

    // MARK: - 系统定义的键（键名属于 macOS，不是我们的设置）

    /// 系统设置「双击窗口标题栏以…」。
    static let appleActionOnDoubleClick = "AppleActionOnDoubleClick"
    /// AppKit 拖窗跨屏时按屏幕布局调整位置的开关，见 `WindowMoveBehavior`。
    static let screenLayoutAdjustOnWindowMove = "NSScreenLayoutAdjustOnWindowMove"
    /// 本进程的界面语言顺序。`AppLanguage.applyToBundleLocalization` 按「设置 › 外观 › 语言」写它。
    static let appleLanguages = "AppleLanguages"
}
