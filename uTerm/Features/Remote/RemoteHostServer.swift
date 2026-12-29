import CoreGraphics
import CryptoKit
import Foundation
@preconcurrency import Network
import Observation
import os

/// Mac 端远控服务：让配对过的设备（手机或另一台 Mac）接入这台 Mac 上已打开的终端。
///
/// `RemoteControlSettings` 打开时监听（Bonjour `_uterm-remote._tcp`，TXT 带本机设备 ID），关闭时连广播一起撤掉。
///
/// 谁能直接接入：本机配对过的设备，或带着本机正在出示的邀请凭据来的设备（`pairingInvitation`）。都不是的，
/// 退回到在 Mac 上核对 6 位码、点「允许」。同一 Apple ID 不算数：每对设备都要配对一次。
/// 每台连上来的设备一个 `RemoteHostConnection`。同一个终端同一时刻只给一台设备接管尺寸：
/// 后来的设备接入时，前一台收到「已被接管」并断开该终端。
@MainActor
@Observable
final class RemoteHostServer {
    enum Status: Equatable {
        case stopped
        case listening
        case failed(String)

        var label: String {
            switch self {
            case .stopped: return String(localized: "未开启", comment: "远程控制服务状态")
            case .listening: return String(localized: "等待设备连接")
            case .failed(let message): return String(localized: "出错：\(message)")
            }
        }
    }

    /// 等 Mac 上的人点「允许」的配对请求。
    struct PairingRequest: Identifiable, Equatable {
        let id: UUID
        let deviceName: String
        /// 6 位核对码，应与手机上显示的相同。
        let code: String
        /// 对端设备的图标（`RemoteDevicePlatform.symbol`）：来配对的可能是另一台 Mac。
        var deviceSymbol = "iphone"
    }

    var status: Status = .stopped
    /// 已通过认证、正连着的设备名。
    var connectedDevices: [String] = []
    /// 已通过握手的连接对应的对端 `deviceID`。设置页按它判「在线」——按名字判会错：握手报的设备名
    /// 和配对时存进 `trustedPeers` 的名字可能不同（改过设备名、或 iCloud 配对记的是另一个名字）。
    var connectedPeerIDs: Set<UUID> = []
    var trustedPeers: [RemotePeer] = []
    /// 被担保的设备是谁添加的（设置页显示来路、整组撤销用）。
    var peerVouches: [UUID: RemotePeerVouch] = [:]
    /// 排队中的配对请求；审批面板只显示第一个。
    var pairingRequests: [PairingRequest] = []
    /// 正在出示的扫码配对邀请。一次性：有设备用它配上、过期、或关掉配对面板都作废。
    var pairingInvitation: RemotePairingInvitation?
    /// 监听端口（测试用：不广播时客户端直接连这个端口）。
    var port: UInt16?
    var customStatus: RemoteHostAgentState.Status? = .stopped
    @ObservationIgnored var customListener: NWListener?
    @ObservationIgnored var customPort = RemoteConstants.customPort
    @ObservationIgnored var onCustomPortSelected: ((UInt16, UInt16) -> Void)?

    /// 正在看（或控制）这台 Mac 屏幕的设备。同一时刻只有一路桌面流，后来的设备接管。
    struct DesktopViewer: Equatable {
        let connection: UUID
        var channel: UInt32
        var deviceName: String
        let canControl: Bool
        /// 收到过输入：从「查看」升级成「控制」（Mac 上的指示据此改字）。
        var isControlling = false
        /// 正在把声音传给它（指示条上加一个扬声器）。
        var hasAudio = false
        /// 旁观（程序在操作这台 Mac，主控 Mac 前的人在一旁看）：不注入、不回传剪贴板，指示条写「正在观看」。
        var isWatching = false
    }

    var desktopViewer: DesktopViewer?
    /// 当前持有桌面流的这条连接上所有活跃桌面通道（多窗口并发时 > 1）。
    var activeDesktopChannels: Set<UInt32> = []

    /// 正在操作这台 Mac 屏幕的程序（computer use）：每条连接至多一个，可以来自不同设备，和人的远程桌面
    /// （`desktopViewer`）互不影响。
    struct AgentViewer: Equatable {
        let connection: UUID
        let channel: UInt32
        var deviceName: String
        /// 主控端核过的调用方进程名（`claude`）。
        let agentName: String
        let canControl: Bool
    }

    var agentViewers: [AgentViewer] = []
    /// 人最后一次操作这台 Mac 的时刻（远程桌面流上的输入、本机鼠标）：程序的输入让着人。
    @ObservationIgnored let humanInput = RemoteHumanInputClock()
    /// 程序注入的锁：同一时刻只有一个程序会话在注入（人的输入不等它）。
    @ObservationIgnored let agentInjectionGate = NSLock()
    /// 在中继上的注册（打开公网接入且导入过配置时才有）。
    var relayLink: RemoteRelayHostLink?
    /// 远控服务跑在远控进程里时（App 侧）：经它转发操作，自己只镜像状态给界面与命令行（见 `applyAgentState`）。
    @ObservationIgnored var agent: (any RemoteHostAgentLink)?
    /// 远控进程报来的中继注册状态（App 侧，`agent` 不为 nil 时才有）。
    var mirroredRelayState: RemoteRelayHostLink.State?
    @ObservationIgnored var mirroredControllers: [Controller] = []
    @ObservationIgnored var mirroredSessionControllers: [UUID: UUID] = [:]
    /// 连接、接管关系变了（远控进程据此把状态推给 App）。
    @ObservationIgnored var onStateChange: (@MainActor () -> Void)?

