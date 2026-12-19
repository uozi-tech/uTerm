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

    private(set) var status: Status = .stopped
    /// 已通过认证、正连着的设备名。
    private(set) var connectedDevices: [String] = []
    /// 已通过握手的连接对应的对端 `deviceID`。设置页按它判「在线」——按名字判会错：握手报的设备名
    /// 和配对时存进 `trustedPeers` 的名字可能不同（改过设备名、或 iCloud 配对记的是另一个名字）。
    private(set) var connectedPeerIDs: Set<UUID> = []
    private(set) var trustedPeers: [RemotePeer] = []
    /// 被担保的设备是谁添加的（设置页显示来路、整组撤销用）。
    private(set) var peerVouches: [UUID: RemotePeerVouch] = [:]
    /// 排队中的配对请求；审批面板只显示第一个。
    private(set) var pairingRequests: [PairingRequest] = []
    /// 正在出示的扫码配对邀请。一次性：有设备用它配上、过期、或关掉配对面板都作废。
    private(set) var pairingInvitation: RemotePairingInvitation?
    /// 监听端口（测试用：不广播时客户端直接连这个端口）。
    private(set) var port: UInt16?
    private(set) var customStatus: RemoteHostAgentState.Status? = .stopped
    @ObservationIgnored private var customListener: NWListener?
    @ObservationIgnored private(set) var customPort = RemoteConstants.customPort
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

    private(set) var desktopViewer: DesktopViewer?
    /// 当前持有桌面流的这条连接上所有活跃桌面通道（多窗口并发时 > 1）。
    private var activeDesktopChannels: Set<UInt32> = []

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

    private(set) var agentViewers: [AgentViewer] = []
    /// 人最后一次操作这台 Mac 的时刻（远程桌面流上的输入、本机鼠标）：程序的输入让着人。
    @ObservationIgnored let humanInput = RemoteHumanInputClock()
    /// 程序注入的锁：同一时刻只有一个程序会话在注入（人的输入不等它）。
    @ObservationIgnored let agentInjectionGate = NSLock()
    /// 在中继上的注册（打开公网接入且导入过配置时才有）。
    private(set) var relayLink: RemoteRelayHostLink?
    /// 远控服务跑在远控进程里时（App 侧）：经它转发操作，自己只镜像状态给界面与命令行（见 `applyAgentState`）。
    @ObservationIgnored var agent: (any RemoteHostAgentLink)?
    /// 远控进程报来的中继注册状态（App 侧，`agent` 不为 nil 时才有）。
    private(set) var mirroredRelayState: RemoteRelayHostLink.State?
    @ObservationIgnored private var mirroredControllers: [Controller] = []
    @ObservationIgnored private var mirroredSessionControllers: [UUID: UUID] = [:]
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
    @ObservationIgnored private let relayStore: RemoteRelayConfigStore?
    /// 中继版本与新版本提醒。
    let relayUpdates: RemoteRelayUpdateMonitor
    /// 上次 `updateInternetAccess` 的「保持唤醒」，命令行换配置后重连时沿用。
    @ObservationIgnored private var keepsAwakeForInternet = false
    @ObservationIgnored private var internetActivity: NSObjectProtocol?
    /// 远程桌面依赖的外部能力（采集、注入、授权、开关）。测试里换成合成的。
    @ObservationIgnored var desktopEnvironment: RemoteDesktopEnvironment
    /// 这台 Mac 的屏幕控制（锁屏状态、唤醒、远程解锁、帘幕），全连接共用一个。环境没提供则为 nil（不支持远程解锁）。
    @ObservationIgnored private var _screenController: (any RemoteScreenController)?
    var screenController: (any RemoteScreenController)? {
        if _screenController == nil { _screenController = desktopEnvironment.makeScreenController?() }
        return _screenController
    }
    /// 手机要的「新建本机终端」：开窗口、等会话登记好，回会话 id。测试里换成假的。
    @ObservationIgnored var localShellOpener: RemoteLocalShellOpener = .unavailable
    /// 设备请 Mac 在它的 Code 标签页里做的事（64 号消息）。和 `localShellOpener` 一样由 app 在启动时接上，
    /// 远控进程里转给 App，测试里换成假的。
    @ObservationIgnored var codeTabActions: RemoteCodeTabActor = .unavailable
    /// 设备对控制台的请求（67 号消息）。App 里接控制台，远控进程里转给 App。
    @ObservationIgnored var consoleActions: RemoteConsoleActor = .unavailable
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
    @ObservationIgnored private var invitationExpiry: Task<Void, Never>?
    @ObservationIgnored let localName: String
    @ObservationIgnored let localID: UUID
    /// 握手时报给手机的可选能力。测试里传空数组，模拟 P1 版本的 Mac。
    @ObservationIgnored let localFeatures: [String]
    /// 声明支持心跳的手机这么久无声就断开。
    @ObservationIgnored let peerSilenceLimit: TimeInterval
    /// 等手机发来 `keyConfirm` 的时限。
    @ObservationIgnored let keyConfirmationTimeout: Duration
    @ObservationIgnored private let advertises: Bool
    @ObservationIgnored private var listener: NWListener?
    /// Bonjour TXT 里报的雷电 RDMA 速率（没有连着的端口时为 nil，不报）。
    @ObservationIgnored private var advertisedRDMAGbps: Int?
    /// 网卡链路一通一断（插拔雷电线）就查本机 RDMA 端口，不定时轮询。
    @ObservationIgnored private var rdmaLinkWatcher: AnyObject?
    /// 怎么听链路通断。放掉返回的对象即停；测试里换成手动触发的。
    @ObservationIgnored var makeRDMALinkWatcher: (@escaping @Sendable () -> Void) -> AnyObject? = { onChange in
        RemoteLinkStateWatcher(queue: DispatchQueue(label: "com.uozi.uTerm.remote.rdma-link"), onChange: onChange)
    }
    /// 上次协商之后链路又通断过：端口一旦是连着的就重新协商，哪怕中间断开那一下没查到。
    @ObservationIgnored private var rdmaLinkChanged = false
    @ObservationIgnored private var rdmaPortCheckTask: Task<Void, Never>?
    @ObservationIgnored private var rdmaPortCheckGeneration = 0
    /// 本机此刻有没有连着（ACTIVE）的雷电 RDMA 端口。nil = 还没查到，照常试。
    @ObservationIgnored private(set) var localRDMAPortActive: Bool?
    /// 本机开着 RDMA（`rdma_ctl status` 为 enabled）：只有这时端口才可能连上，才值得低频复查。
    @ObservationIgnored private var localRDMAEnabled = false
    /// 协商失败、通道被拆后的退避重试。
    @ObservationIgnored private var rdmaRetryTask: Task<Void, Never>?
    @ObservationIgnored private var rdmaRetryAttempts = 0
    /// 最近一次连通的时刻：连通后很快又拆（链路时好时坏）不算恢复，重试次数不清零，免得拆了建、建了拆。
    @ObservationIgnored private var rdmaActivatedAt: ContinuousClock.Instant?
    /// 占着 RDMA 的连接上有文件在传、暂不交接时，等着接手的那条连接（后来的请求顶掉先来的；要推流的优先）。
    @ObservationIgnored private var pendingRDMAHandoff: (connection: UUID, streaming: Bool)?
    /// 正在等哪条连接的批量传输传完（同一条只挂一次回调）。
    @ObservationIgnored private var rdmaBulkIdleWatch: UUID?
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
    @ObservationIgnored private var curtainHolders: Set<UUID> = []
    @ObservationIgnored private var serverRemotelyUnlocked = false
    @ObservationIgnored private var inFlightAutoUnlock: Task<RemoteUnlockAttempt, Never>?
    @ObservationIgnored private var inFlightAutoUnlockGeneration: UInt64 = 0
    @ObservationIgnored private var inFlightAutoUnlockWaiters = 0
    @ObservationIgnored private var autoUnlockReady = false
    /// 上次查到的、没法自动解锁的原因，随锁屏状态推给主控端。
    @ObservationIgnored private(set) var autoUnlockIssue: RemoteDesktopAutoUnlockIssue?
    @ObservationIgnored private var externalLockObserver: NSObjectProtocol?
    @ObservationIgnored private var lastSelfLockInitiatedAt: ContinuousClock.Instant?
    private static let selfLockSuppressionWindow: Duration = .seconds(3)

    var isAutoUnlockInFlight: Bool { inFlightAutoUnlock != nil }
    var hasActiveCurtainHolders: Bool { !curtainHolders.isEmpty }
    /// 服务开着。不看 `listener`：局域网监听失败时公网接入照常工作，会话推送也要继续。
    @ObservationIgnored private var isRunning = false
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
    @ObservationIgnored private var invitationGrant: RemoteRelayConfig?
    @ObservationIgnored private var connections: [UUID: RemoteHostConnection] = [:]

    @ObservationIgnored private var pairingWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// 会话 → 正在接管它的连接与通道。
    @ObservationIgnored private var controllers: [UUID: (connection: UUID, channel: UInt32)] = [:]
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var activityOptions: ProcessInfo.ActivityOptions = []
    @ObservationIgnored private var lastRemoteInput: Date?
    @ObservationIgnored private var lastRemoteOutput: Date?
    @ObservationIgnored private var activityRecheck: Task<Void, Never>?
    @ObservationIgnored private var tabTitlePush: Task<Void, Never>?
    /// 上次推给设备的程序状态（含 `idle`）。变化推送拿它比出哪些会话变了。
    @ObservationIgnored private var pushedProgramReports: [UUID: ProgramStatusRecord] = [:]
    /// 上次发出去的会话列表里的先后。重排之后跟它不同才重发列表：新开、关掉标签时列表已经随之发过了。
    @ObservationIgnored private var listedTabOrder: [UUID] = []
    /// 上次看到的 Code 标签页：变的只是标题、记录路径时并进节流（`codeTabPush`），别的马上推。
    @ObservationIgnored private var observedCodeTabs: [RemoteCodeTabInfo]?
    @ObservationIgnored private var codeTabPush: Task<Void, Never>?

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
         relayRegistrationBlock: RemoteRelayRegistrationBlock? = nil) {
        self.relayStore = relayStore
        self.relayRegistrationBlock = relayRegistrationBlock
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
            // 监听失败后 listener 置空但 isRunning 仍为真，设置一变又会进来：旧的观察链靠代次作废，
            // 不然每进来一次多挂一条，每次变化推送 N 遍。
            observationGeneration &+= 1
            tabTitlePush?.cancel()
            tabTitlePush = nil
            codeTabPush?.cancel()
            codeTabPush = nil
            observedCodeTabs = sessions.codeTabs()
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
        listener?.cancel()
        listener = nil
        port = nil
        for connection in connections.values { connection.close() }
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

    private func makeBonjourTXTRecord(rdmaGbps: Int?) -> NWTXTRecord {
        var fields = [RemoteConstants.deviceIDKey: localID.uuidString]
        if let rdmaGbps {
            fields[RemoteConstants.rdmaKey] = "\(max(1, rdmaGbps))"
        }
        return NWTXTRecord(fields)
    }

    // MARK: - 雷电 RDMA：本机只有一路，交给哪条连接

    /// 协商失败、通道被拆之后隔多久再试。次数用完就不再自己试，等端口重新连上（插线）或有新连接来。
    nonisolated static let rdmaRetryDelays: [Duration] = [.milliseconds(500), .seconds(2), .seconds(6), .seconds(15)]
    /// 网卡链路一变之后隔多久查端口：插上雷电线后端口要几秒才从 DOWN 变 ACTIVE。
    nonisolated static let rdmaPortCheckDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]
    /// 有连接等着用 RDMA、本机开着 RDMA 端口却没连上时的兜底复查（链路事件漏了也能恢复）：有人开着屏幕时勤一点。
    /// 没有这样的连接就不查。
    nonisolated static func rdmaSlowPortCheck(streaming: Bool) -> Duration { .seconds(streaming ? 10 : 60) }

    /// 一条连接想用 RDMA（刚认证通过，或要开桌面流）。规则：
    /// - 没人占着：给它；
    /// - 占着的是同一台设备的旧连接、且没在推流：让给新的（主控端重启后旧连接要等十几秒才判死，不等它）；
    /// - 要推流的连接可以接手空闲连接占着的；两条都在推流时谁也不抢，免得来回互踢。
    func requestRDMA(for connection: RemoteHostConnection, streaming: Bool) {
        guard isRunning, connection.canUseRDMA, !connection.holdsRDMA else { return }
        guard localRDMAPortActive != false else {
            ensureSlowRDMAPortCheck()
            return
        }
        if let holder = connections.values.first(where: { $0 !== connection && $0.holdsRDMA }) {
            let samePeer = holder.peerID != nil && holder.peerID == connection.peerID
            guard !holder.hasActiveDesktops, samePeer || streaming else { return }
            // 旧连接上有文件在传：现在让出就打断它。等传完（或旧连接断开）再交接。
            if holder.hasRDMABulkTransferInFlight {
                deferRDMAHandoff(to: connection, streaming: streaming, until: holder)
                return
            }
            holder.releaseRDMA(reason: samePeer ? "同一台设备的新连接接手" : "要推流的连接接手")
        }
        if pendingRDMAHandoff?.connection == connection.id { pendingRDMAHandoff = nil }
        connection.beginRDMANegotiation()
    }

    private func deferRDMAHandoff(to connection: RemoteHostConnection, streaming: Bool,
                                  until holder: RemoteHostConnection) {
        if let pending = pendingRDMAHandoff, pending.streaming, !streaming, connections[pending.connection] != nil {
            // 已经有要推流的连接在等：它优先。
        } else {
            pendingRDMAHandoff = (connection.id, streaming)
        }
        AppLogger.notice("雷电 RDMA：\(holder.peerName) 的连接上有文件在传，传完再交给 \(connection.peerName) 的新连接",
                         category: RemoteLog.category)
        guard rdmaBulkIdleWatch != holder.id else { return }
        rdmaBulkIdleWatch = holder.id
        let holderID = holder.id
        holder.notifyWhenRDMABulkIdle { [weak self] in
            guard let self, self.rdmaBulkIdleWatch == holderID else { return }
            self.rdmaBulkIdleWatch = nil
            self.resumePendingRDMAHandoff()
        }
    }

    /// 等着的传输结束了（或占着的连接断了）：按原来的请求再走一遍规则。
    private func resumePendingRDMAHandoff() {
        guard let pending = pendingRDMAHandoff else { return }
        pendingRDMAHandoff = nil
        guard let connection = connections[pending.connection] else { return }
        requestRDMA(for: connection, streaming: pending.streaming || connection.hasActiveDesktops)
    }

    /// 没人占着本机那一路时挑一条合格的连接去协商：在推流的优先，其次最近认证的。
    /// 占着的连接断开、通道拆了要重试、端口刚连上时调。
    func rebalanceRDMA() {
        guard isRunning, localRDMAPortActive != false,
              !connections.values.contains(where: \.holdsRDMA) else { return }
        let pick = connections.values.filter(\.canUseRDMA).max { lower, higher in
            if lower.hasActiveDesktops != higher.hasActiveDesktops { return !lower.hasActiveDesktops }
            return (lower.authorizedAt ?? .distantPast) < (higher.authorizedAt ?? .distantPast)
        }
        pick?.beginRDMANegotiation()
    }

    /// 连通够久才算稳定，之后再拆就重新给满重试次数。
    nonisolated static let rdmaStableDuration: Duration = .seconds(30)

    func rdmaDidActivate(_ connection: RemoteHostConnection) {
        rdmaRetryTask?.cancel()
        rdmaRetryTask = nil
        rdmaActivatedAt = .now
    }

    /// 某条连接的通道没了（拆除或协商失败）。可能是拔了线：先查一次端口；重试按退避排队，不当场重来。
    func rdmaDidEnd(_ connection: RemoteHostConnection) {
        if rdmaBulkIdleWatch == connection.id {
            // 等着传完的那条的通道没了（传输随之结束）：等着接手的那条现在就接。
            rdmaBulkIdleWatch = nil
            resumePendingRDMAHandoff()
        }
        if let activatedAt = rdmaActivatedAt, ContinuousClock.now - activatedAt >= Self.rdmaStableDuration {
            rdmaRetryAttempts = 0
        }
        rdmaActivatedAt = nil
        scheduleRDMAPortChecks(after: [.milliseconds(500)])
        // 让给了别的连接（或已经有连接在协商）：没什么可重试的，别白白用掉一次退避——不然之后真断时第一次就要等更久。
        guard !connections.values.contains(where: \.holdsRDMA) else { return }
        guard isRunning, rdmaRetryTask == nil, rdmaRetryAttempts < Self.rdmaRetryDelays.count else { return }
        let delay = Self.rdmaRetryDelays[rdmaRetryAttempts]
        rdmaRetryAttempts += 1
        rdmaRetryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.rdmaRetryTask = nil
            self.rebalanceRDMA()
        }
    }

    private func startRDMAPortWatch() {
        stopRDMAPortWatch()
        guard rdmaBridge != nil else { return }
        // 在监视器自己的队列上调：标 @Sendable，别被推断成主线程隔离（运行时会断言崩溃）。
        rdmaLinkWatcher = makeRDMALinkWatcher { @Sendable [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.networkLinkChanged() }
            }
        }
        if rdmaLinkWatcher == nil {
            AppLogger.error("雷电 RDMA：听不到网卡链路变化，插拔线只能靠定时复查发现", category: RemoteLog.category)
        }
        scheduleRDMAPortChecks(after: [.zero])
    }

    private func networkLinkChanged() {
        rdmaLinkChanged = true
        scheduleRDMAPortChecks(after: Self.rdmaPortCheckDelays)
    }

    private func stopRDMAPortWatch() {
        rdmaLinkWatcher = nil
        rdmaLinkChanged = false
        rdmaPortCheckGeneration &+= 1
        rdmaPortCheckTask?.cancel()
        rdmaPortCheckTask = nil
        rdmaRetryTask?.cancel()
        rdmaRetryTask = nil
        rdmaRetryAttempts = 0
        rdmaActivatedAt = nil
        pendingRDMAHandoff = nil
        rdmaBulkIdleWatch = nil
        localRDMAPortActive = nil
        localRDMAEnabled = false
        advertisedRDMAGbps = nil
    }

    /// 有连接等着用 RDMA、本机开着 RDMA 但端口没连上：按 `rdmaSlowPortCheck` 复查，直到连上或没人等。
    private var needsSlowRDMAPortCheck: Bool {
        isRunning && localRDMAEnabled && localRDMAPortActive != true && connections.values.contains(where: \.canUseRDMA)
    }

    private var slowRDMAPortCheckDelay: Duration {
        Self.rdmaSlowPortCheck(streaming: connections.values.contains { $0.canUseRDMA && $0.hasActiveDesktops })
    }

    private func ensureSlowRDMAPortCheck() {
        guard rdmaPortCheckTask == nil, needsSlowRDMAPortCheck else { return }
        scheduleRDMAPortChecks(after: [slowRDMAPortCheckDelay])
    }

    /// 按 `delays` 依次查本机 RDMA 端口；查完后只在 `needsSlowRDMAPortCheck` 时继续低频复查。新的一轮顶掉旧的。
    private func scheduleRDMAPortChecks(after delays: [Duration]) {
        guard isRunning, let bridge = rdmaBridge else { return }
        rdmaPortCheckTask?.cancel()
        rdmaPortCheckGeneration &+= 1
        let generation = rdmaPortCheckGeneration
        rdmaPortCheckTask = Task { [weak self] in
            var pending = delays
            while !Task.isCancelled {
                let delay: Duration
                if !pending.isEmpty {
                    delay = pending.removeFirst()
                } else if let self, self.needsSlowRDMAPortCheck {
                    delay = self.slowRDMAPortCheckDelay
                } else {
                    break
                }
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                let diagnostics = await bridge.rdmaDiagnostics()
                guard !Task.isCancelled, self?.rdmaPortCheckGeneration == generation else { return }
                self?.applyRDMADiagnostics(diagnostics)
            }
            guard let self, self.rdmaPortCheckGeneration == generation else { return }
            self.rdmaPortCheckTask = nil
        }
    }

    private func applyRDMADiagnostics(_ diagnostics: LocalRDMADiagnostics?) {
        // 查不到（辅助程序没起来）：维持原来的判断。
        guard isRunning, let diagnostics else { return }
        localRDMAEnabled = diagnostics.enabled
        let activePort = diagnostics.enabled ? diagnostics.activePorts.first : nil
        let wasActive = localRDMAPortActive
        localRDMAPortActive = activePort != nil
        let gbps = activePort.map { max(1, $0.linkGbps ?? 1) }
        if advertisedRDMAGbps != gbps {
            advertisedRDMAGbps = gbps
            if advertises, let listener {
                listener.service = NWListener.Service(name: localName, type: RemoteConstants.serviceType,
                                                      txtRecord: makeBonjourTXTRecord(rdmaGbps: gbps))
            }
        }
        if activePort != nil, wasActive != true || rdmaLinkChanged {
            rdmaLinkChanged = false
            // 端口刚连上（插线、第一次查到）：重试次数清零，空闲的连接也马上协商。
            AppLogger.notice("雷电 RDMA：本机端口已连上（\(gbps.map { String($0) } ?? "?") Gbps）", category: RemoteLog.category)
            rdmaRetryTask?.cancel()
            rdmaRetryTask = nil
            rdmaRetryAttempts = 0
            rebalanceRDMA()
        }
    }

    /// 把监听失败翻成用户能照着做的话。最常见的是 macOS 拒绝了「本地网络」权限：
    /// Bonjour 广播注册报 NoAuth（-65555），手机就发现不了这台 Mac。
    private static func describe(_ error: NWError) -> String {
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

    // MARK: - 自定义直连

    func setCustomAccess(_ id: UUID, publicKey: Data, allowed: Bool) async throws {
        if let agent {
            guard let reply = await agent.send(.customAccess(id, publicKey, allowed)), reply.ok else {
                throw RemoteProtocolError.closed
            }
            return
        }
        guard var peer = knownPeer(id: id), peer.publicKey == publicKey else { throw RemoteProtocolError.notPaired }
        peer.allowsCustomAccess = allowed ? true : nil
        try trust(peer)
    }

    /// 配对即授权（2026-12）：配对过的设备都能经固定端口连，不再逐台放行（`RemotePeer.allowsCustomAccess` 留着不读）。
    func allowsCustomAccess(_ id: UUID, publicKey: Data) -> Bool {
        guard isRunning, let peer = knownPeer(id: id) else { return false }
        return peer.publicKey == publicKey
    }

    /// 只在用户明确要求时交给系统分配，直接保留监听器，避免探测后再绑定的竞争。
    func chooseCustomPort() {
        if let agent { return agent.post(.chooseCustomPort) }
        guard case .failed = customStatus else { return }
        stopCustomListener()
        refreshCustomListener(choosePort: true)
    }

    private func stopCustomListener() {
        customListener?.cancel()
        customListener = nil
        customStatus = .stopped
    }

    private func customListenerError(_ error: NWError) -> String {
        if case .posix(.EADDRINUSE) = error {
            return String(localized: "监听端口 \(String(customPort)) 已被占用")
        }
        return Self.describe(error)
    }

    /// 与 Bonjour 的随机端口隔离。一台配对过的设备都没有时不监听；撤销配对也要切断它已有的连接。
    private func refreshCustomListener(choosePort: Bool = false) {
        for connection in connections.values where connection.isAuthorized {
            if case .customAddress = connection.origin, let id = connection.peerID, let key = connection.peerKey,
               !allowsCustomAccess(id, publicKey: key) { connection.close() }
        }
        guard isRunning, !trustedPeers.isEmpty else {
            stopCustomListener()
            return
        }
        guard customListener == nil, let port = NWEndpoint.Port(rawValue: customPort) else { return }
        do {
            let listener = try NWListener(using: RemoteLink.parameters(), on: choosePort ? .any : port)
            customListener = listener
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                DispatchQueue.main.async {
                    guard let self, let listener, self.customListener === listener else { return }
                    switch state {
                    case .ready:
                        self.customStatus = .listening
                        if choosePort, let selected = listener.port?.rawValue, selected != 0, selected != self.customPort {
                            let previous = self.customPort
                            self.customPort = selected
                            self.onCustomPortSelected?(previous, selected)
                        }
                    case .waiting(let error): self.customStatus = .failed(self.customListenerError(error))
                    case .failed(let error):
                        self.customStatus = .failed(self.customListenerError(error))
                        listener.cancel()
                        self.customListener = nil
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                DispatchQueue.main.async {
                    guard let self, let listener, self.customListener === listener else { return connection.cancel() }
                    self.accept(transport: RemoteNWTransport(connection: connection), origin: .customAddress)
                }
            }
            listener.start(queue: DispatchQueue(label: "com.uozi.uTerm.remote.custom"))
        } catch {
            customStatus = .failed((error as? NWError).map(customListenerError) ?? error.localizedDescription)
        }
    }

    // MARK: - 公网接入

    func allowsInternetAccess(_ id: UUID) -> Bool {
        internetAccessPolicy(id) && !identity.isBlocked(id)
    }

    /// 这个设备 ID 是谁：本机配对过的设备。信令用它决定回不回应。
    func knownPeer(id: UUID) -> RemotePeer? {
        if identity.isBlocked(id) { return nil }
        return identity.peer(id: id)
    }

    /// 能在设置里勾选公网接入的设备：配对过的设备（手机、Mac 都算）。
    var internetAccessCandidates: [RemotePeer] {
        trustedPeers.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// 按设置起停中继注册。配置变了就换一条。
    func updateInternetAccess(enabled: Bool, keepAwake: Bool) {
        keepsAwakeForInternet = keepAwake
        relayConfig = relayStore?.load() ?? relayConfig
        guard agent == nil else { return }
        if enabled, let relayConfig, relayRegistrationBlock == nil {
            if relayLink?.config != relayConfig {
                relayLink?.stop()
                let link = RemoteRelayHostLink(config: relayConfig, server: self, supersededBackoff: relaySupersededBackoff)
                relayLink = link
                link.start()
            }
        } else {
            relayLink?.stop()
            relayLink = nil
        }
        updateInternetActivity(active: relayLink != nil, keepAwake: keepAwake)
        internetAccessChanged()
    }

    /// 设置里的「重新连接」：被顶替后不等退避，立刻再注册。
    func reconnectRelay() {
        if let agent { return agent.post(.reconnectRelay) }
        relayLink?.reconnect()
    }

    /// 钥匙串里当前的中继配置（没有存储的测试里用内存里那份）。
    func loadRelayConfig() -> RemoteRelayConfig? {
        relayStore?.load() ?? relayConfig
    }

    /// 导入中继配置。文件不对、或是别的 Mac 发的成员证书（注册不了主机）时返回 false。
    @discardableResult
    func importRelayConfig(_ config: RemoteRelayConfig) -> Bool {
        guard !config.isCertificate else {
            AppLogger.info("没有导入中继配置：这是别的 Mac 发的成员证书，只能用来连那台 Mac", category: RemoteLog.category)
            return false
        }
        do {
            try relayStore?.save(config)
        } catch {
            AppLogger.info("保存中继配置失败：\(error.localizedDescription)", category: RemoteLog.category)
            return false
        }
        if relayConfig?.relayID != config.relayID { relayUpdates.reset() }
        relayConfig = config
        if let agent {
            agent.post(.relayConfigChanged(RemoteHostAgentJSON.encode(config)))
            return true
        }
        // 开着公网接入时立刻换到新中继上（设置页之外的入口——命令行——不会再去调 updateInternetAccess）。
        if relayLink != nil { updateInternetAccess(enabled: true, keepAwake: keepsAwakeForInternet) }
        return true
    }

    func clearRelayConfig() {
        relayStore?.clear()
        relayConfig = nil
        relayUpdates.reset()
        agent?.post(.relayConfigChanged(nil))
    }

    /// 远控进程写回来的中继配置（App 侧落盘，不再转回去）。
    func persistRelayConfigFromAgent(_ data: Data?) {
        if let data, let config = RemoteHostAgentJSON.decode(RemoteRelayConfig.self, from: data) {
            try? relayStore?.save(config)
            relayConfig = config
        } else {
            relayStore?.clear()
            relayConfig = nil
        }
    }

    /// App Nap 会把心跳拖到几分钟一次，中继就把这台 Mac 摘掉了。只有用户选了「保持唤醒」才阻止闲置睡眠。
    private func updateInternetActivity(active: Bool, keepAwake: Bool) {
        if let internetActivity { ProcessInfo.processInfo.endActivity(internetActivity) }
        internetActivity = nil
        guard active else { return }
        let options: ProcessInfo.ActivityOptions = keepAwake ? .userInitiated : .userInitiatedAllowingIdleSystemSleep
        internetActivity = ProcessInfo.processInfo.beginActivity(options: options, reason: "uTerm 公网接入")
    }

    /// 公网接入的设置变了：断开不再允许的连接，把配置交给新勾选的设备。
    func internetAccessChanged() {
        for connection in connections.values {
            connection.enforceInternetPolicy()
            connection.sendRelayConfigIfAllowed()
        }
    }

    // MARK: - 连接回调

    func connectionAuthorized(_ connection: RemoteHostConnection) {
        refreshConnectedDevices()
        prewarmDesktop(for: connection)
    }

    /// 每台设备上次开屏时要的尺寸（只在内存里，远控进程重启就没了）。连上来时据此预建虚拟屏。
    private var desktopRequestSizes: [UUID: (width: Int, height: Int, pointScale: Double?)] = [:]

    func rememberDesktopRequest(peerID: UUID?, width: Int, height: Int, pointScale: Double?) {
        guard let peerID else { return }
        desktopRequestSizes[peerID] = (width, height, pointScale)
    }

    /// 看过屏幕的设备连上来、此刻没人在看：先把显示器准备好（`RemoteDesktopEnvironment.prewarmDisplays`）。
    /// 准备完还没人开流就照常排上拆屏，和看完走了一样。
    private func prewarmDesktop(for connection: RemoteHostConnection) {
        guard desktopViewer == nil, desktopEnvironment.isEnabled(), let peerID = connection.peerID,
              let size = desktopRequestSizes[peerID] else { return }
        let environment = desktopEnvironment
        let name = connection.peerName
        Task { [weak self] in
            let clock = ContinuousClock()
            let started = clock.now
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

    private func refreshConnectedDevices() {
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

    // MARK: - 配对

    /// 把配对请求交给 Mac 上的人决定。超时按拒绝处理。
    func requestApproval(connectionID: UUID, deviceName: String, code: String,
                         deviceSymbol: String = "iphone") async -> Bool {
        await withCheckedContinuation { continuation in
            pairingWaiters[connectionID] = continuation
            pairingRequests.append(PairingRequest(id: connectionID, deviceName: deviceName, code: code,
                                                  deviceSymbol: deviceSymbol))
            Task { [weak self] in
                try? await Task.sleep(for: RemoteConstants.pairingTimeout)
                self?.resolvePairing(connectionID, approved: false)
            }
        }
    }

    /// 设置页的「显示二维码」：出示一张邀请。远控进程在服务时由它出示（它要核销），这里等状态推回来再显示。
    func showPairingInvitation() {
        if let agent { return agent.post(.makePairingInvitation) }
        _ = try? makePairingInvitation()
    }

    /// 出示一张新的扫码邀请（旧的作废），`RemoteConstants.invitationLifetime` 后自动作废。
    @discardableResult
    func makePairingInvitation() throws -> RemotePairingInvitation {
        let key = try identity.localIdentity().publicKey.rawRepresentation
        cancelPairingInvitation()
        // 开着公网接入（已注册到中继）才带上中继：否则对方拿着它也找不到这台 Mac。
        let relay = relayLink.flatMap {
            sharedRelay(from: $0.config, lifetime: RemoteRelayConfig.invitationCertificateLifetime)
        }
        invitationGrant = relay?.isCertificate == true ? relay : nil
        let invitation = RemotePairingInvitation(macID: localID, macName: localName, macKey: key,
                                                 token: RemotePairingInvitation.newToken(), relay: relay)
        pairingInvitation = invitation
        invitationExpiry?.cancel()
        invitationExpiry = Task { [weak self] in
            guard (try? await Task.sleep(for: RemoteConstants.invitationLifetime)) != nil else { return }
            if self?.pairingInvitation == invitation { self?.cancelPairingInvitation() }
        }
        return invitation
    }

    /// 收回正在出示的邀请。没用掉的邀请里带的成员证书一并吊销：链接可能已经发出去了。
    func cancelPairingInvitation() {
        if let agent {
            pairingInvitation = nil
            return agent.post(.cancelPairingInvitation)
        }
        invitationExpiry?.cancel()
        invitationExpiry = nil
        pairingInvitation = nil
        if let grant = invitationGrant { revokeRelayGrant(grant) }
        invitationGrant = nil
    }

    /// 凭邀请配上的结果：邀请里带的成员证书（有的话）记到那台设备名下。
    struct PairingRedemption {
        var relayGrant: RemoteRelayConfig?
    }

    /// 对方带来的邀请凭据对得上正在出示的邀请：用掉它（一次性）。对不上返回 nil。
    func redeemPairingProof(_ proof: Data, phoneKey: Data) -> PairingRedemption? {
        guard let invitation = pairingInvitation,
              RemotePairingInvitation.verify(proof, token: invitation.token, phoneKey: phoneKey,
                                             macKey: invitation.macKey) else { return nil }
        let redemption = PairingRedemption(relayGrant: invitationGrant)
        invitationGrant = nil
        cancelPairingInvitation()
        return redemption
    }

    // MARK: - 中继成员证书

    /// 交给别人的中继：中继认证书（1.3.0 起）时是只能连本机、有到期时间的证书，老中继上是共用的成员密钥，
    /// 还不知道中继版本（没注册上）时不给。
    ///
    /// 同一台设备复用上次那张；签发超过 7 天就续（同一把钥匙、新的到期时间，见 `needsRenewal`）。设备每次连上来
    /// 主机都会把它交过去，平时还会经中继来要（`renewRelayGrant`），所以正常用着的设备感觉不到续期。邀请里那张
    /// 只给 `lifetime`（1 天），配上后第一次就续成一年。
    private func sharedRelay(from root: RemoteRelayConfig, peer: inout RemotePeer?,
                             lifetime: TimeInterval = RemoteRelayConfig.certificateLifetime) -> RemoteRelayConfig? {
        guard !root.isCertificate,
              let supported = RemoteRelayVersion.supportsMemberCertificates(relayUpdates.runningVersion) else { return nil }
        guard supported else { return root }
        if var grant = peer?.relayGrant, grant.relayID == root.relayID {
            if grant.needsRenewal(), let renewed = try? grant.renewed(by: root) { grant = renewed }
            // 中继改了地址或名字就跟着改。
            grant.name = root.name
            grant.host = root.host
            grant.port = root.port
            peer?.relayGrant = grant
            return grant
        }
        guard let grant = try? root.certificate(for: localID, lifetime: lifetime) else { return nil }
        if let old = peer?.relayGrant { revokeRelayGrant(old) }
        peer?.relayGrant = grant
        return grant
    }

    private func sharedRelay(from root: RemoteRelayConfig, lifetime: TimeInterval) -> RemoteRelayConfig? {
        var none: RemotePeer?
        return sharedRelay(from: root, peer: &none, lifetime: lifetime)
    }

    /// 交给这台配对过的设备的中继配置（见 `sharedRelay`）。第一次给它发证书时记到它名下。
    func relayConfig(forPeer peerID: UUID) -> RemoteRelayConfig? {
        guard let root = relayConfig, let known = identity.peer(id: peerID) else { return nil }
        var peer: RemotePeer? = known
        let config = sharedRelay(from: root, peer: &peer)
        if let peer, peer != known { try? trust(peer) }
        return config
    }

    /// 设备经中继来续它手里那张证书：只续自己给这台设备记着的那张（公钥对得上、还没过期），勾选过公网接入
    /// （信令那层已核对）。续了还是同一把钥匙；没到续的时候就原样再给一次。
    func renewRelayGrant(peerID: UUID, member: String) -> RemoteRelayConfig? {
        guard let grant = identity.peer(id: peerID)?.relayGrant, grant.memberPublicKey == member,
              !grant.isExpired() else { return nil }
        let renewed = relayConfig(forPeer: peerID)
        guard renewed?.memberPublicKey == member else { return nil }
        return renewed
    }

    /// 吊销一张发出去的证书：先记下，注册在那台中继上时立刻发，否则下次注册上再补。
    func revokeRelayGrant(_ grant: RemoteRelayConfig) {
        guard let member = grant.memberPublicKey else { return }
        relayRevocations.add(member, relayID: grant.relayID, expires: grant.expires)
        relayLink?.sendRevocations()
    }

    /// 中继注册上了：现在知道它的版本，把中继交给已经连着、勾选过的设备，补发没确认的吊销。
    func relayRegistered() {
        for connection in connections.values { connection.sendRelayConfigIfAllowed() }
    }

    func approvePairing(_ id: UUID) {
        if let agent { return agent.post(.approvePairing(id)) }
        resolvePairing(id, approved: true)
    }

    func rejectPairing(_ id: UUID) {
        if let agent { return agent.post(.rejectPairing(id)) }
        resolvePairing(id, approved: false)
    }

    /// 等审批的连接里，有的设备此刻已经被本机信任了（同一把钥匙；刚由设备组 / 担保记下的）：不用再等 Mac 上的人
    /// 输码，直接放行，输码框随之收起。不然那条连接一直挂在「等待确认」，主控端那边也一直显示核对码，
    /// 要断开重连才认出来（先点了一台没配对的 Mac、关掉核对码，再加入设备组，就是这样）。
    func approvePendingPairings() {
        for request in pairingRequests {
            guard let connection = connections[request.id], let peerID = connection.peerID,
                  let peerKey = connection.peerKey, identity.recognizes(id: peerID, publicKey: peerKey) else { continue }
            AppLogger.notice("远控：「\(request.deviceName)」已经被本机信任，不用再输核对码", category: RemoteLog.category)
            resolvePairing(request.id, approved: true)
        }
    }

    private func resolvePairing(_ id: UUID, approved: Bool) {
        pairingRequests.removeAll { $0.id == id }
        pairingWaiters.removeValue(forKey: id)?.resume(returning: approved)
    }

    func trust(_ peer: RemotePeer) throws {
        try identity.trust(peer)
        trustedPeers = identity.trustedPeers()
        refreshCustomListener()
    }

    /// 在 Mac 上给已配对的设备改名（只存本机，不告诉对方）。传空或与设备报的名字相同 = 恢复跟着设备报的名字走。
    func rename(_ peerID: UUID, to name: String) throws {
        if let agent { return agent.post(.rename(peerID, name)) }
        guard let peer = identity.peer(id: peerID) else { return }
        let renamed = peer.renamed(name)
        guard renamed != peer else { return }
        try trust(renamed)
        for connection in connections.values where connection.peerID == peerID {
            connection.peerRenamed(to: renamed.displayName)
        }
        if desktopViewer.map({ connections[$0.connection]?.peerID == peerID }) == true {
            desktopViewer?.deviceName = renamed.displayName
        }
        for index in agentViewers.indices where connections[agentViewers[index].connection]?.peerID == peerID {
            agentViewers[index].deviceName = renamed.displayName
        }
        refreshConnectedDevices()
    }

    /// 撤销信任：已连着的这台设备立即断开，之后再连要重新配对。发给它的中继证书一并吊销。
    func revoke(_ peerID: UUID) {
        if let agent { return agent.post(.revoke(peerID)) }
        removeTrust(peerID, blocks: true)
    }

    /// 撤销在本进程里的那一步（远控进程在服务时它在远控进程里做，写入经 `persistSecret` 回到 App）。
    /// `blocks` 为 false：同组设备请求的、设备组撤掉被移除的组员（§8），只删信任与担保来路，不拉黑。
    private func removeTrust(_ peerID: UUID, blocks: Bool) {
        if let grant = identity.peer(id: peerID)?.relayGrant { revokeRelayGrant(grant) }
        try? identity.revoke(id: peerID, blocks: blocks)
        trustedPeers = identity.trustedPeers()
        refreshCustomListener()
        refreshVouches(notify: false)
        for connection in connections.values where connection.peerID == peerID {
            connection.close()
        }
    }

    // MARK: - 担保

    /// 和这台设备同一组的设备（它自己、它的担保者、经同一组担保的其它设备）。
    func familyMembers(of peerID: UUID) -> [UUID] {
        RemoteVouchPolicy.familyMembers(of: peerID, trusted: trustedPeers, vouches: peerVouches)
    }

    /// 撤销整组。远控进程在服务时逐台转过去（`revoke` 自己会转）。
    func revokeFamily(of peerID: UUID) {
        for id in familyMembers(of: peerID) { revoke(id) }
    }

    /// 一台已认证的设备请本机记下同一个人的另一台设备（`RemoteHostConnection` 收到 `vouchDevice` 时调）。
    func handleVouch(_ request: RemoteVouchRequest, voucherID: UUID, voucherName: String) -> RemoteVouchResult {
        let decision = RemoteVouchPolicy.decide(request, voucherID: voucherID, hostID: localID, enabled: vouchPolicy(),
                                                isBlocked: identity.isBlocked(request.deviceID),
                                                existing: identity.peer(id: request.deviceID))
        switch decision {
        case .notAllowed(let reason):
            AppLogger.info("远控：\(voucherName) 想为「\(request.name)」开通，本机没有允许担保", category: RemoteLog.category)
            return RemoteVouchResult(requestID: request.requestID, outcome: .notAllowed, reason: reason)
        case .rejected(let reason):
            AppLogger.info("远控：拒绝 \(voucherName) 为「\(request.name)」开通：\(reason)", category: RemoteLog.category)
            return RemoteVouchResult(requestID: request.requestID, outcome: .rejected, reason: reason)
        case .alreadyTrusted:
            approvePendingPairings()
            let internet = allowsInternetAccess(request.deviceID)
            return RemoteVouchResult(requestID: request.requestID, outcome: .alreadyTrusted, internetAccess: internet,
                                     relay: internet ? relayConfig(forPeer: request.deviceID) : nil)
        case .add:
            break
        }
        let peer = RemotePeer(id: request.deviceID, name: request.name, publicKey: request.publicKey, pairedAt: Date(),
                              model: request.model, platform: request.platform)
        let vouch = RemotePeerVouch(deviceID: request.deviceID, deviceName: request.name, vouchedBy: voucherID,
                                    voucherName: voucherName,
                                    family: RemoteVouchPolicy.family(of: voucherID, vouches: identity.vouches()),
                                    vouchedAt: Date())
        do {
            // 先记来路再信任：信任写进去了、来路没记上的话，这台设备在列表里就像是手动配对的，整组撤销漏掉它。
            try identity.recordVouch(vouch)
            try trust(peer)
        } catch {
            return RemoteVouchResult(requestID: request.requestID, outcome: .rejected,
                                     reason: String(localized: "这台 Mac 没能保存：\(error.localizedDescription)"))
        }
        // 权限只继承、不放大：担保者此刻能经公网接入，新设备才能。
        let internet = allowsInternetAccess(voucherID)
        if internet { grantInternetAccess(request.deviceID) }
        AppLogger.notice("远控：\(voucherName) 为「\(request.name)」开通了远程控制（公网接入：\(internet ? "是" : "否")）",
                         category: RemoteLog.category)
        refreshVouches(notify: true)
        approvePendingPairings()
        let relay = internet ? relayConfig(forPeer: request.deviceID) : nil
        return RemoteVouchResult(requestID: request.requestID, outcome: .added, internetAccess: internet, relay: relay)
    }

    /// 同一组的另一台设备说这台被移出了设备组：撤销它（断开、吊销它的中继证书，同 `revoke`），但**不拉黑**
    /// （docs/remote-device-group-design.md §8）：那是设备组的决定，不是这台 Mac 主人的；设备找回来重新进组后，
    /// 组员再替它开通要能成功。Mac 主人在 Mac 上撤销的照旧拉黑（`revoke`）。
    ///
    /// 资历（§18）：只能撤自己、自己的上游、比自己晚加到这台 Mac 的（`RemoteVouchPolicy.decideRevoke`，否则 `notSenior`）；
    /// 撤上游时留下那一串里最早加到这台 Mac 的那台（`RemoteVouchPolicy.survivor`），请求者不是那台就连自己一起撤，
    /// 回执里带上 `requesterRevoked`。
    ///
    /// 在连接所在的进程里执行：远控进程在服务时就在远控进程里，信任表的写入经 `persistSecret` 回到 App 的钥匙串，
    /// App 不在时排队（同配对、担保）。XPC 协议没有为此改动。
    func handleSiblingRevoke(_ request: RemoteSiblingRevokeRequest, requesterID: UUID,
                             requesterName: String) -> RemoteSiblingRevokeResult {
        let trusted = identity.trustedPeers()
        let vouches = identity.vouches()
        let outcome = RemoteVouchPolicy.decideRevoke(request, requesterID: requesterID,
                                                     existing: trusted.first { $0.id == request.deviceID },
                                                     vouches: vouches, trusted: trusted)
        switch outcome {
        case .revoked:
            let id = request.deviceID
            let key = request.publicKey
            let name = trusted.first { $0.id == id }?.displayName ?? id.uuidString
            let keeper = RemoteVouchPolicy.survivor(revoking: id, requester: requesterID, trusted: trusted, vouches: vouches)
            let removed = RemoteVouchPolicy.cascade(from: id, keeping: keeper, trusted: trusted.map(\.id), vouches: vouches)
            let requesterRevoked = removed.contains(requesterID)
            AppLogger.notice("远控：\(requesterName) 撤销了同一组的「\(name)」（移出了设备组）"
                             + (requesterRevoked && id != requesterID ? "，留下更早加入的设备，请求者一并撤掉" : ""),
                             category: RemoteLog.category)
            // 下一拍再撤：撤的可能是发请求的这台自己（撤自己，或者它不是那一串里最早的），撤销会断开它的连接，先让结果发出去。
            Task { @MainActor [weak self] in
                // 这一拍之间被重新配对、换了钥匙的不撤。
                guard let self, self.identity.peer(id: id)?.publicKey == key else { return }
                self.removeVouchedSubtree(of: id, keeping: keeper)
            }
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .revoked, requesterRevoked: requesterRevoked)
        case .notTrusted:
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .notTrusted)
        case .notInFamily:
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .notInFamily,
                                             reason: String(localized: "在这台 Mac 上它不是由你的设备开通的，要到 Mac 上撤销"))
        case .notSenior:
            let name = trusted.first { $0.id == request.deviceID }?.displayName ?? request.deviceID.uuidString
            AppLogger.info("远控：\(requesterName) 想撤销更早加入、又不是它上游的「\(name)」，不撤", category: RemoteLog.category)
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .notSenior,
                                             reason: String(localized: "它比本机更早加入这台 Mac，需由更早加入的组员或在 Mac 上撤销"))
        }
    }

    // MARK: - 设备组（这台 Mac 自己是组员）

    /// 设备组：把组里的一台设备记成主控端，来路记成这台 Mac 自己（`RemotePeerVouch.vouchedBy == localID`，
    /// 设置里显示「由设备组添加」）。规则同担保（`handleVouch`，担保者换成本机）：Mac 主人撤销过（拉黑）的不加，
    /// 关了「允许担保」不加，已经认识的公钥不同不替换；公网接入照新配对设备的默认值（不开，担保者是本机，不在公网名单里），
    /// 已经认识、又勾着公网接入的照旧给中继证书。
    ///
    /// 由 App 里的设备组调（远控进程不读名册）。远控进程在服务时转给它（`RemoteHostAgentCommand.groupAddController`），
    /// 它的信任表与担保记录照常经 `persistSecret` 写回 App；转不过去（远控进程不在、版本太旧不认这个操作）回 nil。
    func groupAddController(_ request: RemoteVouchRequest) async -> RemoteVouchResult? {
        if let agent {
            guard let reply = await agent.send(.groupAddController(RemoteHostAgentJSON.encode(request))), reply.ok,
                  let data = reply.data else { return nil }
            return RemoteHostAgentJSON.decode(RemoteVouchResult.self, from: data)
        }
        return handleGroupController(request)
    }

    /// 设备组：组员被移除了，撤掉它（断开、吊销中继证书、不拉黑）。只撤公钥对得上、而且是经担保（设备组或别的设备）
    /// 记下的；Mac 主人在这台 Mac 上手动配对的不动（那要在 Mac 上撤）。远控进程在服务时转给它，转不过去回 nil。
    func groupDropController(_ request: RemoteSiblingRevokeRequest) async -> RemoteSiblingRevokeResult? {
        if let agent {
            guard let reply = await agent.send(.groupDropController(RemoteHostAgentJSON.encode(request))), reply.ok,
                  let data = reply.data else { return nil }
            return RemoteHostAgentJSON.decode(RemoteSiblingRevokeResult.self, from: data)
        }
        return handleGroupDrop(request)
    }

    /// `groupAddController` 在本进程里的那一步。
    func handleGroupController(_ request: RemoteVouchRequest) -> RemoteVouchResult {
        handleVouch(request, voucherID: localID, voucherName: localName)
    }

    /// `groupDropController` 在本进程里的那一步。
    func handleGroupDrop(_ request: RemoteSiblingRevokeRequest) -> RemoteSiblingRevokeResult {
        guard let peer = identity.peer(id: request.deviceID), peer.publicKey == request.publicKey else {
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .notTrusted)
        }
        guard identity.vouches()[request.deviceID] != nil else {
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .notInFamily,
                                             reason: String(localized: "它是在这台 Mac 上手动配对的，要在这里撤销"))
        }
        AppLogger.notice("远控：「\(peer.displayName)」已被移出设备组，撤掉", category: RemoteLog.category)
        // 请求者是这台 Mac 自己（不是主控端），没有要留的；被连带撤掉的组员下一轮由设备组重新记下。
        removeVouchedSubtree(of: request.deviceID, keeping: nil)
        return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .revoked)
    }

    /// 同组撤销、设备组撤掉被移除的组员：撤 `root`，连同一层层由它担保的主控端，都不拉黑、各自吊销中继证书、断开
    /// （`RemoteVouchPolicy.cascade`）；`keeping`（`RemoteVouchPolicy.survivor` 挑的那台）留下，它的来路改挂
    /// （`RemoteVouchPolicy.reanchor`，只改担保记录，信任表里的 `pairedAt` 不动）。
    /// 手动配对的、Mac 主人拉黑过的都不受影响（拉黑的本来就不在信任表里，`revoke(blocks: false)` 也不解除拉黑）。
    private func removeVouchedSubtree(of root: UUID, keeping: UUID?) {
        let vouches = identity.vouches()
        let trusted = identity.trustedPeers()
        let removed = RemoteVouchPolicy.cascade(from: root, keeping: keeping, trusted: trusted.map(\.id), vouches: vouches)
        if let keeping, let record = vouches[keeping] {
            let anchored = RemoteVouchPolicy.reanchor(record, root: root, removed: removed, hostID: localID, trusted: trusted,
                                                      vouches: vouches)
            if anchored != record { try? identity.recordVouch(anchored) }
        }
        if removed.count > 1 {
            AppLogger.notice("远控：连带撤掉由它担保的 \(removed.count - 1) 台设备", category: RemoteLog.category)
        }
        for id in removed { removeTrust(id, blocks: false) }
    }

    /// 重读担保记录；`notify` 时对新出现的每一条回调 `onDeviceVouched`。
    private func refreshVouches(notify: Bool) {
        let now = identity.vouches()
        guard now != peerVouches else { return }
        // 只算新记下的（以前没有、或重新担保过）：同组撤销后改挂来路不算，不然 App 会为它再发一次通知。
        let added = now.values.filter { peerVouches[$0.deviceID]?.vouchedAt != $0.vouchedAt }
        peerVouches = now
        guard notify else { return }
        for vouch in added.sorted(by: { $0.vouchedAt < $1.vouchedAt }) { onDeviceVouched(vouch) }
    }

    // MARK: - 会话与接管

    /// 会话列表，按 Mac 上的标签顺序排（`TerminalSessionRegistry.orderedEntries`），每条带上排位。
    func sessionInfos() -> [RemoteSessionInfo] {
        let ordered = sessions.orderedSessions()
        listedTabOrder = ordered.map(\.id)
        return ordered.enumerated().map { index, entry in
            RemoteSessionInfo(id: entry.id, serverID: entry.serverID, serverName: entry.serverName, title: entry.title,
                              windowKind: entry.windowKind, connectedAt: entry.connectedAt,
                              controlledBy: controllers[entry.id].flatMap { connections[$0.connection]?.peerName },
                              tabTitle: entry.tabTitle, order: index)
        }
    }

    /// 此刻有程序状态的会话（订阅时的全量快照）。
    func programStatusSnapshot() -> [RemoteProgramStatusUpdate.Entry] {
        sessions.orderedSessions().compactMap { entry in
            entry.program.map { RemoteProgramStatusUpdate.Entry(sessionID: entry.id, status: RemoteProgramStatus($0)) }
        }
    }

    /// 接入、看列表之前要等的：Mac 刚重启时本机终端还没接回来。
    func waitForSessionRestoration() async {
        if let sessionRestoration { await sessionRestoration() }
        await sessions.waitUntilRestored()
    }

    /// 某个连接接管一个会话。之前接管它的另一个连接收到「已被接管」并断开该终端。
    func claim(sessionID: UUID, connection: RemoteHostConnection, channel: UInt32) {
        if let previous = controllers[sessionID],
           previous.connection != connection.id || previous.channel != channel,
           let holder = connections[previous.connection] {
            holder.detach(channel: previous.channel, notify: true, reason: String(localized: "已被 \(connection.peerName) 接管"))
        }
        controllers[sessionID] = (connection.id, channel)
        lastRemoteInput = Date()
        controllersChanged()
    }

    func isController(sessionID: UUID, connection: RemoteHostConnection, channel: UInt32) -> Bool {
        guard let current = controllers[sessionID] else { return false }
        return current.connection == connection.id && current.channel == channel
    }

    func release(sessionID: UUID, connection: RemoteHostConnection, channel: UInt32) {
        guard isController(sessionID: sessionID, connection: connection, channel: channel) else { return }
        controllers.removeValue(forKey: sessionID)
        controllersChanged()
    }

    private func controllersChanged() {
        updateActivity()
        for connection in connections.values { connection.sendSessions() }
        onStateChange?()
    }

    /// 手机发来了输入，或刚接入一个终端。
    func noteRemoteInput() {
        lastRemoteInput = Date()
        updateActivity()
    }

    /// 手机正在收输出。可能很频繁，所以调用方应当节流。
    func noteRemoteOutput() {
        lastRemoteOutput = Date()
        updateActivity()
    }

    /// 有人在用终端时别让 Mac 闲置睡眠，不然手机那头会突然断掉（规则见 `RemoteSleepPolicy`）；有人在看屏幕时
    /// 连显示器也不让熄（熄屏后 ScreenCaptureKit 不出帧，手机上就是一张冻住的画面）。
    private func updateActivity() {
        var options: ProcessInfo.ActivityOptions = []
        let now = Date()
        if !controllers.isEmpty,
           RemoteSleepPolicy.holdsAwake(now: now, lastInput: lastRemoteInput, lastOutput: lastRemoteOutput) {
            options.insert(.idleSystemSleepDisabled)
            scheduleActivityRecheck(now: now)
        }
        if desktopViewer != nil || !agentViewers.isEmpty {
            options.formUnion([.idleSystemSleepDisabled, .idleDisplaySleepDisabled])
        }
        guard options != activityOptions else { return }
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        activityOptions = options
        if !options.isEmpty {
            activity = ProcessInfo.processInfo.beginActivity(
                options: options, reason: desktopViewer != nil ? "手机正在远程查看屏幕" : "手机正在远程控制终端")
        }
    }

    /// 不用了不会有人来通知，到点自己重算一次。
    private func scheduleActivityRecheck(now: Date) {
        guard activityRecheck == nil else { return }
        let expiry = RemoteSleepPolicy.expiry(lastInput: lastRemoteInput, lastOutput: lastRemoteOutput)
        let delay = max(1, (expiry ?? now).timeIntervalSince(now))
        activityRecheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.activityRecheck = nil
            self.updateActivity()
        }
    }

    // MARK: - 桌面

    /// 某个连接开了桌面流：之前在看的另一台设备收到「已被接管」并结束它的全部桌面流；
    /// 同一条连接并发开多个窗口流时互不挤掉，共享同一位 `desktopViewer`。
    func claimDesktop(connection: RemoteHostConnection, channel: UInt32, canControl: Bool, watching: Bool = false) {
        if let previous = desktopViewer, previous.connection != connection.id {
            activeDesktopChannels.removeAll()
            if let holder = connections[previous.connection] {
                // 新的流接着就用屏幕：不报「没人看了」，免得无头 Mac 的虚拟屏在这一下被拆掉。
                holder.stopAllDesktops(notify: true, reason: String(localized: "已被 \(connection.peerName) 接管"),
                                       handsOff: true)
            }
        }
        let existing = desktopViewer?.connection == connection.id ? desktopViewer : nil
        activeDesktopChannels.insert(channel)
        desktopViewer = DesktopViewer(
            connection: connection.id,
            channel: existing?.channel ?? channel,
            deviceName: connection.peerName,
            canControl: (existing?.canControl ?? false) || canControl,
            isControlling: existing?.isControlling ?? false,
            hasAudio: existing?.hasAudio ?? false,
            isWatching: (existing?.isWatching ?? true) && watching)
        desktopEnvironment.displaysInUse(true)
        updateActivity()
    }

    // MARK: - 锁屏时没放回去的窗口

    /// 为窗口模式调过大小、结束时没能放回去的窗口（锁着屏，辅助功能改不动）和它该回去的位置。
    /// 记在服务端：连接断了也要等到解锁后放回去。
    private var pendingWindowRestores: [UInt32: CGRect] = [:]
    private var windowRestoreRetry: Task<Void, Never>?

    /// 窗口没能放回 `frame`：解锁后再放。同一个窗口已经排着时留着先排的那个（那才是它最初的位置）。
    func restoreWindowLater(_ id: UInt32, frame: CGRect) {
        if pendingWindowRestores[id] == nil { pendingWindowRestores[id] = frame }
        AppLogger.notice("远程桌面：窗口没能放回 \(Int(frame.width))×\(Int(frame.height)) 点（Mac 锁着屏？），解锁后再放",
                         category: RemoteLog.category)
        guard windowRestoreRetry == nil else { return }
        windowRestoreRetry = Task { [weak self] in
            await self?.retryWindowRestores()
            self?.windowRestoreRetry = nil
        }
    }

    func hasPendingWindowRestore(_ id: UInt32) -> Bool { pendingWindowRestores[id] != nil }

    /// 又有设备要看这个窗口、还要调它的大小：不再替它放回去，交给那条流（结束时放回这个位置）。
    func takePendingWindowRestore(_ id: UInt32) -> CGRect? {
        pendingWindowRestores.removeValue(forKey: id)
    }

    /// 和开流时等着调大小（`RemoteHostConnection.awaitWindowFit`）同一个节奏：锁着时隔一阵试一次，
    /// 解锁后每次都试，试够 `RemoteWindowFitWait.unlockGrace` 还放不回去就算了（App 不让改）。
    private func retryWindowRestores() async {
        let clock = ContinuousClock()
        var lastTry = clock.now
        var unlockedAt: ContinuousClock.Instant?
        while !Task.isCancelled, !pendingWindowRestores.isEmpty {
            try? await Task.sleep(for: RemoteHostConnection.windowFitPollInterval)
            guard !Task.isCancelled else { return }
            let environment = desktopEnvironment
            if environment.isScreenLocked() {
                unlockedAt = nil
                guard clock.now - lastTry >= RemoteHostConnection.windowFitLockedRetry else { continue }
            } else if unlockedAt == nil {
                unlockedAt = clock.now
            }
            lastTry = clock.now
            for id in Array(pendingWindowRestores.keys) {
                // 等着的时候可能被新开的流接走了。
                guard let frame = pendingWindowRestores[id] else { continue }
                guard await environment.restoreWindow(id, frame) else { continue }
                guard pendingWindowRestores[id] == frame else { continue }
                pendingWindowRestores[id] = nil
                AppLogger.notice("远程桌面：窗口放回了 \(Int(frame.width))×\(Int(frame.height)) 点", category: RemoteLog.category)
            }
            if let unlockedAt, clock.now - unlockedAt >= RemoteWindowFitWait.unlockGrace, !pendingWindowRestores.isEmpty {
                AppLogger.notice("远程桌面：解锁后还是放不回 \(self.pendingWindowRestores.count) 个窗口，不再试",
                                 category: RemoteLog.category)
                for id in pendingWindowRestores.keys where !hasActiveWindowStream(windowID: id) {
                    environment.abandonWindow(id)
                }
                pendingWindowRestores.removeAll()
            }
        }
    }

    /// 跨连接检查是否还有其他活跃桌面流正在看同一窗口，供 `abandonWindow` 前校验，避免多连接误撤虚拟舞台。
    func hasActiveWindowStream(windowID: UInt32, excluding connectionID: UUID? = nil) -> Bool {
        connections.values.contains { connection in
            guard connection.id != connectionID else { return false }
            return connection.hasActiveWindowStream(windowID: windowID)
        }
    }

    // MARK: - 服务端级自动解锁与幕帘协调

    /// 确保服务端统一挂好本机解除幕帘回调与外部锁屏通知监听（幂等，绝不由单条连接互相覆盖）。
    func ensureScreenControlWired() {
        guard let controller = screenController else { return }
        if controller.onLocalCurtainRelease == nil {
            controller.onLocalCurtainRelease = { [weak self] in
                self?.handleLocalCurtainRelease()
            }
        }
        if externalLockObserver == nil {
            externalLockObserver = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleExternalScreenLocked()
                }
            }
        }
    }

    /// 登记一个幕帘 / 远控解锁持有者。
    func registerCurtainHolder(_ id: UUID, unlocked: Bool) {
        curtainHolders.insert(id)
        if unlocked { serverRemotelyUnlocked = true }
        ensureScreenControlWired()
    }

    /// 释放一个持有者：仅当最后一个持有者离开且曾远程解锁或幕帘仍开着时才锁屏并撤幕帘。
    func releaseCurtainHolder(_ id: UUID) {
        guard curtainHolders.remove(id) != nil, curtainHolders.isEmpty else { return }
        if let controller = _screenController, serverRemotelyUnlocked || controller.isCurtained {
            lockAndDisableCurtainFromServer(controller)
        }
        serverRemotelyUnlocked = false
    }

    /// 重新查一次「锁屏直操」插件。返回给主控端看的原因（`autoUnlockIssue`）变没变。
    @discardableResult
    func refreshAutoUnlockIssue() async -> Bool {
        let state = await screenController?.passwordlessUnlockState
        autoUnlockReady = state == .installed
        let issue: RemoteDesktopAutoUnlockIssue? = switch state {
        case .notInstalled: .pluginMissing
        case .outdated: .pluginOutdated
        case .installed, nil: nil
        }
        defer { autoUnlockIssue = issue }
        return issue != autoUnlockIssue
    }

    /// Single-Flight 自动解锁入口：多个并发桌面流 / Computer Use 请求同时遇到锁屏时共用同一次 `autoUnlock`，
    /// 绝不互相踩踏撤幕帘；若当前已处于远控解锁或幕帘态，也把 `holderID` 登记进持有者集合共享生命周期。
    /// 返回 `true` 表示 `holderID` 已登记，调用方早退或结束时必须调用 `releaseCurtainHolder(holderID)`。
    func acquireAutoUnlockIfNeeded(holderID: UUID, controllerName: String) async -> Bool {
        guard let controller = screenController else { return false }
        ensureScreenControlWired()

        func awaitInFlight(_ task: Task<RemoteUnlockAttempt, Never>) async -> Bool {
            inFlightAutoUnlockWaiters += 1
            let attempt = await task.value
            inFlightAutoUnlockWaiters -= 1
            guard attempt == .unlocked else { return false }
            guard !Task.isCancelled, !inLocalCurtainReleaseCooldown, !controller.isLocked else {
                if curtainHolders.isEmpty, inFlightAutoUnlockWaiters == 0,
                   serverRemotelyUnlocked || controller.isCurtained {
                    lockAndDisableCurtainFromServer(controller)
                    serverRemotelyUnlocked = false
                }
                return false
            }
            registerCurtainHolder(holderID, unlocked: true)
            return true
        }

        if let existing = inFlightAutoUnlock {
            return await awaitInFlight(existing)
        }
        if !controller.isLocked {
            if serverRemotelyUnlocked || controller.isCurtained {
                registerCurtainHolder(holderID, unlocked: false)
                return true
            }
            return false
        }
        guard desktopEnvironment.isUnlockEnabled(), !inLocalCurtainReleaseCooldown else { return false }
        await refreshAutoUnlockIssue()
        guard autoUnlockReady else {
            AppLogger.notice("远程桌面：锁屏授权插件未安装或需更新，跳过免密码自动解锁", category: RemoteLog.category)
            return false
        }
        guard !Task.isCancelled else { return false }

        // await 期间可能有并发请求已启动 single-flight 或已解锁，重新核对。
        if let existing = inFlightAutoUnlock {
            return await awaitInFlight(existing)
        }
        if !controller.isLocked {
            if serverRemotelyUnlocked || controller.isCurtained {
                registerCurtainHolder(holderID, unlocked: false)
                return true
            }
            return false
        }
        guard desktopEnvironment.isUnlockEnabled(), !inLocalCurtainReleaseCooldown else { return false }

        inFlightAutoUnlockGeneration &+= 1
        let generation = inFlightAutoUnlockGeneration
        let task = Task<RemoteUnlockAttempt, Never> { @MainActor [weak self] in
            let attempt = await controller.autoUnlock {
                _ = controller.enableCurtain(controllerName: controllerName)
            }
            guard let self else { return attempt }
            if attempt == .unlocked {
                if !controller.isCurtained {
                    _ = controller.enableCurtain(controllerName: controllerName)
                }
                self.serverRemotelyUnlocked = true
                AppLogger.info("远程桌面：已通过锁屏授权插件免密码解锁并进入幕帘", category: RemoteLog.category)
            } else if controller.isCurtained, self.curtainHolders.isEmpty {
                controller.setCurtain(false)
            }
            if self.inFlightAutoUnlockGeneration == generation {
                self.inFlightAutoUnlock = nil
            }
            return attempt
        }
        inFlightAutoUnlock = task
        return await awaitInFlight(task)
    }

    private func lockAndDisableCurtainFromServer(_ controller: any RemoteScreenController) {
        lastSelfLockInitiatedAt = ContinuousClock().now
        controller.lockAndDisableCurtain()
    }

    /// 服务端级本机解除幕帘广播：记冷却、断开全部连接的桌面流并终止全部活跃 Computer Use 会话。
    private func handleLocalCurtainRelease() {
        noteLocalCurtainRelease()
        lastSelfLockInitiatedAt = ContinuousClock().now
        for connection in Array(connections.values) {
            connection.stopAllDesktops(notify: true, reason: String(localized: "已在 Mac 上解除帘幕"))
        }
        for viewer in agentViewers {
            connections[viewer.connection]?.stopComputerUse(channel: viewer.channel, reason: .stoppedOnMac, notify: true)
        }
        agentViewers.removeAll()
        updateActivity()
        curtainHolders.removeAll()
        if let controller = _screenController, serverRemotelyUnlocked || controller.isCurtained {
            lockAndDisableCurtainFromServer(controller)
        }
        serverRemotelyUnlocked = false
    }

    /// 监听外部锁屏通知（如 Apple Silicon 实体 Touch ID 锁屏键）：若在远控存活期间收到非本进程发起的锁屏，
    /// 立即安全撤掉幕帘并记入 15 秒冷却期，防止黑屏挡住系统登录界面或远端重连立即再次自动解锁。
    private func handleExternalScreenLocked() {
        guard let controller = _screenController else { return }
        let selfInitiated = lastSelfLockInitiatedAt.map { ContinuousClock().now - $0 < Self.selfLockSuppressionWindow } ?? false
        guard !selfInitiated else { return }
        let remoteActive = !curtainHolders.isEmpty || desktopViewer != nil || !agentViewers.isEmpty
            || controller.isCurtained || serverRemotelyUnlocked
        guard remoteActive else { return }
        AppLogger.notice("远程桌面：检测到外部锁屏，安全撤掉幕帘并进入冷却期", category: RemoteLog.category)
        noteLocalCurtainRelease()
        controller.teardownCurtainIfLocked()
        curtainHolders.removeAll()
        serverRemotelyUnlocked = false
        for connection in connections.values {
            connection.sendScreenState()
        }
    }

    /// 旁观请求先看一眼：别的连接正看着这台 Mac 时回它的设备名（开了会把它挤掉）；没人、或就是这条连接自己时回 nil。
    func otherDesktopViewer(than connection: RemoteHostConnection) -> String? {
        guard let viewer = desktopViewer, viewer.connection != connection.id else { return nil }
        return viewer.deviceName
    }

    /// `handsOff`：换流，新的流紧接着 `claimDesktop`。这时不告诉显示器「没人看了」：会话中接上过真显示器的
    /// 无头 Mac 一听到就立刻拆虚拟屏，而新流正建在那块屏上（`RemoteHeadlessDisplay.scheduleRelease`）。
    func releaseDesktop(connection: RemoteHostConnection, channel: UInt32, handsOff: Bool = false) {
        guard let viewer = desktopViewer, viewer.connection == connection.id,
              activeDesktopChannels.remove(channel) != nil || viewer.channel == channel else { return }
        if activeDesktopChannels.isEmpty {
            desktopViewer = nil
            if !handsOff { desktopEnvironment.displaysInUse(false) }
            updateActivity()
        } else if viewer.channel == channel, let remaining = activeDesktopChannels.first {
            desktopViewer?.channel = remaining
        }
    }

    func desktopInputStarted(connection: RemoteHostConnection, channel: UInt32) {
        guard let viewer = desktopViewer, viewer.connection == connection.id,
              activeDesktopChannels.contains(channel) || viewer.channel == channel,
              !viewer.isControlling else { return }
        desktopViewer?.isControlling = true
    }

    /// 远控设置变了（如打开 / 关闭「允许远程解锁」）：把最新的锁屏状态推给正在看屏幕的手机，解锁入口立刻随之变化。
    func desktopSettingsChanged() {
        if let agent { return agent.post(.desktopSettingsChanged) }
        guard let viewer = desktopViewer else { return }
        connections[viewer.connection]?.lockSituationChanged()
    }

    func desktopAudioChanged(connection: RemoteHostConnection, channel: UInt32, on: Bool) {
        guard let viewer = desktopViewer, viewer.connection == connection.id,
              activeDesktopChannels.contains(channel) || viewer.channel == channel,
              viewer.hasAudio != on else { return }
        desktopViewer?.hasAudio = on
    }

    /// Mac 上关了「允许传输声音」：正在送的声音停掉（画面不受影响）。
    func endDesktopAudio(reason: String) {
        if let agent { return agent.post(.endDesktopAudio(reason)) }
        guard let viewer = desktopViewer, let holder = connections[viewer.connection] else { return }
        holder.stopAllAudio(notify: reason)
    }

    /// 在 Mac 上结束桌面流（指示条上的「断开」、关掉开关）。
    func endDesktop(reason: String) {
        if let agent { return agent.post(.endDesktop(reason)) }
        if !desktopEnvironment.isEnabled() {
            // 关掉了远程桌面：所有连接的窗口拓扑推送一起停（不只是正在看的那条）。
            for connection in connections.values { connection.stopWindowTopology() }
        }
        guard let viewer = desktopViewer, let holder = connections[viewer.connection] else {
            activeDesktopChannels.removeAll()
            desktopViewer = nil
            updateActivity()
            return
        }
        holder.stopAllDesktops(notify: true, reason: reason)
    }

    // MARK: - 程序的屏幕会话（computer use）

    func claimAgentViewer(connection: RemoteHostConnection, channel: UInt32, agentName: String, canControl: Bool) {
        agentViewers.removeAll { $0.connection == connection.id }
        agentViewers.append(AgentViewer(connection: connection.id, channel: channel, deviceName: connection.peerName,
                                        agentName: agentName, canControl: canControl))
        updateActivity()
        onStateChange?()
    }

    func releaseAgentViewer(connection: RemoteHostConnection, channel: UInt32) {
        let before = agentViewers.count
        agentViewers.removeAll { $0.connection == connection.id && $0.channel == channel }
        guard agentViewers.count != before else { return }
        updateActivity()
        onStateChange?()
    }

    /// 在 Mac 上结束一个程序会话（指示条上的「停止」）：主控端收到 `stoppedOnMac`，人的远程桌面不受影响。
    func endComputerUse(connection: UUID, channel: UInt32) {
        if let agent { return agent.post(.endComputerUseSession(connection: connection, channel: channel)) }
        guard let holder = connections[connection] else {
            agentViewers.removeAll { $0.connection == connection && $0.channel == channel }
            updateActivity()
            return
        }
        holder.stopComputerUse(channel: channel, reason: .stoppedOnMac, notify: true)
    }

    /// 结束全部程序会话（Mac 上关了「允许远程桌面」）。
    func endComputerUse(reason: RemoteComputerUseClose.Reason = .stoppedOnMac) {
        if let agent { return agent.post(.endComputerUse) }
        for viewer in agentViewers {
            connections[viewer.connection]?.stopComputerUse(channel: viewer.channel, reason: reason, notify: true)
        }
        agentViewers.removeAll()
        updateActivity()
    }

    /// 当前桌面流的发送端读数（探针用）。
    var desktopStats: RemoteDesktopStreamerStats? {
        guard let viewer = desktopViewer else { return nil }
        return connections[viewer.connection]?.desktopStats
    }

    /// 当前这一轮观察链的代次。`start()` 每次挂新链时加一，旧链醒来对不上就自行结束。
    private var observationGeneration = 0

    private func observeSessions(generation: Int) {
        sessions.observe(RemoteHostSessionObserver(
            sessionsChanged: { [weak self] alive in
                guard let self, self.isRunning, generation == self.observationGeneration else { return }
                for connection in self.connections.values { connection.sessionsChanged(alive: alive) }
            },
            // 程序可能每秒改很多次标题（Claude Code 的转圈动画），所以标签名不走即时通道，
            // 第一次变化后等一个间隔，把这段时间的变化合成一次推送。
            titlesChanged: { [weak self] in self?.scheduleTabTitlePush(generation: generation) },
            // 程序状态不节流：「等待确认」要马上到手机上。同一轮主线程里的多次变化由观察回调合成一次。
            programStatusChanged: { [weak self] in
                guard let self, self.isRunning, generation == self.observationGeneration else { return }
                self.pushProgramStatusChanges()
            },
            // Mac 上重排、拆分、跨组拖动标签：重发会话列表，设备上的标签跟着换顺序。新开、关掉标签时列表已经随之发过了。
            orderChanged: { [weak self] in
                guard let self, self.isRunning, generation == self.observationGeneration else { return }
                if self.sessions.orderedSessions().map(\.id) != self.listedTabOrder {
                    for connection in self.connections.values { connection.sendSessions() }
                }
            },
            // Code 标签页：会话增减、结束、选中、位置马上推；只是标题、记录路径变了同标签名一样节流。
            codeTabsChanged: { [weak self] in
                guard let self, self.isRunning, generation == self.observationGeneration else { return }
                self.codeTabsChanged(generation: generation)
            },
            // 控制台：状态、聊天的版本号变了马上推（设备据此取新的聊天记录）。
            consolesChanged: { [weak self] in
                guard let self, self.isRunning, generation == self.observationGeneration else { return }
                for connection in self.connections.values { connection.sendConsolesIfChanged() }
            }))
    }

    private func codeTabsChanged(generation: Int) {
        let current = sessions.codeTabs()
        let titlesOnly = current.map { $0.sameShape(as: observedCodeTabs) } ?? false
        observedCodeTabs = current
        guard titlesOnly else {
            for connection in connections.values { connection.sendCodeTabsIfChanged() }
            return
        }
        guard codeTabPush == nil else { return }
        codeTabPush = Task { [weak self] in
            try? await Task.sleep(for: RemoteConstants.tabTitlePushInterval)
            guard let self, generation == self.observationGeneration else { return }
            self.codeTabPush = nil
            guard self.isRunning else { return }
            for connection in self.connections.values { connection.sendCodeTabsIfChanged() }
        }
    }

    private func currentProgramReports() -> [UUID: ProgramStatusRecord] {
        var reports: [UUID: ProgramStatusRecord] = [:]
        for entry in sessions.orderedSessions() {
            if let report = entry.program { reports[entry.id] = report }
        }
        return reports
    }

    private func pushProgramStatusChanges() {
        let current = currentProgramReports()
        let previous = pushedProgramReports
        pushedProgramReports = current
        let changed = Set(current.keys).union(previous.keys).filter { current[$0] != previous[$0] }
        guard !changed.isEmpty else { return }
        let update = RemoteProgramStatusUpdate(replacesAll: false, entries: changed.sorted { $0.uuidString < $1.uuidString }.map {
            RemoteProgramStatusUpdate.Entry(sessionID: $0, status: current[$0].map(RemoteProgramStatus.init))
        })
        for connection in connections.values { connection.sendProgramStatus(update) }
    }

    private func scheduleTabTitlePush(generation: Int) {
        guard isRunning, generation == observationGeneration, tabTitlePush == nil else { return }
        tabTitlePush = Task { [weak self] in
            try? await Task.sleep(for: RemoteConstants.tabTitlePushInterval)
            // 旧代次的任务（start() 已经撤掉它）不碰 tabTitlePush：那里可能已经是新代次的任务。
            guard let self, generation == self.observationGeneration else { return }
            self.tabTitlePush = nil
            guard self.isRunning else { return }
            for connection in self.connections.values { connection.sendSessions() }
        }
    }
}

