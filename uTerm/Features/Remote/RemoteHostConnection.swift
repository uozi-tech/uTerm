import CoreGraphics
import CryptoKit
import Foundation

/// Mac 端一台已连上的远控设备：握手、配对审批、会话列表、接入 / 断开、输入、尺寸。
///
/// 收到的消息从连接队列按先后顺序跳回主线程处理（`DispatchQueue.main` 是先进先出的，按键顺序
/// 不会乱）。输出则反过来：镜像订阅者有新字节时，在连接队列上直接取、合并、加密、发送，
/// 不经过主线程。桌面流的确认、输入、关键帧请求也不经主线程，在连接队列上直接交给发送端
///（见 `RemoteDesktopRoute`）；只有开流 / 停流这种低频控制回主线程。
@MainActor
final class RemoteHostConnection {
    let id = UUID()
    /// 接入的时刻（日志：握手、开流各在接入后多久）。
    let createdAt = ContinuousClock.now
    let link: RemoteLink
    /// 连接没断就持有着服务端：关闭通知要晚一拍才到，收尾（放回窗口、停采集、撤虚拟屏）还要用它。
    /// 和服务端的 `connections` 互相持有，由 `didClose` 里的 `connectionClosed` 断开。
    let server: RemoteHostServer
    private let pump: RemoteOutputPump
    /// 同一条连接最多同时推多少个独立窗口流（受 Media Engine 硬编并发约束）。
    static let maxConcurrentWindowStreams = 16

    enum DesktopStreamTargetKey: Hashable {
        case fullDisplay
        case virtualDisplay
        case window(UInt32)
    }

    final class DesktopStreamSlot {
        let channel: UInt32
        let streamer: RemoteDesktopStreamer
        /// 看的是哪块显示器；只看一个窗口时是开流那一刻窗口所在的那块。
        let displayID: UInt32
        let windowID: UInt32?
        let windowOwnerPID: pid_t?
        let virtualDisplayOwnerID: UUID?
        let canControl: Bool
        let watching: Bool
        let wantsCursorImages: Bool
        let ownsPointer: Bool
        let usesDatagrams: Bool
        /// 该流在 `RemoteHostServer` 上登记的幕帘 / 远控解锁持有者 ID；停流时交还给服务端协调锁屏。
        var curtainHolderID: UUID?
        var windowStream: (windowID: UInt32, maxWidth: Int, maxHeight: Int)?
        var frontTask: Task<Void, Never>?
        var refitTask: Task<Void, Never>?
        /// 实时拖拽改尺寸期间合并高频 refit（只保留最新目标尺寸，消除排队积压延迟）。
        var queuedRefit: RemoteDesktopFit?
        var fitWaitTask: Task<Void, Never>?
        var pendingFit: CGSize?
        /// 只看一个窗口时主控端最近要的大小。
        var wantedFit: CGSize?
        /// 上次调完时窗口的大小（App 有最小尺寸时比要的大）：过一会儿不是它了，说明被别的动作改走了。
        var settledSize: CGSize?
        /// 上次调的时候够不着窗口（停在别的桌面上、锁着屏）：够得着了再调一次。
        var awaitsReach = false
        /// 按 `wantedFit` 补调过几次。
        var fitCorrections = 0
        var fitKeepTask: Task<Void, Never>?
        /// 看的时候把窗口放在虚拟屏上：输入按进程投递、主控端又要了大小（没要大小的是 Mac 上的独立窗口，窗口留在原处）。
        var stagesWindow = false

        init(channel: UInt32, streamer: RemoteDesktopStreamer, displayID: UInt32, windowID: UInt32?,
             windowOwnerPID: pid_t? = nil,
             virtualDisplayOwnerID: UUID? = nil, canControl: Bool, watching: Bool,
             wantsCursorImages: Bool, ownsPointer: Bool, usesDatagrams: Bool,
             curtainHolderID: UUID? = nil,
             windowStream: (windowID: UInt32, maxWidth: Int, maxHeight: Int)?) {
            self.channel = channel
            self.streamer = streamer
            self.displayID = displayID
            self.windowID = windowID
            self.windowOwnerPID = windowOwnerPID
            self.virtualDisplayOwnerID = virtualDisplayOwnerID
            self.canControl = canControl
            self.watching = watching
            self.wantsCursorImages = wantsCursorImages
            self.ownsPointer = ownsPointer
            self.usesDatagrams = usesDatagrams
            self.curtainHolderID = curtainHolderID
            self.windowStream = windowStream
        }

        func cancelTasks() {
            frontTask?.cancel()
            frontTask = nil
            refitTask?.cancel()
            refitTask = nil
            queuedRefit = nil
            fitWaitTask?.cancel()
            fitWaitTask = nil
            pendingFit = nil
            fitKeepTask?.cancel()
            fitKeepTask = nil
        }
    }

    let desktopRoute: RemoteDesktopRoute
    /// 当前活跃的桌面流（支持同一连接并发多路独立窗口流，按通道号索引）。
    var desktops: [UInt32: DesktopStreamSlot] = [:]
    /// 当前占用共享 UDP/P2P 视频数据报通道的桌面流通道号（同一连接最多 1 路走数据报，其余并发流走可靠通道）。
    var activeVideoDatagramChannel: UInt32?
    /// 当前桌面流上的声音（手机打开了扬声器才有）。
    var audios: [UInt32: RemoteAudioStreamer] = [:]
    /// 只采一个 App 的那些通道：几扇独立窗口各放各的，互不相干；整台 Mac 的声音同时只放一路。
    var appAudioChannels: Set<UInt32> = []
    /// 程序的屏幕会话（computer use，同一连接最多一个）。和桌面流互不相干。
    var computerUse: RemoteComputerUseSession?
    /// 每开一次声音 +1，手机据此认出新的一条声音流（序号从头算）。
    /// 声音流号：开新声音流、声音中途换档都从这里取（换档在连接队列上，所以要加锁）。
    let audioStreams = RemoteAudioStreamNumbers()
    /// 手机每发一次开 / 关声音就 +1（收到时同步加）。开声音要先 hop 一次再开采集，这期间又收到了关或新的开，
    /// 旧的那次就作废：不然「开了马上关」时关先执行、扑空，开随后照样把声音流开起来。
    var audioRequestGenerations: [UInt32: Int] = [:]
    /// 手机认得声音消息（`desktop-audio`）。
    var peerSupportsAudio = false
    /// 对端能解无损声音（声明了 `desktopAudioLossless`）。
    var peerSupportsAudioLossless = false
    /// 对端认得 `programStatus`（老设备收到会当未知消息断开整条连接）。本机也要声明过才推。
    private var peerTakesProgramStatus = false
    /// 对端握手里报的终端引擎版本；快照格式和本机不互认时改发回放流，对端不认回放流就不让它接入终端。
    private var peerTerminalEngine: String?
    /// 两端都声明了 `terminal-replay`（对端认得回放流，本机会发）。
    private var peerTakesTerminalReplay = false
    /// 对端认得 `codeTabs`（老设备收到会当未知消息断开整条连接）。本机也要声明过才推。
    private var peerTakesCodeTabs = false
    private var sentCodeTabs = false
    /// 对端认得控制台（66–68）。本机也要声明过才推、才认请求。
    private var peerTakesConsoles = false
    private var sentConsoles: RemoteConsolesUpdate?

    /// 对端设备名与 ID（握手后才有）。
    private(set) var peerName = ""
    private(set) var peerID: UUID?
    /// 对端握手时报的长期公钥（握手后才有）。等审批时据此判断它是不是刚由别的途径记进了信任表。
    private(set) var peerKey: Data?
    /// 对端握手时报的平台（`RemoteDevicePlatform`）。老版本不报。
    private(set) var peerPlatform: String?
    /// 对端握手时报的机型商品名。老版本不报。
    private(set) var peerModel: String?
    /// 这条连接不是人点开的（`RemoteHello.quiet`）。
    private(set) var isQuiet = false
    /// 通过认证的时刻。同一台设备连着不止一条时，用最新的那条。
    private(set) var authorizedAt: Date?