    /// 中继注册状态：本进程里的注册，或远控进程报来的。
    var relayState: RemoteRelayHostLink.State? {
        agent != nil ? mirroredRelayState : relayLink?.state
    }
    /// 这个进程为什么不注册中继（nil = 照常注册）。开发构建与测试宿主和正式版同身份，注册了就会把它顶掉。
    let relayRegistrationBlock: RemoteRelayRegistrationBlock?
    /// 被顶替后的退避（测试里调短）。
    @ObservationIgnored var relaySupersededBackoff = RemoteRelaySupersededBackoff.standard
    /// 存中继配置的地方。测试与测试宿主里为 nil：不读写真实的 iCloud 钥匙串。
    @ObservationIgnored let relayStore: RemoteRelayConfigStore?
    /// 中继版本与新版本提醒。
    let relayUpdates: RemoteRelayUpdateMonitor
    /// 上次 `updateInternetAccess` 的「保持唤醒」，命令行换配置后重连时沿用。
    @ObservationIgnored var keepsAwakeForInternet = false
    @ObservationIgnored var internetActivity: NSObjectProtocol?
    /// 远程桌面依赖的外部能力（采集、注入、授权、开关）。测试里换成合成的。
    @ObservationIgnored var desktopEnvironment: RemoteDesktopEnvironment
    /// 这台 Mac 的屏幕控制（锁屏状态、唤醒、远程解锁、帘幕），全连接共用一个。环境没提供则为 nil（不支持远程解锁）。
    @ObservationIgnored var _screenController: (any RemoteScreenController)?
    var screenController: (any RemoteScreenController)? {
        if _screenController == nil { _screenController = desktopEnvironment.makeScreenController?() }
        return _screenController
    }
    /// 手机要的「新建本机终端」：开窗口、等会话登记好，回会话 id。测试里换成假的。
    @ObservationIgnored var localShellOpener: RemoteLocalShellOpener = .unavailable
    /// 设备对控制台的请求（67 号消息）。App 里接控制台，远控进程里转给 App。
    @ObservationIgnored var consoleActions: RemoteConsoleActor = .unavailable
    /// 设备用这台 Mac 上的 `agentd`（101 号消息）。App 里接上，远控进程里转给 App。
    @ObservationIgnored var agentActions: RemoteAgentActor = .unavailable
    /// 远控文件请求（列目录、读写、搜索、跑命令）的落点。和 `localShellOpener` 一样由 app 在启动时接上。
    @ObservationIgnored var fileAccess: RemoteFileAccess = .unavailable
    /// 雷电 RDMA 零编码 XPC 桥接（App 内是 `LocalShellService.shared.client`，远控进程里是 `RemoteHostFileClient.shared`）。
    /// nil 时不发起 RDMA 协商（测试默认 nil，除非用例显式注入）。
    @ObservationIgnored var rdmaBridge: (any LocalRDMABridgeClient)? = nil
    /// 手机看会话列表、接入之前要等它：Mac 刚重启时本机终端还没接回来。另见 `RemoteHostSessions.waitUntilRestored`。
    @ObservationIgnored var sessionRestoration: (@MainActor () async -> Void)?