// MARK: - 远控进程

/// App 侧到远控进程的一条连接（`RemoteHostAgentBridge`）。
@MainActor
protocol RemoteHostAgentLink: AnyObject {
    /// 发一个操作，不等结果。
    func post(_ command: RemoteHostAgentCommand)
    /// 发一个操作，等它的结果。远控进程不在时回 nil。
    func send(_ command: RemoteHostAgentCommand) async -> RemoteHostAgentCommandReply?
}

extension RemoteHostServer {
    /// 远控进程里：把此刻的状态打包给 App。
    func agentState() -> RemoteHostAgentState {
        var state = RemoteHostAgentState()
        switch status {
        case .stopped: state.status = .stopped
        case .listening: state.status = .listening
        case .failed(let message): state.status = .failed(message)
        }
        state.port = port
        state.customStatus = customStatus
        state.connectedDevices = connectedDevices
        state.connectedPeerIDs = connectedPeerIDs.sorted { $0.uuidString < $1.uuidString }
        state.pairingRequests = pairingRequests.map {
            .init(id: $0.id, deviceName: $0.deviceName, code: $0.code, deviceSymbol: $0.deviceSymbol)
        }
        state.pairingInvitation = pairingInvitation?.url.absoluteString
        state.desktopViewer = desktopViewer.map {
            .init(connection: $0.connection, channel: $0.channel, deviceName: $0.deviceName, canControl: $0.canControl,
                  isControlling: $0.isControlling, hasAudio: $0.hasAudio, isWatching: $0.isWatching ? true : nil)
        }
        state.agentViewers = agentViewers.map {
            .init(connection: $0.connection, channel: $0.channel, deviceName: $0.deviceName, agentName: $0.agentName,
                  canControl: $0.canControl)
        }
        state.relayState = relayLink.map { link in
            switch link.state {
            case .connecting: .connecting
            case .registered: .registered
            case .failed(let message): .failed(message)
            case .superseded: .superseded
            case .stopped: .stopped
            }
        }
        state.relayRunningVersion = relayUpdates.runningVersion
        let controllers = connectedControllers()
        state.controllers = controllers.map {
            .init(deviceID: $0.deviceID, name: $0.name, platform: $0.platform, sharesFiles: $0.sharesFiles, sessions: $0.sessions)
        }
        for controller in controllers {
            for session in controller.sessions { state.sessionControllers[session] = controller.deviceID }
        }
        return state
    }