    /// 在 Mac 上给这台设备改了名：正连着的这条立刻换成新名字，不用等它重连。
    func peerRenamed(to name: String) {
        peerName = name
    }
    /// 手机声明了会定时 ping（老手机空闲时不发任何东西，不能按无声断开）。
    private var peerSendsHeartbeat = false
    /// 手机认得 `desktopClipboard`（老手机收到会当未知消息断开整条连接）。
    var peerTakesClipboard = false
    /// 互传文件、截图（见 `RemoteHostConnection+Share`）：令牌账本在连接队列上用，其余状态在主线程。
    let shareHost: RemoteShareHost
    let share = RemoteHostShareState()
    /// 为桌面流调过大小的窗口和它们原来的位置（按窗口号索引）：流结束时放回去。
    var desktopWindowRestores: [UInt32: CGRect] = [:]
    /// 兼容旧单窗口测试断言。
    var desktopWindowRestore: (id: UInt32, frame: CGRect)? {
        get { desktopWindowRestores.first.map { ($0.key, $0.value) } }
        set {
            desktopWindowRestores.removeAll()
            if let newValue { desktopWindowRestores[newValue.id] = newValue.frame }
        }
    }
    /// 停流后等一小会儿再把窗口放回去的任务（按窗口号索引）。主控端转屏、折叠时是「停流 → 按新尺寸再开」，两条消息前后脚到：
    /// 立刻还原的话，还原和新的调大小是两个互不相干的异步动作，谁后落地不一定——还原落在后面，窗口就回到原来的
    /// 大尺寸，画面等于没适配（2026-11-17 真机）。所以先等着，新的开流来了就取消，接着用同一份原位置。
    var windowRestoreTasks: [UInt32: Task<Void, Never>] = [:]
    static let windowFrontInterval: Duration = .seconds(1)
    static let windowRestoreGrace: Duration = .milliseconds(600)
    /// 等窗口调好时多久看一次锁屏状态（读会话字典，零点几毫秒）。解开了马上调。
    static let windowFitPollInterval: Duration = .milliseconds(250)
    /// 调完大小之后隔多久核对一次；够不着窗口时也按这个间隔看它回来没有。
    static let windowFitKeepInterval: Duration = .seconds(1)
    /// 核对发现大小不对，同一个要的大小最多补调几次。
    static let maximumFitCorrections = 3
    /// 还锁着时每隔多久再试着调一次：说不定只是刚醒来那一下调不动（显示器重新配置）。
    static let windowFitLockedRetry: Duration = .seconds(2)
    /// 手机认得远程解锁 / 帘幕相关消息（`desktopScreenState` 等）。
    var peerSupportsUnlock = false
    /// 对端认得解锁结果里的 `inputBlocked`。
    var peerSupportsUnlockOutcomes = false
    /// 这条桌面流的锁屏状态监听（当前在看屏幕时才挂）。
    var lockObservers: [NSObjectProtocol] = []
    /// 正在执行解锁（按键序列 + 轮询）：同时来的第二个请求直接拒掉，免得两串按键交错。
    var unlockInFlight = false
    /// 对端认得屏上验证框的报告与回应（`desktop-auth-prompt`）。
    var peerSupportsAuthPrompt = false
    var peerSupportsNativeTouch = false
    var nativeTouchOpening = false
    /// 正在送原生触摸的桌面通道。
    var nativeTouchChannels: Set<UInt32> = []
    /// 主控端认得窗口列表里的 App 图标（`desktop-window-icons`）。
    var peerSupportsWindowIcons = false
    /// 主控端支持同一连接并发多路窗口流（`desktop-multi-stream`）。
    var peerSupportsMultiStream = false
    /// 主控端声明支持雷电 RDMA 零编码数据面（`rdma-raw-v1`）。
    private var peerSupportsRDMARaw = false
    /// 主控端声明支持单 3-QP 全双工共享 RDMA 会话（`rdma-duplex-v1`）。
    private var peerSupportsRDMAFullDuplex = false
    /// 主控端声明支持跨屏拖拽窗口（`desktop-screen-bridge`）。
    private var peerSupportsScreenBridgeFeature = false
    private var peerSupportsShare = false
    private var peerSyncsClipboard = false
    private(set) var peerTakesDraggedFiles = false
    private(set) var peerTakesGestures = false
    /// 该连接已收到主控端发来的 94 号 `screenBridgeSync`（说明它属于主控端 `RemoteScreenBridgeCoordinator` 而非设备组快通道探针）。
    var hasScreenBridgeSync = false
    /// 对端报来它允许本机的键鼠操作它（94 号）。没报按不允许算。
    var screenBridgeAcceptsPointer = false
    /// 上一次请它接键鼠没接成。同一台 Mac 还有别的连接时先用别的。
    var screenBridgeFailedRelay = false
    /// 已由 `.returnCommit` / 一键收回主动落位的窗口号，随后的 `.desktopStop` 不再触发旧坐标还原。
    var suppressedRestoreWindowIDs: Set<UInt32> = []
    /// 本条局域网连接上的雷电 RDMA 零编码发送通道（支持本连接多路并发窗口流共享；不通或拆除后自动热回退 HEVC）。
    /// 谁来协商、什么时候重试由 server 统一定（`RemoteHostServer.requestRDMA` / `rebalanceRDMA`）：本机只有一路。
    var rdmaSender: RemoteRDMASenderChannel? {
        didSet { rdmaBox.current = rdmaSender }
    }
    /// 推流端每帧从这里取当前通道：通道重建后已经在推的流也跟得上。
    let rdmaBox = RemoteRDMASenderBox()
    /// 发出了要约、还没连通也没失败。
    var rdmaNegotiating = false
    /// 每建一个通道 +1；通道的回调、等协商的任务按它认出自己是不是过时了。
    private var rdmaGeneration: UInt64 = 0
    /// 融合模式窗口拓扑监控器（主控端订阅时启动，断连、退订或 Mac 上关了远程桌面时停止）。
    var windowTopologyMonitor: (any RemoteDesktopWindowTopologyMonitoring)?
    /// 每次订阅 / 退订 +1：订阅时要先等授权查询，等的时候退订了，回来就不该再建监控器。
    var windowTopologySubscription: UInt64 = 0
    /// 定时看屏上有没有验证框或密码安全输入态变化（开着桌面流时挂）与上次报出去的状态。
    var authPromptWatch: Task<Void, Never>?
    var lastAuthPrompt: RemoteDesktopAuthPrompt?
    var lastSecureInput = false
    /// 各桌面通道上次报出去的菜单栏高度（没显示的不在里面）。
    var lastMenuBarHeights: [UInt32: Double] = [:]
    var lastShortcuts: [String: RemoteSystemShortcut]?
    /// 上次推给主控端的「帘幕盖没盖着这块屏」，按通道。
    var lastCurtainCovers: [UInt32: Bool] = [:]
    /// 试过、发现不收密码的框（窗口号）：不再报给主控端。进程名认不出框里有没有密码框（沙盒里 AX 读不到），
    /// 只有叫到前台、改用密码之后才知道。
    var nonPasswordAuthPrompts: Set<UInt32> = []
    /// 正在回应验证框（切前台、打字、等结果）：同时来的第二个请求直接拒掉。
    var authPromptInFlight = false
    /// 光标形状的轮询（开流请求要了 `cursorImages` 才挂）与上次发出的形状。
    var cursorShapeTimer: Timer?
    var lastCursorSignature: Int?
    /// 独立键鼠（`ownsPointer == true`）窗口通道的虚拟光标形态轮询状态。
    struct VirtualCursorProbeState {
        var lastPoint: CGPoint?
        var lastNormalized: CGPoint?
        var lastKind: RemoteVirtualCursorKind?
        var inFlight = false
        var warmupRetry = false
        var lastActiveAt: ContinuousClock.Instant = .now
        var lastProbeAt: ContinuousClock.Instant? = nil
    }
    var virtualCursorStates: [UInt32: VirtualCursorProbeState] = [:]
    /// 从哪条路进来的。公网路径规则更严：不弹审批框，没配对过的只认邀请凭据。
    let origin: RemoteConnectionOrigin
    private var peerSupportsRelayConfig = false
    /// 对端握手时声明了 `file-sharing`。
    private(set) var peerSharesFilesFeature = false
    /// 本机向这台主控端发出、还在等应答的文件请求。
    nonisolated let fileWaiters = RemoteFileWaiters()
    private var keyConfirmed = false
    private var keyConfirmationWaiter: CheckedContinuation<Bool, Never>?
    private(set) var isAuthorized = false
    /// 外部 Provider 临时会话的 ID 与权限边界；nil 表示普通 uTerm 配对连接。
    private(set) var providerSessionID: String?
    private(set) var providerCanControl = true
    private(set) var providerAllowShell = true
    var isProviderSession: Bool { providerSessionID != nil }

    func applyProviderGrant(_ grant: RemoteProviderSessionGrant) {
        providerSessionID = grant.sessionID
        providerCanControl = grant.canControl
        providerAllowShell = grant.allowShell
    }
    private var subscribedToSessions = false
    var isClosed = false
    var nextChannel: UInt32 = 1
    /// 接入的耗时记账（落盘日志）：从收到请求到回出结果，含等终端接回、经 XPC 交给 App、钉尺寸。按通道号认。
    private var attachTally = RemoteAttachTally()
    private var attachKeys: [UInt32: UUID] = [:]
    /// 按目标（整屏或指定窗口号）记录最近一次开流代数：并发开不同窗口互不打断，同一目标的后发者胜。
    var desktopStartGenerations: [DesktopStreamTargetKey: UInt32] = [:]
    private var attachments: [UInt32: Attachment] = [:]

    private struct Attachment {
        let sessionID: UUID
        let handle: any RemoteHostTerminalAttachment
    }