    /// 终端会话从哪来：App 进程内是 `RemoteRegistrySessions`，远控进程里是 `RemoteForwardedSessions`。
    @ObservationIgnored let sessions: any RemoteHostSessions
    @ObservationIgnored let identity: RemoteIdentityStore
    @ObservationIgnored var invitationExpiry: Task<Void, Never>?
    @ObservationIgnored let localName: String
    @ObservationIgnored let localID: UUID
    /// 握手时报给手机的可选能力。测试里传空数组，模拟 P1 版本的 Mac。
    @ObservationIgnored let localFeatures: [String]
    /// 声明支持心跳的手机这么久无声就断开。
    @ObservationIgnored let peerSilenceLimit: TimeInterval
    /// 等手机发来 `keyConfirm` 的时限。
    @ObservationIgnored let keyConfirmationTimeout: Duration
    @ObservationIgnored let advertises: Bool
    @ObservationIgnored var listener: NWListener?
    /// Bonjour TXT 里报的雷电 RDMA 速率（没有连着的端口时为 nil，不报）。
    @ObservationIgnored var advertisedRDMAGbps: Int?
    /// 网卡链路一通一断（插拔雷电线）就查本机 RDMA 端口，不定时轮询。
    @ObservationIgnored var rdmaLinkWatcher: AnyObject?
    /// 怎么听链路通断。放掉返回的对象即停；测试里换成手动触发的。
    @ObservationIgnored var makeRDMALinkWatcher: (@escaping @Sendable () -> Void) -> AnyObject? = { onChange in
        RemoteLinkStateWatcher(queue: DispatchQueue(label: "com.uozi.uTerm.remote.rdma-link"), onChange: onChange)
    }
    /// 上次协商之后链路又通断过：端口一旦是连着的就重新协商，哪怕中间断开那一下没查到。
    @ObservationIgnored var rdmaLinkChanged = false
    @ObservationIgnored var rdmaPortCheckTask: Task<Void, Never>?
    @ObservationIgnored var rdmaPortCheckGeneration = 0
    /// 本机此刻有没有连着（ACTIVE）的雷电 RDMA 端口。nil = 还没查到，照常试。
    @ObservationIgnored var localRDMAPortActive: Bool?
    /// 本机开着 RDMA（`rdma_ctl status` 为 enabled）：只有这时端口才可能连上，才值得低频复查。
    @ObservationIgnored var localRDMAEnabled = false
    /// 协商失败、通道被拆后的退避重试。
    @ObservationIgnored var rdmaRetryTask: Task<Void, Never>?
    @ObservationIgnored var rdmaRetryAttempts = 0
    /// 最近一次连通的时刻：连通后很快又拆（链路时好时坏）不算恢复，重试次数不清零，免得拆了建、建了拆。
    @ObservationIgnored var rdmaActivatedAt: ContinuousClock.Instant?
    /// 占着 RDMA 的连接上有文件在传、暂不交接时，等着接手的那条连接（后来的请求顶掉先来的；要推流的优先）。
    @ObservationIgnored var pendingRDMAHandoff: (connection: UUID, streaming: Bool)?
    /// 正在等哪条连接的批量传输传完（同一条只挂一次回调）。
    @ObservationIgnored var rdmaBulkIdleWatch: UUID?
    /// 本机用户刚刚点击幕帘或外部锁屏拿回控制权的时刻：冷却期内禁止远端自动重连立刻再次自动解锁。
    @ObservationIgnored private nonisolated let localCurtainReleasedAtLock = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
    nonisolated static let localCurtainReleaseCooldown: Duration = .seconds(15)

    nonisolated var inLocalCurtainReleaseCooldown: Bool {
        guard let at = localCurtainReleasedAtLock.withLock({ $0 }) else { return false }
        return ContinuousClock().now - at < Self.localCurtainReleaseCooldown
    }

    nonisolated func noteLocalCurtainRelease() {
        localCurtainReleasedAtLock.withLock { $0 = ContinuousClock().now }
    }

    /// 服务端级幕帘持有者集合与远控解锁状态：仅当最后一个持有者离开时才锁屏并撤幕帘，
    /// 避免多路并发窗口流、旁观连接或 Computer Use 之间互相误锁/误撤幕帘。
    @ObservationIgnored var curtainHolders: Set<UUID> = []
    @ObservationIgnored var serverRemotelyUnlocked = false
    @ObservationIgnored var inFlightAutoUnlock: Task<RemoteUnlockAttempt, Never>?
    @ObservationIgnored var inFlightAutoUnlockGeneration: UInt64 = 0
    @ObservationIgnored var inFlightAutoUnlockWaiters = 0
    @ObservationIgnored var autoUnlockReady = false
    /// 上次查到的、没法自动解锁的原因，随锁屏状态推给主控端。
    @ObservationIgnored var autoUnlockIssue: RemoteDesktopAutoUnlockIssue?
    @ObservationIgnored var externalLockObserver: NSObjectProtocol?
    @ObservationIgnored var lastSelfLockInitiatedAt: ContinuousClock.Instant?
    static let selfLockSuppressionWindow: Duration = .seconds(3)
    /// 自己发出的锁屏还没生效（收到 `com.apple.screenIsLocked` 清掉）。换显示器、换窗口是先停旧流再开新流，
    /// 新流会赶在锁屏生效之前到，见 `waitForPendingSelfLock`。
    @ObservationIgnored var pendingSelfLockSince: ContinuousClock.Instant?
    /// 锁屏一般 0.1–0.25 秒生效；等这么久还没锁上就照没锁处理。
    static let selfLockSettleLimit: Duration = .seconds(2)
    static let selfLockSettlePoll: Duration = .milliseconds(20)