    /// App 侧：照远控进程报来的状态显示。
    func applyAgentState(_ state: RemoteHostAgentState) {
        switch state.status {
        case .stopped: status = .stopped
        case .listening: status = .listening
        case .failed(let message): status = .failed(message)
        }
        port = state.port
        customStatus = state.customStatus
        if connectedDevices != state.connectedDevices { connectedDevices = state.connectedDevices }
        let peers = Set(state.connectedPeerIDs)
        if connectedPeerIDs != peers { connectedPeerIDs = peers }
        let requests = state.pairingRequests.map {
            PairingRequest(id: $0.id, deviceName: $0.deviceName, code: $0.code, deviceSymbol: $0.deviceSymbol ?? "iphone")
        }
        if pairingRequests != requests { pairingRequests = requests }
        let invitation = state.pairingInvitation.flatMap(RemotePairingInvitation.init(scanned:))
        if pairingInvitation != invitation { pairingInvitation = invitation }
        let viewer = state.desktopViewer.map {
            DesktopViewer(connection: $0.connection, channel: $0.channel, deviceName: $0.deviceName, canControl: $0.canControl,
                          isControlling: $0.isControlling, hasAudio: $0.hasAudio, isWatching: $0.isWatching == true)
        }
        if desktopViewer != viewer { desktopViewer = viewer }
        // 老的远控进程不报这一项（nil）：当作没有程序会话。
        let agents = (state.agentViewers ?? []).map {
            AgentViewer(connection: $0.connection, channel: $0.channel, deviceName: $0.deviceName, agentName: $0.agentName,
                        canControl: $0.canControl)
        }
        if agentViewers != agents { agentViewers = agents }
        let relay: RemoteRelayHostLink.State? = state.relayState.map {
            switch $0 {
            case .connecting: .connecting
            case .registered: .registered
            case .failed(let message): .failed(message)
            case .superseded: .superseded
            case .stopped: .stopped
            }
        }
        if mirroredRelayState != relay { mirroredRelayState = relay }
        if relayUpdates.runningVersion != state.relayRunningVersion, let version = state.relayRunningVersion {
            relayUpdates.noteRunning(version)
        }
        mirroredControllers = state.controllers.map {
            Controller(deviceID: $0.deviceID, name: $0.name, platform: $0.platform, sharesFiles: $0.sharesFiles,
                       sessions: $0.sessions)
        }
        mirroredSessionControllers = state.sessionControllers
        // 配对、改名、撤销都由远控进程写回到 App 的钥匙串，这里跟着读一遍。
        let peersNow = identity.trustedPeers()
        if trustedPeers != peersNow { trustedPeers = peersNow }
    }