    init(link: RemoteLink, server: RemoteHostServer, origin: RemoteConnectionOrigin = .localNetwork) {
        self.link = link
        self.server = server
        self.origin = origin
        self.pump = RemoteOutputPump(link: link)
        self.desktopRoute = RemoteDesktopRoute(queue: link.queue)
        self.shareHost = RemoteShareHost(link: link)
        self.pump.onOutputSent = { [weak server] in
            DispatchQueue.main.async { MainActor.assumeIsolated { server?.noteRemoteOutput() } }
        }
    }

    func start() {
        let pump = self.pump
        let desktopRoute = self.desktopRoute
        let fileWaiters = self.fileWaiters
        let shareHost = self.shareHost
        link.setHandlers(
            onMessage: { [weak self] message in
                if desktopRoute.handle(message) || shareHost.handle(message) { return }
                // 主控端对本机发出的文件请求的应答：在连接队列上直接交付，不经主线程（传文件时一秒几十条）。
                // 没在等的请求号（包括对端乱发的）直接丢掉。
                if message.kind == .fileReply {
                    fileWaiters.deliver(message.payload)
                    return
                }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(message) } }
            },
            onClose: { [weak self] error in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.didClose(error) } }
            },
            onWritable: { pump.drainOnQueue() }
        )
        Task { await handshake() }
    }

    func close() {
        link.close()
    }

    /// 握手里报给手机的能力。`desktop-unlock` 只表示「这台 Mac 认得解锁消息、会推锁屏状态」，与设置开关无关：
    /// 能力只在握手时交换一次，连接会一直留着，若随开关增减，打开开关后已有连接永远看不到解锁入口。
    /// 开关是否打开随锁屏状态（`unlockAvailable`）实时推送。
    private func advertisedFeatures() -> [String] {
        var features = server.localFeatures
        if origin.path != .localNetwork || isProviderSession {
            features = RemoteFeature.strippingNonLocalScreenBridgeFeatures(features)
        }
        if case .customAddress = origin {
            features = RemoteFeature.customAddressFeatures(features)
        }
        if server.desktopEnvironment.makeScreenController == nil {
            features.removeAll { $0 == RemoteFeature.desktopUnlock || $0 == RemoteFeature.desktopAuthPrompt }
        }
        if server.desktopEnvironment.shareBoard == nil {
            features.removeAll { [RemoteFeature.desktopShare, RemoteFeature.clipboardSync, RemoteFeature.screenBridgeFiles].contains($0) }
        }
        return features
    }

    // MARK: - 握手与配对

    private func handshake() async {
        do {
            let staticKey = try server.identity.localIdentity()
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            let hello = RemoteHello(version: RemoteConstants.protocolVersion, deviceID: server.localID,
                                    deviceName: server.localName, ephemeralKey: ephemeral.publicKey.rawRepresentation,
                                    staticKey: staticKey.publicKey.rawRepresentation,
                                    features: advertisedFeatures().isEmpty ? nil : advertisedFeatures(),
                                    deviceModel: RemoteDeviceModel.current(),
                                    platform: RemoteDevicePlatform.current.rawValue,
                                    terminalEngine: server.sessions.terminalEngine)
            let established = try await link.establish(role: .responder, hello: hello, staticKey: staticKey,
                                                       ephemeralKey: ephemeral, handshakeKeys: origin.handshakeKeys)
            let peer = established.peer
            peerName = peer.deviceName
            peerID = peer.deviceID
            peerKey = peer.staticKey
            peerPlatform = peer.platform
            peerModel = peer.deviceModel
            isQuiet = peer.quiet == true
            peerSendsHeartbeat = peer.supports(RemoteFeature.heartbeat)
            peerTakesClipboard = peer.supports(RemoteFeature.desktopClipboard)
            peerSupportsUnlock = peer.supports(RemoteFeature.desktopUnlock)
            peerSupportsUnlockOutcomes = peer.supports(RemoteFeature.desktopUnlockOutcomes)
            peerSupportsAuthPrompt = peer.supports(RemoteFeature.desktopAuthPrompt)
            peerSupportsNativeTouch = peer.supports(RemoteFeature.desktopNativeTouch)
            peerSupportsWindowIcons = peer.supports(RemoteFeature.desktopWindowIcons)
            peerSupportsMultiStream = peer.supports(RemoteFeature.desktopMultiStream)
            peerSupportsRDMARaw = peer.supports(RemoteFeature.rdmaRaw)
            peerSupportsRDMAFullDuplex = peer.supports(RemoteFeature.rdmaFullDuplex)
            peerSupportsScreenBridgeFeature = peer.supports(RemoteFeature.screenBridge)
            peerSupportsShare = peer.supports(RemoteFeature.desktopShare)
            peerSyncsClipboard = peer.supports(RemoteFeature.clipboardSync)
            peerTakesDraggedFiles = peer.supports(RemoteFeature.screenBridgeFiles) && server.localFeatures.contains(RemoteFeature.screenBridgeFiles)
            peerTakesGestures = peer.supports(RemoteFeature.screenBridgeGestures)
            peerSupportsAudio = peer.supports(RemoteFeature.desktopAudio)
            peerSupportsAudioLossless = peer.supports(RemoteFeature.desktopAudioLossless)
            peerTakesProgramStatus = peer.supports(RemoteFeature.programStatus)
                && server.localFeatures.contains(RemoteFeature.programStatus)
            peerTakesCodeTabs = peer.supports(RemoteFeature.codeTabs)
                && server.localFeatures.contains(RemoteFeature.codeTabs)
            peerTakesConsoles = peer.supports(RemoteFeature.consoles)
                && server.localFeatures.contains(RemoteFeature.consoles)
            peerTerminalEngine = peer.terminalEngine
            peerTakesTerminalReplay = peer.supports(RemoteFeature.terminalReplay)
                && server.localFeatures.contains(RemoteFeature.terminalReplay)
            peerSupportsRelayConfig = peer.supports(RemoteFeature.relayConfig)
            peerSharesFilesFeature = peer.supports(RemoteFeature.fileSharing)
            // 固定端口只接受已逐台放行的设备，不兑换邀请、不弹审批，也不依赖中继的信令。
            if case .customAddress = origin {
                guard peer.supports(RemoteFeature.customAddress), peer.supports(RemoteFeature.keyConfirmation) else {
                    throw RemoteProtocolError.pairingRejected
                }
                try await waitForKeyConfirmation()
                guard !isClosed else { throw RemoteProtocolError.pairingRejected }
                guard server.allowsCustomAccess(peer.deviceID, publicKey: peer.staticKey) else {
                    // 回一句「拒绝」再断开：对方已经证明了身份，知道是被这台 Mac 拒绝的才能给用户说明原因；
                    // 直接断开的话对方只看到「已断开」。
                    AppLogger.info("远控：拒绝未放行的设备经自定义地址连接", category: RemoteLog.category)
                    link.send(RemoteMessage(.pairing, payload: Data([RemotePairingState.rejected.rawValue])),
                              thenClose: RemoteProtocolError.pairingRejected)
                    return
                }
                try rememberRecognized(peer)
                authorize(.trusted)
                return
            }
            if case .internet(let expected, _, _) = origin {
                try await authorizeFromInternet(peer: peer, expected: expected)
                return
            }
            let macKey = staticKey.publicKey.rawRepresentation
            if case .providerBridge = origin {
                guard peer.supports(RemoteFeature.keyConfirmation) else {
                    throw RemoteProtocolError.handshakeFailed(String(localized: "对方没有证明自己持有私钥"))
                }
                try await waitForKeyConfirmation()
                guard !isClosed else { throw RemoteProtocolError.closed }
                guard let proof = peer.pairingProof,
                      let grant = server.redeemProviderSessionProof(proof, phoneKey: peer.staticKey, macKey: macKey) else {
                    link.send(RemoteMessage(.pairing, payload: Data([RemotePairingState.rejected.rawValue])),
                              thenClose: RemoteProtocolError.pairingRejected)
                    return
                }
                applyProviderGrant(grant)
                authorize(.approved)
                return
            }
            if server.localFeatures.contains(RemoteFeature.keyConfirmation) {
                // 不能按对方声明的能力决定要不要验：冒充者在握手里不报 key-confirm 就能跳过验证、被记进信任列表。
                // 远控随 2.0 首发，能连上来的手机都带这一能力。
                guard peer.supports(RemoteFeature.keyConfirmation) else {
                    throw RemoteProtocolError.handshakeFailed(String(localized: "对方没有证明自己持有私钥"))
                }
                try await waitForKeyConfirmation()
            }
            if let proof = peer.pairingProof,
               let grant = server.redeemProviderSessionProof(proof, phoneKey: peer.staticKey, macKey: macKey) {
                applyProviderGrant(grant)
                authorize(.approved)
                return
            }
            if server.identity.recognizes(id: peer.deviceID, publicKey: peer.staticKey) {
                try rememberRecognized(peer)
                authorize(.trusted)
                return
            }
            if let proof = peer.pairingProof, let redemption = server.redeemPairingProof(proof, phoneKey: peer.staticKey) {
                try server.trust(newPeer(from: peer, redemption: redemption))
                authorize(.approved)
                return
            }
            // 没见过的设备，或同一台设备换了长期密钥（重装过）：都要 Mac 上的人确认。
            sendPairing(.awaitingApproval)
            let approved = await server.requestApproval(
                connectionID: id, deviceName: peer.deviceName, code: established.verificationCode,
                deviceSymbol: RemoteDevicePlatform.symbol(platform: peer.platform, model: peer.deviceModel,
                                                          name: peer.deviceName))
            guard !isClosed else { return }
            guard approved else {
                link.send(RemoteMessage(.pairing, payload: Data([RemotePairingState.rejected.rawValue])),
                          thenClose: RemoteProtocolError.pairingRejected)
                return
            }
            // 等审批期间它已经由设备组 / 担保记进了信任表（`RemoteHostServer.approvePendingPairings`）：按认识的设备放行，
            // 不再当成在这台 Mac 上手动配对重记一遍——来路和配对时间（资历，§18）都不能被改掉。
            if server.identity.recognizes(id: peer.deviceID, publicKey: peer.staticKey) {
                try rememberRecognized(peer)
                authorize(.trusted)
                return
            }
            try server.trust(newPeer(from: peer))
            authorize(.approved)
        } catch {
            AppLogger.info("远控握手失败：\(error.localizedDescription)", category: RemoteLog.category)
            link.close(error)
        }
    }

    /// 公网来的连接：只认信令里打过招呼的那台设备，必须能证明持有私钥，且此刻仍被允许；
    /// 或者带着本机正在出示的邀请凭据（凭据绑定它的公钥，一次性），这时配对并替它开通公网接入。
    /// 任何一条不满足就断开。不弹审批框，否则任何拿到中继配置的人都能远程刷弹窗骗点击。
    private func authorizeFromInternet(peer: RemoteHello, expected: UUID) async throws {
        guard peer.deviceID == expected, peer.supports(RemoteFeature.keyConfirmation) else {
            throw RemoteProtocolError.handshakeFailed(String(localized: "公网连接的身份与信令不符"))
        }
        try await waitForKeyConfirmation()
        guard !isClosed else { throw RemoteProtocolError.closed }
        if server.identity.recognizes(id: peer.deviceID, publicKey: peer.staticKey),
           server.allowsInternetAccess(peer.deviceID) {
            try rememberRecognized(peer)
            authorize(.trusted)
            return
        }
        guard let proof = peer.pairingProof,
              let redemption = server.redeemPairingProof(proof, phoneKey: peer.staticKey) else {
            throw RemoteProtocolError.pairingRejected
        }
        try server.trust(newPeer(from: peer, redemption: redemption))
        server.grantInternetAccess(peer.deviceID)
        authorize(.approved)
    }

    /// 认出来的设备只跟着更新名字与机型。名字只在配对时记一次的话，手机改了名、或 App 后来拿到了真实设备名，
    /// Mac 上永远是旧的。公钥与配对时间不动。
    private func rememberRecognized(_ peer: RemoteHello) throws {
        guard var known = server.identity.peer(id: peer.deviceID) else { return }
        let reported = known
        let name = peer.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { known.name = name }
        // 老版本不报机型：保留上次记的，别清空。本机起的别名不动。
        if let model = peer.deviceModel { known.model = model }
        if let platform = peer.platform { known.platform = platform }
        guard known != reported else { return }
        try server.trust(known)
    }

    /// 新配上（或重新配对）的设备。之前发给它的中继证书留着；凭邀请配上的换成邀请里那张，旧的吊销。
    private func newPeer(from peer: RemoteHello, redemption: RemoteHostServer.PairingRedemption? = nil) -> RemotePeer {
        var trusted = RemotePeer(id: peer.deviceID, name: peer.deviceName, publicKey: peer.staticKey, pairedAt: Date(),
                                 model: peer.deviceModel, platform: peer.platform)
        let previous = server.identity.peer(id: peer.deviceID)?.relayGrant
        trusted.relayGrant = redemption?.relayGrant ?? previous
        if let previous, previous != trusted.relayGrant { server.revokeRelayGrant(previous) }
        return trusted
    }

    /// 等手机证明它真的持有握手里报的长期私钥。公钥是公开的，只凭握手消息信任会让冒充者被记进信任列表、
    /// 显示成「已连接」（虽然它解不开也发不出任何密文）。
    private func waitForKeyConfirmation() async throws {
        let timeout = server.keyConfirmationTimeout
        let confirmed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            if keyConfirmed || isClosed {
                continuation.resume(returning: keyConfirmed)
                return
            }
            keyConfirmationWaiter = continuation
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.finishKeyConfirmation(false)
            }
        }
        guard confirmed else { throw RemoteProtocolError.timeout }
    }

    private func finishKeyConfirmation(_ confirmed: Bool) {
        keyConfirmed = keyConfirmed || confirmed
        keyConfirmationWaiter?.resume(returning: keyConfirmed)
        keyConfirmationWaiter = nil
    }

    private func authorize(_ state: RemotePairingState) {
        isAuthorized = true
        authorizedAt = Date()
        enableShare(peerSupports: peerSupportsShare, syncsClipboard: peerSyncsClipboard)
        link.enableAutoPong()
        // 横幅、桌面指示条、设置里的「已连接」都按这个名字显示：在 Mac 上改过名就用改过的。
        if let peerID, let known = server.identity.peer(id: peerID) { peerName = known.displayName }
        AppLogger.notice("远控：\(self.peerName) 已确认身份（\(self.origin.path.label)，接入后 "
                         + "\(RemoteConnectTrace.millis(ContinuousClock.now - self.createdAt)) ms）", category: RemoteLog.category)
        sendPairing(state)
        // 公网连接不管对方声明什么都要判死，否则不发东西的连接会一直占着名额。
        if peerSendsHeartbeat || origin.isInternet { link.startSilenceWatch(limit: server.peerSilenceLimit) }
        server.connectionAuthorized(self)
        sendRelayConfigIfAllowed()
        server.requestRDMA(for: self, streaming: false)
    }

    var isRDMAActive: Bool { rdmaSender?.isActive == true }
    /// 占着本机那一路 RDMA：在协商，或已连通。
    var holdsRDMA: Bool { rdmaNegotiating || isRDMAActive }
    var hasActiveDesktops: Bool { !desktops.isEmpty }
    func hasActiveWindowStream(windowID: UInt32) -> Bool {
        desktops.values.contains { $0.windowID == windowID }
    }
    /// 这条连接能走雷电 RDMA：已认证、不经中继、对端声明了、本机有桥接。
    var canUseRDMA: Bool {
        isAuthorized && !isClosed && origin.path != .relay && peerSupportsRDMARaw
            && server.localFeatures.contains(RemoteFeature.rdmaRaw) && server.rdmaBridge != nil
    }

    /// 协商一次要多久算失败：对端查端口（`rdma_ctl` / `ibv_devinfo` 各最多 2 秒）+ 建 QP + 探活（1.5 秒）。
    /// 过了还没结果就当失败拆掉，别让一条不回话的连接一直占着本机这一路。
    static let rdmaNegotiationLimit: Duration = .seconds(10)

    /// 在这条连接上发起 RDMA 协商。只由 server 调（它决定本机那一路给谁）。
    func beginRDMANegotiation() {
        guard canUseRDMA, !holdsRDMA, let bridge = server.rdmaBridge else { return }
        let desktopRoute = self.desktopRoute
        rdmaGeneration &+= 1
        let generation = rdmaGeneration
        let sender = RemoteRDMASenderChannel(
            bridge: bridge,
            peerDeviceID: peerID,
            peerSupportsFullDuplex: peerSupportsRDMAFullDuplex,
            onInput: { channel, sequence, payload in
                desktopRoute.handleRDMAInput(channel: channel, sequence: sequence, payload: payload)
            },
            onActive: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.rdmaDidActivate(generation: generation) }
                }
            },
            onTeardown: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.endRDMA(generation: generation, notifyServer: true) }
                }
            }
        )
        rdmaSender?.close()
        rdmaSender = sender
        rdmaNegotiating = true
        AppLogger.info("雷电 RDMA：\(self.peerName) 的连接发起协商", category: RemoteLog.category)
        sender.startNegotiation(link: link)
        Task { [weak self] in
            await Self.waitForRDMANegotiation(sender, limit: Self.rdmaNegotiationLimit)
            // 连上了由 `onActive` 收尾；没连上（失败、对端不回话）在这里收尾，同一代只收一次。
            guard let self, generation == self.rdmaGeneration, self.rdmaNegotiating, !sender.isActive else { return }
            AppLogger.info("雷电 RDMA：\(self.peerName) 的连接协商未成，保持 HEVC", category: RemoteLog.category)
            // 对端可能还停在半路：告诉它拆掉，别让它那头以为还在协商。
            self.endRDMA(generation: generation, notifyServer: true, notifyPeer: true)
        }
    }

    /// 让出本机那一路 RDMA（server 要交给别的连接）：通知对端拆掉（它那头马上转非活跃，文件改走 TCP），
    /// 不再回报 server。
    func releaseRDMA(reason: String) {
        guard holdsRDMA else { return }
        AppLogger.notice("雷电 RDMA：\(self.peerName) 的连接让出数据面（\(reason)）", category: RemoteLog.category)
        endRDMA(generation: rdmaGeneration, notifyServer: false, notifyPeer: true)
    }

    /// 这条连接的 RDMA 上有 QP2 批量传输（文件）在途：此刻让出会把它打断。
    var hasRDMABulkTransferInFlight: Bool { rdmaSender?.isBulkTransferInFlight == true }

    /// 在途的批量传输全部结束时在主线程上调一次 `handler`；此刻没有在途的（或没有通道）也调一次。
    func notifyWhenRDMABulkIdle(_ handler: @escaping @MainActor @Sendable () -> Void) {
        guard let sender = rdmaSender else {
            DispatchQueue.main.async { MainActor.assumeIsolated { handler() } }
            return
        }
        // 通道在任意线程回调：标 @Sendable、自己切回主线程。
        sender.notifyWhenBulkIdle { @Sendable in
            DispatchQueue.main.async { MainActor.assumeIsolated { handler() } }
        }
    }

    /// 等协商有结果，最多等 `limit`。不靠通道自己的超时：到点就返回，别让开流一直等下去。
    nonisolated static func waitForRDMANegotiation(_ sender: RemoteRDMASenderChannel, limit: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = RemoteOnce(continuation)
            Task { await sender.waitForNegotiation(limit: limit); once.resume(()) }
            Task { try? await Task.sleep(for: limit); once.resume(()) }
        }
    }

    func rdmaDidActivate(generation: UInt64) {
        guard generation == rdmaGeneration, !isClosed else { return }
        rdmaNegotiating = false
        server.rdmaDidActivate(self)
        for slot in desktops.values {
            slot.streamer.rdmaDidActivate()
        }
    }

    /// 这一代通道结束了（拆除、协商失败、让出）：关掉它，推流端热回退 HEVC。代次先 +1，
    /// 关通道时再来的那次 `onTeardown` 就认得出是过时的。
    private func endRDMA(generation: UInt64, notifyServer: Bool, notifyPeer: Bool = false) {
        guard generation == rdmaGeneration else { return }
        rdmaGeneration &+= 1
        // 还在协商就结束的（没连上过）：流一直在走 HEVC，不用热回退、不必补关键帧。
        let wasActive = !rdmaNegotiating
        rdmaNegotiating = false
        let sender = rdmaSender
        rdmaSender = nil
        // 通道自己拆的（`onTeardown` 进来）此时已经拆完，这里什么都不会再发。
        sender?.close(notifyPeer: notifyPeer && !isClosed ? link : nil)
        if wasActive {
            for slot in desktops.values {
                slot.streamer.rdmaDidTeardown()
            }
        }
        if notifyServer, !isClosed { server.rdmaDidEnd(self) }
    }

    /// 把中继配置交给勾选过公网接入的设备。之后它在外面也连得上。
    func sendRelayConfigIfAllowed() {
        guard isAuthorized, !isProviderSession, peerSupportsRelayConfig, let peerID, server.allowsInternetAccess(peerID),
              let config = server.relayConfig(forPeer: peerID) else { return }
        link.send(RemoteMessage(.relayConfig, payload: RemoteJSON.encode(config)))
    }

    /// 公网接入被关掉，或这台设备被取消勾选：公网连接立刻断开。
    func enforceInternetPolicy() {
        guard case .internet = origin, let peerID, !server.allowsInternetAccess(peerID) else { return }
        link.close(RemoteProtocolError.pairingRejected)
    }

    private func sendPairing(_ state: RemotePairingState) {
        link.send(RemoteMessage(.pairing, payload: Data([state.rawValue])))
    }

    // MARK: - 消息

    private func handle(_ message: RemoteMessage) {
        if message.kind == .keyConfirm {
            finishKeyConfirmation(true)
            return
        }
        // 审批通过之前，对端说什么都不理。
        guard isAuthorized, !isClosed else { return }
        switch message.kind {
        case .subscribeSessions:
            guard providerAllowShell else {
                link.send(RemoteMessage(.sessions, payload: RemoteJSON.encode([RemoteSessionInfo]())))
                return
            }
            afterSessionRestoration { [weak self] in
                guard let self else { return }
                self.subscribedToSessions = true
                self.sendSessions()
                // 紧跟在列表后面：设备先认识这些会话，再拿到它们的状态。
                self.sendProgramStatus(RemoteProgramStatusUpdate(replacesAll: true,
                                                                 entries: self.server.programStatusSnapshot()))
            }
        case .attach:
            guard let request = try? RemoteJSON.decode(RemoteAttachRequest.self, from: message.payload) else { return }
            let channel = nextChannel
            nextChannel &+= 1
            guard providerAllowShell else {
                sendAttachResult(channel, request.sessionID, error: String(localized: "当前会话不允许打开终端"))
                return
            }
            // 通道号按请求到达的先后分配（对端靠回复里的通道号认出是哪一次接入），不等接回与 App 回话。
            let key = UUID()
            let arrived = ContinuousClock.now
            attachKeys[channel] = key
            attachTally.begin(key, at: arrived)
            afterSessionRestoration { [weak self] in
                let waited = ContinuousClock.now - arrived
                if waited >= .seconds(1), let self {
                    AppLogger.notice("远控：\(self.peerName) 的接入 \(request.sessionID.uuidString.prefix(8)) "
                                     + "等终端接回等了 \(RemoteConnectTrace.millis(waited)) ms", category: RemoteLog.category)
                }
                Task { await self?.attach(request, channel: channel) }
            }
        case .input:
            guard providerAllowShell else { return }
            attachments[message.channel]?.handle.write(message.payload)
            server.noteRemoteInput()
        case .resize:
            guard providerAllowShell, let attachment = attachments[message.channel],
                  let size = try? RemoteGridSize(decoding: message.payload) else { return }
            attachment.handle.resize(cols: Int(size.cols), rows: Int(size.rows), controller: peerName)
        case .detach:
            detach(channel: message.channel, notify: false)
        case .ping:
            link.send(RemoteMessage(.pong))
        case .openLocalShell:
            guard let request = try? RemoteJSON.decode(RemoteOpenLocalShellRequest.self, from: message.payload) else { return }
            guard providerAllowShell else {
                let reply = RemoteOpenLocalShellResult(requestID: request.requestID, sessionID: nil,
                                                       error: String(localized: "当前会话不允许新建终端"))
                link.send(RemoteMessage(.localShellOpened, payload: RemoteJSON.encode(reply)))
                return
            }
            openLocalShell(request)
        case .codeTabAction:
            guard providerAllowShell,
                  let action = try? RemoteJSON.decode(RemoteCodeTabAction.self, from: message.payload) else { return }
            performCodeTabAction(action)
        case .agentRequest:
            guard providerAllowShell, server.localFeatures.contains(RemoteFeature.agentSessions),
                  let request = try? RemoteJSON.decode(RemoteAgentRequest.self, from: message.payload) else { return }
            Task { [weak self] in
                guard let actor = self?.server.agentActions else { return }
                var reply = await actor.perform(request)
                guard let self, !self.isClosed else { return }
                reply.requestID = request.requestID
                self.link.send(RemoteMessage(.agentReply, payload: RemoteJSON.encode(reply)))
            }
        case .consoleRequest:
            guard providerAllowShell,
                  let request = try? RemoteJSON.decode(RemoteConsoleRequest.self, from: message.payload) else { return }
            performConsoleRequest(request)
        case .listLocalWorkspaces:
            guard providerAllowShell,
                  let request = try? RemoteJSON.decode(RemoteLocalWorkspacesRequest.self, from: message.payload) else { return }
            let reply = RemoteLocalWorkspaces(requestID: request.requestID, home: RemoteLocalShellOpener.realHome,
                                              directories: server.localShellOpener.workspaces())
            link.send(RemoteMessage(.localWorkspaces, payload: RemoteJSON.encode(reply)))
        case .closeSession:
            guard providerAllowShell,
                  let request = try? RemoteJSON.decode(RemoteCloseSessionRequest.self, from: message.payload) else { return }
            let device = peerName
            Task { [server] in
                let closed = await server.sessions.requestClose(sessionID: request.sessionID)
                AppLogger.info("远控：\(device) 关闭 Mac 上的会话 \(request.sessionID.uuidString.prefix(8))：\(closed ? "已关闭" : "没找到")",
                               category: RemoteLog.category)
            }
        case .arrangeSessions:
            guard providerAllowShell,
                  let request = try? RemoteJSON.decode(RemoteArrangeSessionsRequest.self, from: message.payload) else { return }
            Task { [server] in await server.sessions.requestArrange(order: request.order) }
        case .terminalImage:
            guard providerAllowShell,
                  let request = try? RemoteTerminalImageRequest(decoding: message.payload) else { return }
            deliverImage(request, channel: message.channel)
        case .fileRequest:
            handleFileRequest(message.payload)
        case .vouchDevice:
            guard !isProviderSession,
                  let request = try? RemoteJSON.decode(RemoteVouchRequest.self, from: message.payload),
                  let peerID else { return }
            let result = server.handleVouch(request, voucherID: peerID, voucherName: peerName)
            link.send(RemoteMessage(.vouchResult, payload: RemoteJSON.encode(result)))
        case .revokeSibling:
            guard !isProviderSession,
                  let request = try? RemoteJSON.decode(RemoteSiblingRevokeRequest.self, from: message.payload),
                  let peerID else { return }
            let result = server.handleSiblingRevoke(request, requesterID: peerID, requesterName: peerName)
            // 撤的可能就是自己：服务端下一拍才撤，结果先发出去。
            link.send(RemoteMessage(.revokeSiblingResult, payload: RemoteJSON.encode(result)))
        case .desktopStart:
            guard let request = try? RemoteJSON.decode(RemoteDesktopStartRequest.self, from: message.payload).sanitized() else { return }
            Task { await startDesktop(request) }
        case .desktopStop:
            stopDesktop(channel: message.channel, notify: false)
        case .desktopWindows:
            guard let request = try? RemoteJSON.decode(RemoteDesktopWindowListRequest.self, from: message.payload) else { return }
            Task { await listDesktopWindows(request) }
        case .desktopApps:
            guard let request = try? RemoteJSON.decode(RemoteDesktopAppsRequest.self, from: message.payload) else { return }
            Task { await listDesktopApps(request) }
        case .desktopAppLaunch:
            guard let request = try? RemoteJSON.decode(RemoteDesktopAppLaunchRequest.self, from: message.payload) else { return }
            Task { await launchDesktopApp(request) }
        case .desktopWindowRefit:
            guard let fit = try? RemoteJSON.decode(RemoteDesktopFit.self, from: message.payload).sanitized() else { return }
            refitDesktopWindow(fit, channel: message.channel)
        case .desktopCorners:
            guard let cuts = try? RemoteJSON.decode(RemoteDesktopCornerCuts.self, from: message.payload).sanitized(),
                  let slot = desktops[message.channel], slot.windowID == nil, slot.canControl else { return }
            server.windowCorners.update(.init(connection: id, channel: message.channel), display: slot.displayID, cuts: cuts)
        case .desktopWindowAction:
            guard let action = try? RemoteJSON.decode(RemoteDesktopWindowAction.self, from: message.payload) else { return }
            handleDesktopWindowAction(action, channel: message.channel)
        case .desktopMenuRequest:
            guard let req = try? RemoteJSON.decode(RemoteDesktopMenuRequest.self, from: message.payload) else { return }
            handleDesktopMenuRequest(req, channel: message.channel)
        case .desktopMenuInvoke:
            guard let inv = try? RemoteJSON.decode(RemoteDesktopMenuInvoke.self, from: message.payload) else { return }
            handleDesktopMenuInvoke(inv, channel: message.channel)
        case .desktopWindowTopologySubscribe:
            guard let sub = try? RemoteJSON.decode(RemoteDesktopWindowTopologySubscribe.self, from: message.payload) else { return }
            handleWindowTopologySubscribe(sub.enabled)
        case .systemStatsSubscribe:
            guard server.localFeatures.contains(RemoteFeature.systemStats),
                  let request = try? RemoteJSON.decode(RemoteSystemStatsSubscribe.self, from: message.payload) else { return }
            watchSystemStats(request.enabled)
        case .desktopUnlock:
            guard var request = try? RemoteJSON.decode(RemoteDesktopUnlockRequest.self, from: message.payload) else { return }
            let password = request.password
            request.password = ""
            handleUnlock(requestID: request.requestID, password: password, channel: message.channel)
        case .desktopNativeTouch:
            guard var request = try? RemoteJSON.decode(RemoteNativeTouchRequest.self, from: message.payload) else { return }
            let password = request.password
            request.password = nil
            openNativeTouch(requestID: request.requestID, password: password, channel: message.channel)
        case .desktopCurtain:
            guard let request = try? RemoteJSON.decode(RemoteDesktopCurtainRequest.self, from: message.payload) else { return }
            setCurtain(request.on, channel: message.channel)
        case .desktopAuthPrompt:
            guard var request = try? RemoteJSON.decode(RemoteDesktopAuthPromptRequest.self, from: message.payload) else { return }
            let password = request.password
            request.password = nil
            handleAuthPrompt(request, password: password, channel: message.channel)
        case .desktopAudio:
            guard let request = try? RemoteJSON.decode(RemoteDesktopAudioRequest.self, from: message.payload) else { return }
            audioRequestGenerations[message.channel, default: 0] += 1
            if request.enabled {
                let generation = audioRequestGenerations[message.channel] ?? 0
                Task { await startAudio(request, channel: message.channel, generation: generation) }
            } else {
                stopAudio(channel: message.channel, notify: nil)
            }
        case .computerUseOpen:
            guard providerAllowShell, server.localFeatures.contains(RemoteFeature.computerUse),
                  let request = try? RemoteJSON.decode(RemoteComputerUseOpenRequest.self, from: message.payload) else { return }
            Task { await openComputerUse(request) }
        case .computerUseRequest:
            guard providerAllowShell, let session = computerUse, session.channel == message.channel,
                  let request = try? RemoteJSON.decode(RemoteComputerUseRequest.self, from: message.payload) else { return }
            session.handle(request)
        case .computerUseClose:
            stopComputerUse(channel: message.channel, reason: .released, notify: false)
        case .rdmaOffer:
            guard let offer = try? RemoteJSON.decode(RemoteRDMAOffer.self, from: message.payload) else { return }
            rdmaSender?.handlePeerOffer(offer, link: link)
        case .rdmaReady:
            guard let ready = try? RemoteJSON.decode(RemoteRDMAReady.self, from: message.payload) else { return }
            rdmaSender?.handlePeerReady(ready)
        case .rdmaTeardown:
            guard let teardown = try? RemoteJSON.decode(RemoteRDMATeardown.self, from: message.payload) else { return }
            rdmaSender?.handlePeerTeardown(teardown)
        case .rdmaWake, .rdmaBulkReply:
            break
        case .rdmaBulkRequest:
            guard let request = try? RemoteJSON.decode(RemoteRDMABulkRequest.self, from: message.payload) else { return }
            if !providerAllowShell {
                link.send(RemoteMessage(.rdmaBulkReply, payload: RemoteJSON.encode(
                    RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: String(localized: "当前会话不允许文件访问")))))
                return
            }
            if RemoteSharePath.matches(request.path) {
                handleShareBulk(request)
                return
            }
            let op: RemoteFileOp = request.direction == .download ? .read : .write
            if let refusal = server.fileAccess.refusal(op) {
                link.send(RemoteMessage(.rdmaBulkReply, payload: RemoteJSON.encode(
                    RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: refusal.message))))
                return
            }
            server.noteRemoteInput()
            guard let rdmaSender else {
                link.send(RemoteMessage(.rdmaBulkReply, payload: RemoteJSON.encode(
                    RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: "RDMA inactive"))))
                return
            }
            rdmaSender.handleBulkRequest(request, link: link)
        case .desktopShare:
            guard !isProviderSession else { return }
            handleShare(message)
        case .screenBridgeSync:
            guard !isProviderSession, peerSupportsScreenBridge,
                  let sync = try? RemoteJSON.decode(RemoteScreenBridgeSync.self, from: message.payload).sanitized() else { return }
            hasScreenBridgeSync = true
            server.screenBridge.handleIncomingSync(sync, from: self)
        case .screenBridgeDrag:
            guard !isProviderSession, peerSupportsScreenBridge,
                  let event = try? RemoteJSON.decode(RemoteScreenBridgeDragEvent.self, from: message.payload).sanitized() else { return }
            server.screenBridge.handleIncomingDrag(event, from: self)
        case .desktopAck, .desktopInput, .desktopKeyframe, .desktopPaste, .desktopPasteChunk, .desktopVideoLost,
             .desktopPause, .desktopRegion, .desktopPasteFile, .desktopTouches:
            // 已在连接队列上交给发送端（`RemoteDesktopRoute`），不会走到这里。
            break
        case .keyConfirm, .relayConfig, .sessions, .attached, .output, .closed, .pong, .pairing, .desktopStarted, .desktopFrame,
             .desktopCursor, .desktopClipboard, .desktopLatency, .localShellOpened, .terminalImageResult, .localWorkspaces,
             .desktopScreenState, .desktopUnlockResult, .desktopNativeTouchResult, .desktopCursorImage, .desktopAudioFormat, .desktopAudioFrame,
             .linkAck, .linkFragment, .programStatus, .terminalSnapshot, .fileReply, .vouchResult, .revokeSiblingResult,
             .desktopWindowList, .desktopAppList, .desktopAppLaunchResult, .desktopGeometry, .desktopMenuSnapshot, .desktopPopupOverlay, .desktopWindowTopology, .desktopAuthPromptResult, .codeTabs, .codeTabActionResult,
             .consoles, .consoleReply, .agentReply, .lanDatagramPort, .computerUseOpened, .computerUseReply, .systemStats:
            break
        }
    }

    /// 一条文件请求：过门禁，交给辅助程序，把应答发回去。主程序不解释内容，只为了记日志看一眼头。
    /// 应答不计入终端输出的背压：主控端自己限着在途的请求数，这里计进去的话传文件时镜像的终端会以为链路堵了。
    private func handleFileRequest(_ payload: Data) {
        let access = server.fileAccess
        let link = self.link
        let send: @Sendable (Data) -> Void = { reply in
            link.queue.async {
                link.sendOnQueue(RemoteMessage(.fileReply, channel: RemoteConstants.fileChannel, payload: reply),
                                 countsTowardBackpressure: false)
            }
        }
        guard let (request, _) = try? RemoteFileCodec.decode(RemoteFileRequest.self, from: payload) else {
            send(RemoteFileCodec.packReply(.failure(RemoteFileCodec.requestID(of: payload) ?? UUID(),
                                                    RemoteFileError(.invalid, String(localized: "请求解不开"))), compress: false))
            return
        }
        guard providerAllowShell else {
            send(RemoteFileCodec.packReply(.failure(request.id, RemoteFileError(.disabled, String(localized: "当前会话不允许文件访问"))),
                                           compress: false))
            return
        }
        if let refusal = access.refusal(request.op) {
            send(RemoteFileCodec.packReply(.failure(request.id, refusal), compress: false))
            return
        }
        // 传输时一秒几十条读写，逐条记没有意义：只记会改东西的和跑命令。
        if request.op.isMutation, request.op != .write {
            // 命令只记开头：里面可能带着令牌，日志也不该被一条长命令撑开。
            let subject = request.op == .exec ? String((request.command ?? "").prefix(80)) : (request.path ?? "")
            AppLogger.info("远控：\(self.peerName) 文件操作 \(request.op.rawValue) \(subject)",
                           category: RemoteLog.category)
        }
        server.noteRemoteInput()
        Task.detached {
            send(await access.perform(payload))
        }
    }

    /// Mac 刚重启、本机终端还没接回来时，手机不能看到一份缺了它们的列表（它会把「消失了」的标签关掉），
    /// 接入也不能回「已关闭」。等接回完再说；没有要接回的就是立刻执行。
    private func afterSessionRestoration(_ action: @escaping @MainActor () -> Void) {
        Task { [weak self, server] in
            await server.waitForSessionRestoration()
            guard let self, !self.isClosed else { return }
            action()
        }
    }

    func sendSessions() {
        guard subscribedToSessions else { return }
        sendNoCodeTabs()
        link.send(RemoteMessage(.sessions, payload: RemoteJSON.encode(server.sessionInfos())))
        sendConsolesIfChanged()
    }

    /// Mac 上的控制台和上次发给这台设备的不一样就发一份（整份替换）。只发给认得这条消息、订阅了会话列表的设备。
    func sendConsolesIfChanged() {
        guard subscribedToSessions, peerTakesConsoles, let consoles = server.sessions.consoles() else { return }
        let update = RemoteConsolesUpdate(consoles: consoles, chats: server.sessions.chatAttentions())
        guard update != sentConsoles else { return }
        sentConsoles = update
        link.send(RemoteMessage(.consoles, payload: RemoteJSON.encode(update)))
    }

    /// 设备对控制台的请求：交给 `consoleActions`（App 里的控制台），把结果回过去。只认声明过 `consoles` 的设备的。
    private func performConsoleRequest(_ request: RemoteConsoleRequest) {
        guard peerTakesConsoles else { return }
        Task { [weak self] in
            guard let actor = self?.server.consoleActions else { return }
            var reply = await actor.perform(request)
            guard let self, !self.isClosed else { return }
            reply.requestID = request.requestID
            self.link.send(RemoteMessage(.consoleReply, payload: RemoteJSON.encode(reply)))
        }
    }

    /// 旧版设备等着 Mac 报 Code 里有哪些终端（63）：现在一个都没有，说一次。先于会话列表。
    private func sendNoCodeTabs() {
        guard peerTakesCodeTabs, !sentCodeTabs else { return }
        sentCodeTabs = true
        link.send(RemoteMessage(.codeTabs, payload: RemoteJSON.encode(RemoteCodeTabsUpdate(tabs: []))))
    }

    private func watchSystemStats(_ enabled: Bool) {
        let link = self.link
        server.systemRecorder.watch(id, enabled ? {
            link.send(RemoteMessage(.systemStats, payload: RemoteJSON.encode($0)))
        } : nil)
    }

    /// 程序状态：订阅时的全量快照，之后是变了的会话。只发给认得这条消息、且订阅了会话列表的设备。
    func sendProgramStatus(_ update: RemoteProgramStatusUpdate) {
        guard subscribedToSessions, peerTakesProgramStatus else { return }
        link.send(RemoteMessage(.programStatus, payload: RemoteJSON.encode(update)))
    }

    private func attach(_ request: RemoteAttachRequest, channel: UInt32) async {
        // 快照是引擎的二进制格式：对端的快照格式和本机不互认就改发回放流，对端连回放流也不认就不接入。
        guard let format = RemoteTerminalEngine.snapshotFormat(peer: peerTerminalEngine, replayBothWays: peerTakesTerminalReplay,
                                                               local: server.sessions.terminalEngine) else {
            sendAttachResult(channel, request.sessionID, error: RemoteTerminalEngine.mismatchMessage)
            return
        }
        let pump = self.pump
        // 先钉尺寸再订阅：第一份快照就是手机的行列数（订阅里等钉好）。
        let result = await server.sessions.attach(RemoteHostAttachRequest(
            sessionID: request.sessionID, cols: Int(request.cols), rows: Int(request.rows), controller: peerName,
            controllerPlatform: peerPlatform, controllerModel: peerModel,
            settleTimeout: RemoteConstants.attachGridSettleTimeout, snapshotFormat: format,
            onReadable: { pump.requestDrain() }))
        let attachment: any RemoteHostTerminalAttachment
        switch result {
        case .failure(let error):
            guard !isClosed else { return }
            sendAttachResult(channel, request.sessionID, error: error.message, retryable: error == .appUnavailable)
            return
        case .success(let handle):
            attachment = handle
        }
        guard !isClosed else {
            attachment.detach()
            return
        }
        server.claim(sessionID: request.sessionID, connection: self, channel: channel)
        attachment.onRemoteDisconnect = { [weak self] in
            self?.detach(channel: channel, notify: true, reason: String(localized: "已在 Mac 上断开"))
        }
        // 接入结果先于快照入队：连接队列先进先出，手机一定先收到「接入成功」再收到画面。
        sendAttachResult(channel, request.sessionID, error: nil)
        attachments[channel] = Attachment(sessionID: request.sessionID, handle: attachment)
        pump.add(channel: channel, feed: attachment.feed)
        AppLogger.info("远控接入：\(self.peerName) → 会话 \(request.sessionID.uuidString.prefix(8))，\(request.cols)×\(request.rows)",
                       category: RemoteLog.category)
    }

    /// 手机送来一张图片，交给这个通道上的会话的后端（本机 shell 走剪贴板 + Ctrl+V，SSH 传成服务器上的文件），
    /// 把结果回过去。路径由手机粘进终端：粘贴要看终端开没开 bracketed paste，手机端的终端知道。
    private func deliverImage(_ request: RemoteTerminalImageRequest, channel: UInt32) {
        let device = peerName
        let handle = attachments[channel]?.handle
        Task { [weak self] in
            var reply = RemoteTerminalImageResult(requestID: request.requestID)
            switch await handle?.deliverImage(request.image) {
            case .success(let path): reply.path = path
            case .failure(let error): reply.error = error.message
            case nil: reply.error = String(localized: "这个终端不能接收图片")
            }
            AppLogger.info("远控：\(device) 贴图 \(request.image.data.count) 字节 → \(reply.error ?? reply.path ?? "剪贴板")",
                           category: RemoteLog.category)
            guard let self, !self.isClosed else { return }
            self.link.send(RemoteMessage(.terminalImageResult, payload: RemoteJSON.encode(reply)))
        }
    }

    /// 手机要一个本机 shell：交给 `localShellOpener`（开窗口、等会话登记），把会话 id 或失败原因回过去。
    /// 等的这几秒里连接照常收发；手机拿到 id 后自己发 `.attach`。
    private func openLocalShell(_ request: RemoteOpenLocalShellRequest) {
        let device = peerName
        AppLogger.info("远控：\(device) 请求新建本机终端", category: RemoteLog.category)
        Task { [weak self] in
            guard let opener = self?.server.localShellOpener else { return }
            let result = await opener.open(request.directory)
            guard let self, !self.isClosed else { return }
            let reply: RemoteOpenLocalShellResult
            switch result {
            case .success(let sessionID):
                reply = RemoteOpenLocalShellResult(requestID: request.requestID, sessionID: sessionID, error: nil)
            case .failure(let failure):
                AppLogger.info("远控：本机终端没开成：\(failure.message)", category: RemoteLog.category)
                reply = RemoteOpenLocalShellResult(requestID: request.requestID, sessionID: nil, error: failure.message)
            }
            self.link.send(RemoteMessage(.localShellOpened, payload: RemoteJSON.encode(reply)))
        }
    }

    /// 旧版设备请 Mac 在 Code 里开终端继续、新开（64）：不做，说明要更新设备。
    private func performCodeTabAction(_ action: RemoteCodeTabAction) {
        AppLogger.info("远控：\(self.peerName) 请求在 Code 里 \(action.action)，已回绝（旧版设备）", category: RemoteLog.category)
        let reply = RemoteCodeTabActionResult(requestID: action.requestID, session: nil, error: String(
            localized: "这台 Mac 上的会话不再在终端里运行。把这台设备上的 uTerm 更新到最新版，就可以在 Code 里接着聊。",
            comment: "旧版手机请 Mac 继续或新开一个会话"))
        link.send(RemoteMessage(.codeTabActionResult, payload: RemoteJSON.encode(reply)))
    }

    private func sendAttachResult(_ channel: UInt32, _ sessionID: UUID, error: String?, retryable: Bool = false) {
        let result = RemoteAttachResult(sessionID: sessionID, error: error, retryable: retryable ? true : nil)
        link.send(RemoteMessage(.attached, channel: channel, payload: RemoteJSON.encode(result)))
        noteAttachEnded(channel, sessionID, error: error)
    }

    /// 接入结束的落盘日志：失败逐个记，一批结束记一行汇总（成功的逐个只记 info）。
    private func noteAttachEnded(_ channel: UInt32, _ sessionID: UUID, error: String?) {
        guard let key = attachKeys.removeValue(forKey: channel) else { return }
        if let error {
            AppLogger.notice("远控：\(self.peerName) 接入终端 \(sessionID.uuidString.prefix(8)) 失败：\(error)",
                             category: RemoteLog.category)
        }
        if let summary = attachTally.end(key, sessionID: sessionID, error: error) {
            AppLogger.notice("远控：\(self.peerName) \(summary.logLine)", category: RemoteLog.category)
        }
    }

    /// 结束一个通道的接入。`notify` = 告诉手机（Mac 侧主动断开、会话结束、被别的设备接管）。
    func detach(channel: UInt32, notify: Bool, reason: String = "") {
        guard let attachment = attachments.removeValue(forKey: channel) else { return }
        pump.remove(channel: channel)
        attachment.handle.detach()
        server.release(sessionID: attachment.sessionID, connection: self, channel: channel)
        if notify {
            link.send(RemoteMessage(.closed, channel: channel, payload: Data(reason.utf8)))
        }
    }

    /// 会话列表变了：已经没了的会话，结束对应的接入。
    func sessionsChanged(alive: Set<UUID>) {
        for (channel, attachment) in attachments where !alive.contains(attachment.sessionID) {
            detach(channel: channel, notify: true, reason: String(localized: "这个终端已经关闭或断开"))
        }
        sendSessions()
    }

    private func didClose(_ error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        rdmaGeneration &+= 1
        rdmaNegotiating = false
        rdmaSender?.close()
        rdmaSender = nil
        stopWindowTopology()
        watchSystemStats(false)
        let unanswered = attachTally.reset()
        attachKeys.removeAll()
        if isAuthorized {
            // 为什么断（对端关的、无声超时、网络错误）：手机上「刚回前台就断」这类问题要两头对着看。
            AppLogger.notice("远控：与 \(self.peerName) 的连接断开（\(self.origin.path.label)，接入后 "
                             + "\(RemoteConnectTrace.millis(ContinuousClock.now - self.createdAt)) ms"
                             + (unanswered > 0 ? "，还有 \(unanswered) 个接入没回" : "") + "）："
                             + (error?.localizedDescription ?? "正常关闭"), category: RemoteLog.category)
        }
        finishKeyConfirmation(false)
        fileWaiters.failAll(RemoteFileError(.unreachable, String(localized: "「\(peerName)」的连接断开了")))
        for channel in Array(attachments.keys) {
            detach(channel: channel, notify: false)
        }
        stopAllDesktops(notify: false)
        endShare()
        if let computerUse {
            stopComputerUse(channel: computerUse.channel, reason: .targetGone, notify: false)
        }
        for task in windowRestoreTasks.values { task.cancel() }
        windowRestoreTasks.removeAll()
        suppressedRestoreWindowIDs.removeAll()
        if !desktopWindowRestores.isEmpty {
            // 调过大小的窗口：连接断了马上放回去，不等了。
            let pendingRestores = desktopWindowRestores
            desktopWindowRestores.removeAll()
            let server = self.server, connectionID = self.id
            Task {
                for (id, frame) in pendingRestores {
                    await Self.restoreFittedWindow((id, frame), server: server, from: connectionID)
                }
            }
        }
        server.connectionClosed(self)
    }
}