    var isAutoUnlockInFlight: Bool { inFlightAutoUnlock != nil }
    var hasActiveCurtainHolders: Bool { !curtainHolders.isEmpty }
    /// 服务开着。不看 `listener`：局域网监听失败时公网接入照常工作，会话推送也要继续。
    @ObservationIgnored var isRunning = false
    /// 经公网接入的规则，由设置决定。默认谁都不行。
    @ObservationIgnored var internetAccessPolicy: (UUID) -> Bool = { _ in false }
    /// 凭邀请经公网配上的设备：替它勾上「允许经公网接入」。邀请是本机的人主动发出去的，配上了还要再去设置里
    /// 勾一次的话，对方第一次连就会被断开。
    @ObservationIgnored var grantInternetAccess: (UUID) -> Void = { _ in }
    /// 「允许已配对的设备为它主人的其它设备开通」，由设置决定。默认不允许（设置里默认打开）。
    @ObservationIgnored var vouchPolicy: () -> Bool = { false }
    /// 设备组可以把组员记成这台 Mac 的主控端：开着被控和「允许担保」（App 里由设置决定；远控进程里不用）。
    @ObservationIgnored var groupControllerPolicy: () -> Bool = { false }
    /// 有设备经担保被记下了（App 里发通知）。远控进程里不设：App 收到它写回的担保记录时自己比对出来。
    @ObservationIgnored var onDeviceVouched: (RemotePeerVouch) -> Void = { _ in }
    /// 当前的中继配置。可观察：命令行导入后设置页要跟着变。交给别的设备的是 `relayConfig(forPeer:)`。
    var relayConfig: RemoteRelayConfig?
    /// 要吊销、中继还没确认的成员证书。
    @ObservationIgnored let relayRevocations: RemoteRelayRevocations
    /// 正在出示的邀请里带的成员证书：邀请用掉就记到那台设备名下，作废了就吊销。
    @ObservationIgnored var invitationGrant: RemoteRelayConfig?
    @ObservationIgnored var connections: [UUID: RemoteHostConnection] = [:]
    /// 外部 Provider 经本机 ProviderBridge 预登记的临时会话凭据，只存内存，永不写入 `trustedPeers`。
    @ObservationIgnored var providerSessionGrants: [String: RemoteProviderSessionGrant] = [:]
    @ObservationIgnored var providerBridge: RemoteProviderHostBridge?
    /// 测试注入的 ProviderBridge 目录；nil 时仅在 `advertises == true` 时使用默认 Application Support 路径。
    @ObservationIgnored let providerBridgeDirectory: URL?

    @ObservationIgnored var pairingWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// 会话 → 正在接管它的连接与通道。
    @ObservationIgnored var controllers: [UUID: (connection: UUID, channel: UInt32)] = [:]
    @ObservationIgnored var activity: NSObjectProtocol?
    @ObservationIgnored var activityOptions: ProcessInfo.ActivityOptions = []
    @ObservationIgnored var lastRemoteInput: Date?
    @ObservationIgnored var lastRemoteOutput: Date?
    @ObservationIgnored var activityRecheck: Task<Void, Never>?
    @ObservationIgnored var tabTitlePush: Task<Void, Never>?
    /// 上次推给设备的程序状态（含 `idle`）。变化推送拿它比出哪些会话变了。
    @ObservationIgnored var pushedProgramReports: [UUID: ProgramStatusRecord] = [:]
    /// 上次发出去的会话列表里的先后。重排之后跟它不同才重发列表：新开、关掉标签时列表已经随之发过了。
    @ObservationIgnored var listedTabOrder: [UUID] = []
    @ObservationIgnored let systemRecorder = RemoteSystemRecorder()
    /// 跨屏拖拽窗口的被控端控制器（仅在真实提供服务的进程里运行：远控进程或 App 内回退）。
    @ObservationIgnored lazy var screenBridge: RemoteScreenBridgeHostController = {
        let controller = RemoteScreenBridgeHostController(server: self, system: screenBridgeSystem, injector: screenBridgeInjector)
        controller.onConfigsPersisted = { data in
            RemoteScreenBridgeStore.shared.mergeSnapshot(from: data)
        }
        controller.onLocalTakeover = { [weak self] in self?.onScreenBridgeTakeover?() }
        return controller
    }()
    /// 别的 Mac 自动同步来的剪贴板内容从这里进。本机不做互传时没有。
    @ObservationIgnored lazy var clipboardInbox: RemoteClipboardInbox? = desktopEnvironment.shareBoard.map {
        RemoteClipboardInbox(localID: localID, board: $0)
    }
    @ObservationIgnored private(set) var clipboardSyncNote: RemoteClipboardSyncNote?

    /// 跨屏桥接动窗口、动指针的那些系统调用。测试在第一次用到 `screenBridge` 之前换成记录器。
    @ObservationIgnored var screenBridgeSystem = RemoteScreenBridgeHostSystem.live
    @ObservationIgnored var screenBridgeInjector = RemoteScreenBridgeRelayInjector()
    /// 本机被对端的键鼠操作着，而本机的人自己动了键鼠：App 据此告诉对端停下（`RemoteScreenBridgeCoordinator` 设）。
    @ObservationIgnored var onScreenBridgeTakeover: (() -> Void)?