    /// App 侧：远控进程写回的一条身份存储（配对、改名、撤销、中继证书）。
    func agentPersistedIdentity() {
        let peersNow = identity.trustedPeers()
        if trustedPeers != peersNow { trustedPeers = peersNow }
        // 远控进程担保了一台设备：它写回的记录在这里比对出来，App 发通知。
        refreshVouches(notify: true)
    }

    /// App 侧：远控进程断开了（宽限期之外、或进程没了），状态回到未开启，等桥接重连或退回进程内服务。
    func agentDisconnected() {
        status = .stopped
        connectedDevices = []
        connectedPeerIDs = []
        pairingRequests = []
        pairingInvitation = nil
        activeDesktopChannels.removeAll()
        desktopViewer = nil
        agentViewers = []
        mirroredRelayState = nil
        mirroredControllers = []
        mirroredSessionControllers = [:]
    }
}

/// 这个进程不注册中继的原因。
nonisolated enum RemoteRelayRegistrationBlock: String, Equatable, Sendable {
    /// 不在 /Applications 或 ~/Applications 里的开发构建（启动参数 `-RemoteRelayAllowDevBuild YES` 可放开）。
    case developmentBuild
    /// 跑测试的宿主进程。
    case testHost

    static func current(isTestHost: Bool, isInstalled: Bool, arguments: [String]) -> Self? {
        if isTestHost { return .testHost }
        if isInstalled || AppInstallLocation.allowsDevBuildRelay(arguments: arguments) { return nil }
        return .developmentBuild
    }
}