// MARK: - 反过来读写主控端的文件

extension RemoteHostConnection {
    /// 对端是一台肯提供文件的主控端（Mac 上的 uTerm；手机和老版本不声明）。
    var peerSharesFiles: Bool { isAuthorized && !isClosed && peerSharesFilesFeature }

    /// 对端支持跨屏拖拽窗口（仅限雷电 / RDMA 或局域网直连，公网与自定义地址一律不启用）。
    var peerSupportsScreenBridge: Bool {
        origin.path == .localNetwork && !isProviderSession
            && isAuthorized && !isClosed && peerSupportsScreenBridgeFeature
            && server.localFeatures.contains(RemoteFeature.screenBridge)
    }

    func sendScreenBridgeSync(_ sync: RemoteScreenBridgeSync) {
        guard peerSupportsScreenBridge else { return }
        link.send(RemoteMessage(.screenBridgeSync, payload: RemoteJSON.encode(sync)))
    }

    func sendScreenBridgeDrag(_ event: RemoteScreenBridgeDragEvent) {
        guard peerSupportsScreenBridge else { return }
        link.send(RemoteMessage(.screenBridgeDrag, payload: RemoteJSON.encode(event)))
    }

    func suppressDesktopWindowRestore(for windowID: UInt32) {
        suppressedRestoreWindowIDs.insert(windowID)
        windowRestoreTasks.removeValue(forKey: windowID)?.cancel()
        desktopWindowRestores.removeValue(forKey: windowID)
    }