    init(sessions: any RemoteHostSessions,
         identity: RemoteIdentityStore = RemoteIdentityStore(role: .controllers),
         localName: String,
         localID: UUID = RemoteLocalDevice.id(),
         advertises: Bool = true,
         localFeatures: [String] = RemoteConstants.localFeatures,
         peerSilenceLimit: TimeInterval = RemoteHeartbeat.standard.peerSilenceLimit,
         keyConfirmationTimeout: Duration = RemoteConstants.handshakeTimeout,
         relayStore: RemoteRelayConfigStore? = nil,
         relayUpdates: RemoteRelayUpdateMonitor = .inert(),
         relayRevocations: RemoteRelayRevocations = RemoteRelayRevocations(defaults: RemoteLocalState.defaults),
         desktopEnvironment: RemoteDesktopEnvironment = .disabled,
         relayRegistrationBlock: RemoteRelayRegistrationBlock? = nil,
         providerBridgeDirectory: URL? = nil) {
        self.relayStore = relayStore
        self.relayRegistrationBlock = relayRegistrationBlock
        self.providerBridgeDirectory = providerBridgeDirectory
        self.relayRevocations = relayRevocations
        self.relayUpdates = relayUpdates
        self.localFeatures = localFeatures
        self.peerSilenceLimit = peerSilenceLimit
        self.keyConfirmationTimeout = keyConfirmationTimeout
        self.sessions = sessions
        self.desktopEnvironment = desktopEnvironment
        // 被控端只认「允许来控制本机」那张表；传成主控端的表，本机去控制过的主机就能反过来免审批控制本机。
        precondition(identity.role == .controllers, "被控端必须用 controllers 方向的信任表")
        self.identity = identity
        self.localName = localName
        self.localID = localID
        self.advertises = advertises
        self.trustedPeers = identity.trustedPeers()
        self.peerVouches = identity.vouches()
    }

    // MARK: - 起停

    func start(customPort: UInt16 = RemoteConstants.customPort) {
        // 远控进程在服务：设置变化由 App 侧的桥接推过去，这里不监听。
        guard agent == nil else { return }
        if customPort != 0, self.customPort != customPort {
            self.customPort = customPort
            stopCustomListener()
            // 只替换接收新连接的监听器，Bonjour 和已经通过认证的连接不受影响。
            if listener != nil { refreshCustomListener() }
        }
        guard listener == nil else { return }
        isRunning = true
        prewarmEncoder()
        screenBridge.recoverParkedWindows()
        do {
            // 先把本机长期密钥备好：钥匙串出错时在设置页里直接显示，而不是等到第一台设备连上来。
            _ = try identity.localIdentity()
            refreshCustomListener()
            let listener = try NWListener(using: RemoteLink.parameters(), on: .any)
            if advertises {
                listener.service = NWListener.Service(
                    name: localName,
                    type: RemoteConstants.serviceType,
                    txtRecord: makeBonjourTXTRecord(rdmaGbps: advertisedRDMAGbps)
                )
            }
            listener.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.listenerStateChanged(state) } }
            }
            listener.newConnectionHandler = { [weak self] connection in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.accept(connection) } }
            }
            listener.start(queue: DispatchQueue(label: "com.uozi.uTerm.remote.listener"))
            self.listener = listener
            startRDMAPortWatch()
            if advertises || providerBridgeDirectory != nil {
                startProviderBridge()
            }
            if localFeatures.contains(RemoteFeature.systemStats) { systemRecorder.start() }
            // 监听失败后 listener 置空但 isRunning 仍为真，设置一变又会进来：旧的观察链靠代次作废，
            // 不然每进来一次多挂一条，每次变化推送 N 遍。
            observationGeneration &+= 1
            tabTitlePush?.cancel()
            tabTitlePush = nil
            pushedProgramReports = currentProgramReports()
            listedTabOrder = sessions.orderedSessions().map(\.id)
            observeSessions(generation: observationGeneration)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func stop() {
        guard agent == nil else { return }
        isRunning = false
        refreshCustomListener()
        // 连接的关闭是异步的，退出 uTerm 时等不到它们各自收尾：帘幕还挂着或远程解锁过就在这里先锁屏、再撤帘幕，
        // 免得进程一退、gamma / 遮罩一恢复就把已解锁的桌面露出来。
        inFlightAutoUnlockGeneration &+= 1
        inFlightAutoUnlock?.cancel()
        inFlightAutoUnlock = nil
        curtainHolders.removeAll()
        if let observer = externalLockObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            externalLockObserver = nil
        }
        if let controller = _screenController {
            if serverRemotelyUnlocked || controller.isCurtained {
                lockAndDisableCurtainFromServer(controller)
            }
            controller.onLocalCurtainRelease = nil
        }
        serverRemotelyUnlocked = false
        stopRDMAPortWatch()
        stopProviderBridge()
        providerSessionGrants.removeAll()
        systemRecorder.stop()
        screenBridge.stop()
        clipboardInbox?.stop()
        listener?.cancel()
        listener = nil
        port = nil
        for connection in connections.values { connection.close() }
        windowCorners.stop()
        nativeTouch.closeAll()
        windowRestoreRetry?.cancel()
        windowRestoreRetry = nil
        // 不再有人替这些窗口等解锁了：为它们留着的虚拟屏交还。
        for id in pendingWindowRestores.keys { desktopEnvironment.abandonWindow(id) }
        pendingWindowRestores.removeAll()
        for id in Array(pairingWaiters.keys) { resolvePairing(id, approved: false) }
        cancelPairingInvitation()
        relayLink?.stop()
        relayLink = nil
        sessions.stopObserving()
        updateInternetActivity(active: false, keepAwake: false)
        status = .stopped
    }

    private func listenerStateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            status = .listening
            port = listener?.port?.rawValue
        case .failed(let error):
            status = .failed(Self.describe(error))
            listener?.cancel()
            listener = nil
        case .cancelled:
            if status == .listening { status = .stopped }
        default:
            break
        }
    }

    func makeBonjourTXTRecord(rdmaGbps: Int?) -> NWTXTRecord {
        var fields = [RemoteConstants.deviceIDKey: localID.uuidString]
        if let rdmaGbps {
            fields[RemoteConstants.rdmaKey] = "\(max(1, rdmaGbps))"
        }
        return NWTXTRecord(fields)
    }

    /// 把监听失败翻成用户能照着做的话。最常见的是 macOS 拒绝了「本地网络」权限：
    /// Bonjour 广播注册报 NoAuth（-65555），手机就发现不了这台 Mac。
    static func describe(_ error: NWError) -> String {
        if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_NoAuth) {
            return String(localized: "macOS 未允许 uTerm 使用本地网络。在「系统设置 › 隐私与安全性 › 本地网络」中开启 uTerm，然后重新开启远程控制。")
        }
        return error.localizedDescription
    }

    private func accept(_ connection: NWConnection) {
        guard listener != nil else {
            connection.cancel()
            return
        }
        accept(transport: RemoteNWTransport(connection: connection))
    }

    /// 接一条已经在路上的连接。不看 `listener`：公网路径不经过它，局域网监听失败也不该连累公网接入。
    func accept(transport: any RemoteTransport, origin: RemoteConnectionOrigin = .localNetwork) {
        if origin.isInternet {
            let unauthenticated = connections.values.filter { $0.origin.isInternet && !$0.isAuthorized }.count
            guard unauthenticated < Self.maxUnauthenticatedInternetConnections else {
                transport.cancel()
                return
            }
        }
        let host = RemoteHostConnection(link: RemoteLink(transport: transport), server: self, origin: origin)
        connections[host.id] = host
        host.start()
    }

    private static let maxUnauthenticatedInternetConnections = 8

    // MARK: - 连接回调

    func connectionAuthorized(_ connection: RemoteHostConnection) {
        refreshConnectedDevices()
        prewarmEncoder()
        prewarmDesktop(for: connection)
        if !connection.isProviderSession {
            screenBridge.handleConnectionAuthorized(connection)
        }
    }

    /// 每台设备上次开屏时要的画面，连上来时据此预建虚拟屏。生产里接上本机存储，
    /// 远控进程重启、更新之后第一次开屏也能预建。
    @ObservationIgnored var desktopViewerMemory = RemoteDesktopViewerMemory()

    func rememberDesktopRequest(peerID: UUID?, _ request: RemoteDesktopViewerMemory.Request) {
        guard let peerID else { return }
        // 只有配对过的设备落盘：外部会话的设备号可能一次一换，会把真正常用的几台挤掉。
        desktopViewerMemory.remember(request, for: peerID, persisting: Set(trustedPeers.map(\.id)))
    }

    /// 开着远程桌面就先把硬件编码器热好，第一次开屏不用等（`RemoteVideoEncoder.prewarm`）。服务启动时调一次；
    /// 那时远程桌面还没打开的，等有设备连上来再补。
    private func prewarmEncoder() {
        guard !hasPrewarmedEncoder, desktopEnvironment.isEnabled() else { return }
        hasPrewarmedEncoder = true
        let prewarm = desktopEnvironment.prewarmEncoder
        Task { await prewarm() }
    }

    @ObservationIgnored private var hasPrewarmedEncoder = false

    /// 看过屏幕的设备连上来、此刻没人在看：先把显示器准备好（`RemoteDesktopEnvironment.prewarmDisplays`）。
    /// 准备完还没人开流就照常排上拆屏，和看完走了一样。
    private func prewarmDesktop(for connection: RemoteHostConnection) {
        guard !connection.isQuiet, desktopViewer == nil, desktopEnvironment.isEnabled(), let peerID = connection.peerID,
              let size = desktopViewerMemory.request(for: peerID) else { return }
        let environment = desktopEnvironment
        let name = connection.peerName
        Task { [weak self] in
            let clock = ContinuousClock()
            let started = clock.now
            // 进程刚起来时这两样是缺省值：不先设好，预建的屏和真正开流要的不是同一种模式，到时还得再换一次。
            environment.setPreferredTextScale(size.textScale)
            environment.setPreferredRefreshRate(size.maxFrameRate)
            await environment.prewarmDisplays((size.width, size.height), size.pointScale)
            AppLogger.notice("远程桌面：\(name) 连上来，按它上次的 \(size.width)×\(size.height) 预备显示器 "
                             + "\(RemoteConnectTrace.millis(clock.now - started)) ms", category: RemoteLog.category)
            guard let self, self.desktopViewer == nil else { return }
            environment.displaysInUse(false)
        }
    }

    /// 此刻通过认证的连接数（远控进程据此判断能不能马上换新版本）。
    var authorizedConnectionCount: Int { connections.values.filter(\.isAuthorized).count }

    func connectionClosed(_ connection: RemoteHostConnection) {
        connections.removeValue(forKey: connection.id)
        resolvePairing(connection.id, approved: false)
        refreshConnectedDevices()
        screenBridge.handleConnectionClosed(connection)
        // 占着 RDMA 的连接走了：交给还连着的（主控端重启后新连接先认证、旧连接后断，没人再协商就一直走 TCP）。
        if pendingRDMAHandoff?.connection == connection.id { pendingRDMAHandoff = nil }
        if rdmaBulkIdleWatch == connection.id {
            // 等着传完的那条连接自己断了：等着接手的那条不用再等。
            rdmaBulkIdleWatch = nil
            resumePendingRDMAHandoff()
        }
        rebalanceRDMA()
    }

    // MARK: - 正连着的主控设备（命令行反过来读写它们的文件时用）

    /// 一台此刻连着这台 Mac 的主控设备。
    struct Controller: Equatable {
        /// 设备 ID。同一台设备连着不止一条时只算一台。
        let deviceID: UUID
        let name: String
        /// `RemoteDevicePlatform` 的原始值；老版本不报。
        let platform: String?
        /// 它肯提供文件（Mac 上的新版 uTerm）。手机和老版本为 false。
        let sharesFiles: Bool
        /// 它此刻接管着的终端。
        let sessions: [UUID]
    }

    /// 此刻通过认证、连着的主控设备，按名字排。
    func connectedControllers() -> [Controller] {
        if agent != nil { return mirroredControllers }
        var newest: [UUID: RemoteHostConnection] = [:]
        for connection in connections.values where connection.isAuthorized {
            guard let peerID = connection.peerID else { continue }
            if let known = newest[peerID], (known.authorizedAt ?? .distantPast) >= (connection.authorizedAt ?? .distantPast) {
                continue
            }
            newest[peerID] = connection
        }
        return newest.map { peerID, connection in
            let held = controllers.filter { connections[$0.value.connection]?.peerID == peerID }.map(\.key)
            // 同一台设备的几条连接里只要有一条肯提供文件就算。
            let shares = connections.values.contains { $0.peerID == peerID && $0.peerSharesFiles }
            return Controller(deviceID: peerID, name: connection.peerName, platform: connection.peerPlatform,
                              sharesFiles: shares, sessions: held.sorted { $0.uuidString < $1.uuidString })
        }.sorted { ($0.name, $0.deviceID.uuidString) < ($1.name, $1.deviceID.uuidString) }
    }

    /// 此刻接管着这个终端的设备。没人接管回 nil。
    func controller(ofSession sessionID: UUID) -> Controller? {
        if agent != nil {
            guard let device = mirroredSessionControllers[sessionID] else { return nil }
            return mirroredControllers.first { $0.deviceID == device }
        }
        guard let holder = controllers[sessionID], let peerID = connections[holder.connection]?.peerID else { return nil }
        return connectedControllers().first { $0.deviceID == peerID }
    }

    /// 到这台设备的、能发文件请求的连接（最新的那条）。
    func fileConnection(toDevice deviceID: UUID) -> RemoteHostConnection? {
        connections.values.filter { $0.peerID == deviceID && $0.peerSharesFiles }
            .max { ($0.authorizedAt ?? .distantPast) < ($1.authorizedAt ?? .distantPast) }
    }

    func refreshConnectedDevices() {
        let authorized = connections.values.filter(\.isAuthorized)
        connectedDevices = authorized.map(\.peerName).sorted()
        connectedPeerIDs = Set(authorized.compactMap(\.peerID))
        onStateChange?()
    }

    /// 命令行反过来读写某台主控端的文件：找它此刻的连接发请求；远控服务在远控进程里时经它转发。
    func performSharedFile(toDevice deviceID: UUID, name: String, request: RemoteFileRequest, body: Data,
                           timeout: Duration?) async throws -> (reply: RemoteFileReply, body: Data) {
        guard let agent else {
            guard let connection = fileConnection(toDevice: deviceID) else {
                throw RemoteFileError(.unreachable, String(localized: "「\(name)」已经不连着这台 Mac 了"))
            }
            return try await connection.performFile(request, body: body, timeout: timeout)
        }
        var request = request
        request.acceptsCompression = true
        let payload = RemoteFileCodec.packRequest(request, body: body, compress: true)
        let limit = timeout ?? RemoteFileTimeouts.limit(for: request)
        let millis = Int(limit.components.seconds * 1000) + Int(limit.components.attoseconds / 1_000_000_000_000_000)
        guard let reply = await agent.send(.performFile(device: deviceID, payload: payload, requestID: request.id,
                                                        timeoutMilliseconds: millis)) else {
            throw RemoteFileError(.unreachable, String(localized: "Mac 上的远控进程没有响应"))
        }
        guard reply.ok, let raw = reply.data else {
            throw reply.data.flatMap { RemoteHostAgentJSON.decode(RemoteFileError.self, from: $0) }
                ?? RemoteFileError(.unreachable, reply.error ?? String(localized: "远控进程没有转出这条请求"))
        }
        let (fileReply, data) = try RemoteFileCodec.unpackReply(raw)
        if let error = fileReply.error { throw error }
        return (fileReply, data)
    }

    // MARK: - 锁屏时没放回去的窗口

    /// 为窗口模式调过大小、结束时没能放回去的窗口（锁着屏，辅助功能改不动）和它该回去的位置。
    /// 记在服务端：连接断了也要等到解锁后放回去。
    var pendingWindowRestores: [UInt32: CGRect] = [:]
    var windowRestoreRetry: Task<Void, Never>?
    /// 同一个窗口的调大小与放回排队做（见类型注释）。
    @ObservationIgnored let windowMoves = RemoteWindowMoveQueue()
    /// 手机看着整块屏时把落在屏幕圆角里的窗口挪开，结束后放回去。
    @ObservationIgnored private(set) lazy var windowCorners = RemoteWindowCornerKeeper(server: self)
    @ObservationIgnored private(set) lazy var nativeTouch = {
        let host = RemoteNativeTouchHost()
        host.onLost = { [weak self] peer in
            for connection in self?.connections.values ?? [:].values where connection.peerID == peer { connection.nativeTouchLost() }
        }
        return host
    }()

    /// 当前这一轮观察链的代次。`start()` 每次挂新链时加一，旧链醒来对不上就自行结束。
    var observationGeneration = 0

    // MARK: - 跨屏拖拽窗口

    /// App 侧设置变动后同步最新跨屏布局给真正提供服务的被控端（远控进程或本进程）。
    func updateScreenBridgeConfigs(_ data: Data) {
        if let agent {
            agent.post(.updateScreenBridge(data))
        } else {
            screenBridge.replaceConfigs(from: data, broadcast: true)
        }
    }

    /// 一键收回已拖到指定对端（或全部对端）的本机窗口。
    func recallBridgedWindows(for peerID: UUID?) {
        if let agent {
            agent.post(.recallBridgedWindows(peerID))
        } else {
            screenBridge.recallWindows(for: peerID, notifyPeer: true)
        }
    }

    /// 反向拖回提交后启动本机指针/键鼠跨屏中继（经由拥有辅助功能权限的远控进程）。
    func startScreenBridgeReturnRelay(_ start: RemoteScreenBridgeReturnRelayStart) {
        guard let data = try? JSONEncoder().encode(start) else { return }
        if let agent {
            agent.post(.startScreenBridgeReturnRelay(data))
        } else {
            screenBridge.handleStartReturnRelay(from: data)
        }
    }

    /// 不许用它的键鼠操作本机的 Mac 变了（用户在本机界面上改的）。
    func updateScreenBridgePointerBlocked(_ peers: Set<UUID>) {
        if let agent {
            agent.post(.updateScreenBridgePointerBlocked(peers.sorted { $0.uuidString < $1.uuidString }))
        } else {
            screenBridge.replacePointerBlocked(peers)
        }
    }

    /// 本机的拷贝正往哪几台 Mac 推、最近一次是什么时候（nil = 不推了）。被控端据此和对面推来的分先后。
    func updateClipboardSync(_ note: RemoteClipboardSyncNote?) {
        clipboardSyncNote = note
        if let agent {
            agent.post(.updateClipboardSync(note))
        } else {
            clipboardInbox?.note(note)
        }
    }

    /// 对端的键鼠要操作本机了：注入得进去返回 nil，否则返回原因。
    func beginScreenBridgeRemoteDrive(_ drive: RemoteScreenBridgeRemoteDrive) async -> RemoteScreenBridgeRelayRefusal? {
        guard let agent else { return screenBridge.beginRemoteDrive(drive) }
        // 远控进程没连着、或是不认得这个操作的旧版本：都当作接不了。
        guard let reply = await agent.send(.screenBridgeRemoteDrive(RemoteHostAgentJSON.encode(drive))) else { return .unavailable }
        return reply.ok ? nil : reply.error.flatMap(RemoteScreenBridgeRelayRefusal.init(rawValue:)) ?? .unavailable
    }

    /// 对端把文件送回来了：收回借给它的键鼠，左键接着按住。false = 收不回（没借给它，或手已经松开了）。
    func takeBackWithFiles(_ request: RemoteScreenBridgeFileReturn) async -> Bool {
        guard let agent else { return screenBridge.takeBackWithFiles(request) }
        return await agent.send(.takeBackWithFiles(request))?.ok ?? false
    }

    /// 拖着窗口进来时逐帧挪指针的入口（取一次用到这次拖动结束）。远控进程没连着返回 nil。
    func screenBridgeCursorSink() -> (@Sendable (RemoteScreenBridgeCursorStateUpdate) -> Void)? {
        if let agent { return agent.screenBridgeCursorSink() }
        return { [weak self] update in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.updateScreenBridgeCursorState(update) } }
        }
    }

    /// 逐事件注入的入口（取一次用到这次接管结束）。远控进程没连着返回 nil。
    func screenBridgeRelaySink() -> (any RemoteScreenBridgeRelaySink)? {
        guard let agent else { return screenBridgeInjector }
        return agent.screenBridgeRelaySink()
    }

    /// 跨屏 KVM 光标所有权与远程驱动状态同步（单点在远控进程里协调 `CGDisplayHideCursor`/`ShowCursor`）。
    func updateScreenBridgeCursorState(_ update: RemoteScreenBridgeCursorStateUpdate) {
        guard let data = try? JSONEncoder().encode(update) else { return }
        if let agent {
            agent.post(.updateScreenBridgeCursorState(data))
        } else {
            screenBridge.handleUpdateCursorState(from: data)
        }
    }

}