    func notifyBridgedWindowMoved(_ windowID: UInt32, bounds: CGRect? = nil) {
        let resolved = bounds ?? RemoteDesktopWindows.entry(id: windowID)?.bounds
        for slot in desktops.values where slot.windowID == windowID {
            slot.streamer.notifyWindowMovedExternally(bounds: resolved)
        }
    }

    func deactivateFakeWindowFocus(_ windowID: UInt32) {
        for slot in desktops.values where slot.windowID == windowID {
            slot.streamer.deactivateFakeWindowFocus()
        }
    }

    func reprimeBridgedWindowFocus(_ windowID: UInt32) {
        for slot in desktops.values where slot.windowID == windowID {
            slot.streamer.reprimeFakeWindowFocus()
        }
    }

    func deactivateAllBridgedWindowFocus() {
        for wid in server.screenBridge.allStagedWindowIDs {
            deactivateFakeWindowFocus(wid)
        }
    }

    /// 向主控端发一条文件请求，等应答。它只放行用户共享给本机的那几个文件夹里的请求。
    /// 打包、压缩、解包都不在主线程上做。
    nonisolated func performFile(_ request: RemoteFileRequest, body: Data = Data(),
                                 timeout: Duration? = nil) async throws -> (reply: RemoteFileReply, body: Data) {
        var request = request
        request.acceptsCompression = true
        let payload = RemoteFileCodec.packRequest(request, body: body, compress: true)
        let raw = try await exchangeFile(payload, id: request.id, timeout: timeout ?? RemoteFileTimeouts.limit(for: request))
        let (reply, data) = try RemoteFileCodec.unpackReply(raw)
        if let error = reply.error { throw error }
        return (reply, data)
    }

    /// 发一条打包好的文件请求，等打包好的应答（远控进程替 App 转命令行的请求时用：打包、解包都在 App 那头）。
    nonisolated func exchangeFile(_ payload: Data, id: UUID, timeout: Duration) async throws -> Data {
        let (link, name) = try await MainActor.run { () throws -> (RemoteLink, String) in
            guard !isClosed, isAuthorized else {
                throw RemoteFileError(.unreachable, String(localized: "「\(peerName)」已经不连着这台 Mac 了"))
            }
            guard peerSharesFilesFeature else {
                throw RemoteFileError(.unsupported, String(localized: "「\(peerName)」不提供文件。若它是 Mac，请更新其 uTerm。"))
            }
            return (self.link, peerName)
        }
        return try await fileWaiters.exchange(payload, id: id, timeout: timeout, peer: String(localized: "「\(name)」", comment: "给设备名加引号，用在「某设备在 N 秒内没有回应」里")) { payload in
            link.send(RemoteMessage(.fileRequest, channel: RemoteConstants.fileChannel, payload: payload))
        }
    }
}
