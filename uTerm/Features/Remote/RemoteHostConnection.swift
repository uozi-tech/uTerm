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
    private let createdAt = ContinuousClock.now
    private let link: RemoteLink
    private unowned let server: RemoteHostServer
    private let pump: RemoteOutputPump
    /// 同一条连接最多同时推多少个独立窗口流（受 Media Engine 硬编并发约束）。
    static let maxConcurrentWindowStreams = 16

    private enum DesktopStreamTargetKey: Hashable {
        case fullDisplay
        case virtualDisplay
        case window(UInt32)
    }

    private final class DesktopStreamSlot {
        let channel: UInt32
        let streamer: RemoteDesktopStreamer
        let windowID: UInt32?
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

        init(channel: UInt32, streamer: RemoteDesktopStreamer, windowID: UInt32?,
             virtualDisplayOwnerID: UUID? = nil, canControl: Bool, watching: Bool,
             wantsCursorImages: Bool, ownsPointer: Bool, usesDatagrams: Bool,
             curtainHolderID: UUID? = nil,
             windowStream: (windowID: UInt32, maxWidth: Int, maxHeight: Int)?) {
            self.channel = channel
            self.streamer = streamer
            self.windowID = windowID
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
        }
    }

    private let desktopRoute: RemoteDesktopRoute
    /// 当前活跃的桌面流（支持同一连接并发多路独立窗口流，按通道号索引）。
    private var desktops: [UInt32: DesktopStreamSlot] = [:]
    /// 当前占用共享 UDP/P2P 视频数据报通道的桌面流通道号（同一连接最多 1 路走数据报，其余并发流走可靠通道）。
    private var activeVideoDatagramChannel: UInt32?
    /// 当前桌面流上的声音（手机打开了扬声器才有）。
    private var audios: [UInt32: RemoteAudioStreamer] = [:]
    /// 只采一个 App 的那些通道：几扇独立窗口各放各的，互不相干；整台 Mac 的声音同时只放一路。
    private var appAudioChannels: Set<UInt32> = []
    /// 程序的屏幕会话（computer use，同一连接最多一个）。和桌面流互不相干。
    private var computerUse: RemoteComputerUseSession?
    /// 每开一次声音 +1，手机据此认出新的一条声音流（序号从头算）。
    /// 声音流号：开新声音流、声音中途换档都从这里取（换档在连接队列上，所以要加锁）。
    private let audioStreams = RemoteAudioStreamNumbers()
    /// 手机每发一次开 / 关声音就 +1（收到时同步加）。开声音要先 hop 一次再开采集，这期间又收到了关或新的开，
    /// 旧的那次就作废：不然「开了马上关」时关先执行、扑空，开随后照样把声音流开起来。
    private var audioRequestGenerations: [UInt32: Int] = [:]
    /// 手机认得声音消息（`desktop-audio`）。
    private var peerSupportsAudio = false
    /// 对端能解无损声音（声明了 `desktopAudioLossless`）。
    private var peerSupportsAudioLossless = false
    /// 对端认得 `programStatus`（老设备收到会当未知消息断开整条连接）。本机也要声明过才推。
    private var peerTakesProgramStatus = false
    /// 对端握手里报的终端引擎版本；快照格式和本机不互认时改发回放流，对端不认回放流就不让它接入终端。
    private var peerTerminalEngine: String?
    /// 两端都声明了 `terminal-replay`（对端认得回放流，本机会发）。
    private var peerTakesTerminalReplay = false
    /// 对端认得 `codeTabs`（老设备收到会当未知消息断开整条连接）。本机也要声明过才推。
    private var peerTakesCodeTabs = false
    /// 上次发给这台设备的 Code 标签页。没变就不再发：会话列表每推一次都先问一遍。
    private var sentCodeTabs: [RemoteCodeTabInfo]?
    /// 对端认得控制台（66–68）。本机也要声明过才推、才认请求。
    private var peerTakesConsoles = false
    private var sentConsoles: [RemoteConsoleInfo]?

    /// 对端设备名与 ID（握手后才有）。
    private(set) var peerName = ""
    private(set) var peerID: UUID?
    /// 对端握手时报的长期公钥（握手后才有）。等审批时据此判断它是不是刚由别的途径记进了信任表。
    private(set) var peerKey: Data?
    /// 对端握手时报的平台（`RemoteDevicePlatform`）。老版本不报。
    private(set) var peerPlatform: String?
    /// 对端握手时报的机型商品名。老版本不报。
    private(set) var peerModel: String?
    /// 通过认证的时刻。同一台设备连着不止一条时，用最新的那条。
    private(set) var authorizedAt: Date?

    /// 在 Mac 上给这台设备改了名：正连着的这条立刻换成新名字，不用等它重连。
    func peerRenamed(to name: String) {
        peerName = name
    }
    /// 手机声明了会定时 ping（老手机空闲时不发任何东西，不能按无声断开）。
    private var peerSendsHeartbeat = false
    /// 手机认得 `desktopClipboard`（老手机收到会当未知消息断开整条连接）。
    private var peerTakesClipboard = false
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
    private var windowRestoreTasks: [UInt32: Task<Void, Never>] = [:]
    static let windowFrontInterval: Duration = .seconds(1)
    static let windowRestoreGrace: Duration = .milliseconds(600)
    /// 等窗口调好时多久看一次锁屏状态（读会话字典，零点几毫秒）。解开了马上调。
    static let windowFitPollInterval: Duration = .milliseconds(250)
    /// 还锁着时每隔多久再试着调一次：说不定只是刚醒来那一下调不动（显示器重新配置）。
    static let windowFitLockedRetry: Duration = .seconds(2)
    /// 手机认得远程解锁 / 帘幕相关消息（`desktopScreenState` 等）。
    private var peerSupportsUnlock = false
    /// 对端认得解锁结果里的 `inputBlocked`。
    private var peerSupportsUnlockOutcomes = false
    /// 这条桌面流的锁屏状态监听（当前在看屏幕时才挂）。
    private var lockObservers: [NSObjectProtocol] = []
    /// 正在执行解锁（按键序列 + 轮询）：同时来的第二个请求直接拒掉，免得两串按键交错。
    private var unlockInFlight = false
    /// 对端认得屏上验证框的报告与回应（`desktop-auth-prompt`）。
    private var peerSupportsAuthPrompt = false
    /// 主控端认得窗口列表里的 App 图标（`desktop-window-icons`）。
    private var peerSupportsWindowIcons = false
    /// 主控端支持同一连接并发多路窗口流（`desktop-multi-stream`）。
    private var peerSupportsMultiStream = false
    /// 主控端声明支持雷电 RDMA 零编码数据面（`rdma-raw-v1`）。
    private var peerSupportsRDMARaw = false
    /// 本条局域网连接上的雷电 RDMA 零编码发送通道（支持本连接多路并发窗口流共享；不通或拆除后自动热回退 HEVC）。
    /// 谁来协商、什么时候重试由 server 统一定（`RemoteHostServer.requestRDMA` / `rebalanceRDMA`）：本机只有一路。
    private var rdmaSender: RemoteRDMASenderChannel? {
        didSet { rdmaBox.current = rdmaSender }
    }
    /// 推流端每帧从这里取当前通道：通道重建后已经在推的流也跟得上。
    private let rdmaBox = RemoteRDMASenderBox()
    /// 发出了要约、还没连通也没失败。
    private var rdmaNegotiating = false
    /// 每建一个通道 +1；通道的回调、等协商的任务按它认出自己是不是过时了。
    private var rdmaGeneration: UInt64 = 0
    /// 融合模式窗口拓扑监控器（主控端订阅时启动，断连、退订或 Mac 上关了远程桌面时停止）。
    private var windowTopologyMonitor: (any RemoteDesktopWindowTopologyMonitoring)?
    /// 每次订阅 / 退订 +1：订阅时要先等授权查询，等的时候退订了，回来就不该再建监控器。
    private var windowTopologySubscription: UInt64 = 0
    /// 定时看屏上有没有验证框或密码安全输入态变化（开着桌面流时挂）与上次报出去的状态。
    private var authPromptWatch: Task<Void, Never>?
    private var lastAuthPrompt: RemoteDesktopAuthPrompt?
    private var lastSecureInput = false
    /// 试过、发现不收密码的框（窗口号）：不再报给主控端。进程名认不出框里有没有密码框（沙盒里 AX 读不到），
    /// 只有叫到前台、改用密码之后才知道。
    private var nonPasswordAuthPrompts: Set<UInt32> = []
    /// 正在回应验证框（切前台、打字、等结果）：同时来的第二个请求直接拒掉。
    private var authPromptInFlight = false
    /// 光标形状的轮询（开流请求要了 `cursorImages` 才挂）与上次发出的形状。
    private var cursorShapeTimer: Timer?
    private var lastCursorSignature: Int?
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
    private var subscribedToSessions = false
    private var isClosed = false
    private var nextChannel: UInt32 = 1
    /// 接入的耗时记账（落盘日志）：从收到请求到回出结果，含等终端接回、经 XPC 交给 App、钉尺寸。按通道号认。
    private var attachTally = RemoteAttachTally()
    private var attachKeys: [UInt32: UUID] = [:]
    /// 按目标（整屏或指定窗口号）记录最近一次开流代数：并发开不同窗口互不打断，同一目标的后发者胜。
    private var desktopStartGenerations: [DesktopStreamTargetKey: UInt32] = [:]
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
        self.pump.onOutputSent = { [weak server] in
            DispatchQueue.main.async { MainActor.assumeIsolated { server?.noteRemoteOutput() } }
        }
    }

    func start() {
        let pump = self.pump
        let desktopRoute = self.desktopRoute
        let fileWaiters = self.fileWaiters
        link.setHandlers(
            onMessage: { [weak self] message in
                if desktopRoute.handle(message) { return }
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
        // 握手可能跨越很长时间（等审批、等密钥确认），期间要保证 server 还在，`server` 是 unowned。
        Task { [server] in
            await handshake()
            withExtendedLifetime(server) {}
        }
    }

    func close() {
        link.close()
    }

    /// 握手里报给手机的能力。`desktop-unlock` 只表示「这台 Mac 认得解锁消息、会推锁屏状态」，与设置开关无关：
    /// 能力只在握手时交换一次，连接会一直留着，若随开关增减，打开开关后已有连接永远看不到解锁入口。
    /// 开关是否打开随锁屏状态（`unlockAvailable`）实时推送。
    private func advertisedFeatures() -> [String] {
        var features = server.localFeatures
        if case .customAddress = origin {
            features = RemoteFeature.customAddressFeatures(features)
        }
        if server.desktopEnvironment.makeScreenController == nil {
            features.removeAll { $0 == RemoteFeature.desktopUnlock || $0 == RemoteFeature.desktopAuthPrompt }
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
            peerSendsHeartbeat = peer.supports(RemoteFeature.heartbeat)
            peerTakesClipboard = peer.supports(RemoteFeature.desktopClipboard)
            peerSupportsUnlock = peer.supports(RemoteFeature.desktopUnlock)
            peerSupportsUnlockOutcomes = peer.supports(RemoteFeature.desktopUnlockOutcomes)
            peerSupportsAuthPrompt = peer.supports(RemoteFeature.desktopAuthPrompt)
            peerSupportsWindowIcons = peer.supports(RemoteFeature.desktopWindowIcons)
            peerSupportsMultiStream = peer.supports(RemoteFeature.desktopMultiStream)
            peerSupportsRDMARaw = peer.supports(RemoteFeature.rdmaRaw)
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
            if server.localFeatures.contains(RemoteFeature.keyConfirmation) {
                // 不能按对方声明的能力决定要不要验：冒充者在握手里不报 key-confirm 就能跳过验证、被记进信任列表。
                // 远控随 2.0 首发，能连上来的手机都带这一能力。
                guard peer.supports(RemoteFeature.keyConfirmation) else {
                    throw RemoteProtocolError.handshakeFailed(String(localized: "对方没有证明自己持有私钥"))
                }
                try await waitForKeyConfirmation()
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

    private func rdmaDidActivate(generation: UInt64) {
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
        guard isAuthorized, peerSupportsRelayConfig, let peerID, server.allowsInternetAccess(peerID),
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
            // 通道号按请求到达的先后分配（对端靠回复里的通道号认出是哪一次接入），不等接回与 App 回话。
            let channel = nextChannel
            nextChannel &+= 1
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
            attachments[message.channel]?.handle.write(message.payload)
            server.noteRemoteInput()
        case .resize:
            guard let attachment = attachments[message.channel],
                  let size = try? RemoteGridSize(decoding: message.payload) else { return }
            attachment.handle.resize(cols: Int(size.cols), rows: Int(size.rows), controller: peerName)
        case .detach:
            detach(channel: message.channel, notify: false)
        case .ping:
            link.send(RemoteMessage(.pong))
        case .openLocalShell:
            guard let request = try? RemoteJSON.decode(RemoteOpenLocalShellRequest.self, from: message.payload) else { return }
            openLocalShell(request)
        case .codeTabAction:
            guard let action = try? RemoteJSON.decode(RemoteCodeTabAction.self, from: message.payload) else { return }
            performCodeTabAction(action)
        case .consoleRequest:
            guard let request = try? RemoteJSON.decode(RemoteConsoleRequest.self, from: message.payload) else { return }
            performConsoleRequest(request)
        case .listLocalWorkspaces:
            guard let request = try? RemoteJSON.decode(RemoteLocalWorkspacesRequest.self, from: message.payload) else { return }
            let reply = RemoteLocalWorkspaces(requestID: request.requestID, home: RemoteLocalShellOpener.realHome,
                                              directories: server.localShellOpener.workspaces())
            link.send(RemoteMessage(.localWorkspaces, payload: RemoteJSON.encode(reply)))
        case .closeSession:
            guard let request = try? RemoteJSON.decode(RemoteCloseSessionRequest.self, from: message.payload) else { return }
            let device = peerName
            Task { [server] in
                let closed = await server.sessions.requestClose(sessionID: request.sessionID)
                AppLogger.info("远控：\(device) 关闭 Mac 上的会话 \(request.sessionID.uuidString.prefix(8))：\(closed ? "已关闭" : "没找到")",
                               category: RemoteLog.category)
            }
        case .arrangeSessions:
            guard let request = try? RemoteJSON.decode(RemoteArrangeSessionsRequest.self, from: message.payload) else { return }
            Task { [server] in await server.sessions.requestArrange(order: request.order) }
        case .terminalImage:
            guard let request = try? RemoteTerminalImageRequest(decoding: message.payload) else { return }
            deliverImage(request, channel: message.channel)
        case .fileRequest:
            handleFileRequest(message.payload)
        case .vouchDevice:
            guard let request = try? RemoteJSON.decode(RemoteVouchRequest.self, from: message.payload),
                  let peerID else { return }
            let result = server.handleVouch(request, voucherID: peerID, voucherName: peerName)
            link.send(RemoteMessage(.vouchResult, payload: RemoteJSON.encode(result)))
        case .revokeSibling:
            guard let request = try? RemoteJSON.decode(RemoteSiblingRevokeRequest.self, from: message.payload),
                  let peerID else { return }
            let result = server.handleSiblingRevoke(request, requesterID: peerID, requesterName: peerName)
            // 撤的可能就是自己：服务端下一拍才撤，结果先发出去。
            link.send(RemoteMessage(.revokeSiblingResult, payload: RemoteJSON.encode(result)))
        case .desktopStart:
            guard let request = try? RemoteJSON.decode(RemoteDesktopStartRequest.self, from: message.payload) else { return }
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
            guard let fit = try? RemoteJSON.decode(RemoteDesktopFit.self, from: message.payload) else { return }
            refitDesktopWindow(fit, channel: message.channel)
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
        case .desktopUnlock:
            guard var request = try? RemoteJSON.decode(RemoteDesktopUnlockRequest.self, from: message.payload) else { return }
            let password = request.password
            request.password = ""
            handleUnlock(requestID: request.requestID, password: password, channel: message.channel)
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
            guard server.localFeatures.contains(RemoteFeature.computerUse),
                  let request = try? RemoteJSON.decode(RemoteComputerUseOpenRequest.self, from: message.payload) else { return }
            Task { await openComputerUse(request) }
        case .computerUseRequest:
            guard let session = computerUse, session.channel == message.channel,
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
        case .desktopAck, .desktopInput, .desktopKeyframe, .desktopPaste, .desktopPasteChunk, .desktopVideoLost,
             .desktopPause, .desktopRegion, .desktopPasteFile:
            // 已在连接队列上交给发送端（`RemoteDesktopRoute`），不会走到这里。
            break
        case .keyConfirm, .relayConfig, .sessions, .attached, .output, .closed, .pong, .pairing, .desktopStarted, .desktopFrame,
             .desktopCursor, .desktopClipboard, .desktopLatency, .localShellOpened, .terminalImageResult, .localWorkspaces,
             .desktopScreenState, .desktopUnlockResult, .desktopCursorImage, .desktopAudioFormat, .desktopAudioFrame,
             .linkAck, .linkFragment, .programStatus, .terminalSnapshot, .fileReply, .vouchResult, .revokeSiblingResult,
             .desktopWindowList, .desktopAppList, .desktopAppLaunchResult, .desktopGeometry, .desktopMenuSnapshot, .desktopPopupOverlay, .desktopWindowTopology, .desktopAuthPromptResult, .codeTabs, .codeTabActionResult,
             .consoles, .consoleReply, .lanDatagramPort, .computerUseOpened, .computerUseReply:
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
        // 先于列表：设备收到列表时已经知道哪些会话归 Code 标签页（见 `RemoteMessage.Kind.codeTabs`）。
        sendCodeTabsIfChanged()
        link.send(RemoteMessage(.sessions, payload: RemoteJSON.encode(server.sessionInfos())))
        sendConsolesIfChanged()
    }

    /// Mac 上的控制台和上次发给这台设备的不一样就发一份（整份替换）。只发给认得这条消息、订阅了会话列表的设备。
    func sendConsolesIfChanged() {
        guard subscribedToSessions, peerTakesConsoles, let consoles = server.sessions.consoles(),
              consoles != sentConsoles else { return }
        sentConsoles = consoles
        link.send(RemoteMessage(.consoles, payload: RemoteJSON.encode(RemoteConsolesUpdate(consoles: consoles))))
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

    /// Mac 上的 Code 标签页和上次发给这台设备的不一样就发一份（整份替换）。只发给认得这条消息、订阅了会话列表的设备；
    /// 会话这边报不出来（远控进程里 App 还没交来过）时一条都不发。
    func sendCodeTabsIfChanged() {
        guard subscribedToSessions, peerTakesCodeTabs, let tabs = server.sessions.codeTabs(), tabs != sentCodeTabs else { return }
        sentCodeTabs = tabs
        link.send(RemoteMessage(.codeTabs, payload: RemoteJSON.encode(RemoteCodeTabsUpdate(tabs: tabs))))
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

    /// 设备请 Mac 在它的 Code 标签页里做一件事：交给 `codeTabActions`（可能要先开窗口、开 Code 标签页、等列表），
    /// 把做完的会话 id 或失败原因回过去。等的这几秒里连接照常收发；新会话随后照常出现在 63 / 20 号推送里。
    private func performCodeTabAction(_ action: RemoteCodeTabAction) {
        let device = peerName
        AppLogger.info("远控：\(device) 请求在 Code 标签页里 \(action.action)", category: RemoteLog.category)
        Task { [weak self] in
            guard let actor = self?.server.codeTabActions else { return }
            let result = await actor.perform(action)
            guard let self, !self.isClosed else { return }
            if let error = result.error {
                AppLogger.info("远控：Code 标签页的 \(action.action) 没做成：\(error)", category: RemoteLog.category)
            }
            // 回复里的 requestID 以请求为准（落点没带对也不让设备一直等）。
            let reply = RemoteCodeTabActionResult(requestID: action.requestID, session: result.session,
                                                  error: result.session == nil ? result.error : nil)
            self.link.send(RemoteMessage(.codeTabActionResult, payload: RemoteJSON.encode(reply)))
        }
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
        if let computerUse {
            stopComputerUse(channel: computerUse.channel, reason: .targetGone, notify: false)
        }
        for task in windowRestoreTasks.values { task.cancel() }
        windowRestoreTasks.removeAll()
        if !desktopWindowRestores.isEmpty {
            // 调过大小的窗口：连接断了马上放回去，不等了。
            let pendingRestores = desktopWindowRestores
            desktopWindowRestores.removeAll()
            let server = self.server
            Task {
                for (id, frame) in pendingRestores {
                    await Self.restoreFittedWindow((id, frame), server: server)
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

// MARK: - 桌面

extension RemoteHostConnection {
    var desktopStats: RemoteDesktopStreamerStats? {
        (desktops.values.first { $0.windowID == nil } ?? desktops.values.first)?.streamer.stats
    }

    /// 开桌面流：查开关与授权 → 定视频尺寸 → 建发送端并开始采集 → 在连接队列上先回「开流成功」再推第一帧。
    /// 被拒（没开开关、没屏幕录制授权、采集起不来）时回一条带 `failure` 的 `desktopStarted`，连接不断。
    ///
    /// 授权查询要等 tccd（见 `RemoteDesktopPermissions`），在主线程外跑；等的这几十毫秒里可能又来了一次开流
    /// 或连接断了，所以每次等完回来都要再认一次：只有同一目标的最后一次请求、且连接还在才继续。
    /// 不支持多路的老主控端只有一路，所有目标共用一个代次，后发者胜。
    fileprivate func startDesktop(_ request: RemoteDesktopStartRequest) async {
        let channel = nextChannel
        nextChannel &+= 1
        let targetKey: DesktopStreamTargetKey = if !peerSupportsMultiStream {
            .fullDisplay
        } else if let w = request.windowID {
            .window(w)
        } else if request.virtualDisplay == true {
            .virtualDisplay
        } else {
            .fullDisplay
        }
        let generation = (desktopStartGenerations[targetKey] ?? 0) &+ 1
        desktopStartGenerations[targetKey] = generation
        let environment = server.desktopEnvironment
        func reject(_ failure: RemoteDesktopInfo.Failure, _ message: String) {
            link.send(RemoteMessage(.desktopStarted, channel: channel, payload: RemoteJSON.encode(
                RemoteDesktopInfo(requestID: request.requestID, failure: failure, message: message))))
        }
        func rejectCapture(_ message: String) {
            reject(.captureFailed, environment.captureFailureMessage(message))
        }
        func isCurrentRequest() -> Bool {
            desktopStartGenerations[targetKey] == generation && !isClosed
        }
        guard environment.isEnabled() else {
            return reject(.disabled, String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        // 多窗口并发上限：新开独立窗口且不是替换已有窗口时校验上限。
        if peerSupportsMultiStream, let requestedWindowID = request.windowID {
            let activeWindowCount = desktops.values.filter { $0.windowID != nil && $0.windowID != requestedWindowID }.count
            if activeWindowCount >= Self.maxConcurrentWindowStreams {
                return reject(.captureFailed, String(localized: "同时查看的远程窗口数量已达上限"))
            }
        }
        // 旁观：只看，不注入、不回传剪贴板、不开帘幕、不远程解锁。别的设备正看着时先不开（开了会把它挤掉），让人决定。
        let watching = request.watchOnly == true
        if watching, request.displaceViewer != true, let other = server.otherDesktopViewer(than: self) {
            AppLogger.notice("远程桌面：\(self.peerName) 想旁观，\(other) 正在看，先问它要不要挤掉", category: RemoteLog.category)
            link.send(RemoteMessage(.desktopStarted, channel: channel, payload: RemoteJSON.encode(
                RemoteDesktopInfo(requestID: request.requestID, failure: .occupied,
                                  message: String(localized: "\(other) 正在看这台 Mac 的屏幕"), occupiedBy: other))))
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        func millis() -> Int { RemoteConnectTrace.millis(clock.now - started) }
        AppLogger.notice("远程桌面：收到 \(self.peerName) 的开流请求（连接接入后 \(RemoteConnectTrace.millis(clock.now - self.createdAt)) ms）",
                         category: RemoteLog.category)
        // 息屏要等显示器醒来（最多约 3 秒），和授权查询、准备显示器同时进行，不排在它们后面。
        // 准备显示器可能换出别的显示器，下面还会对真正要采的那块再确认一次（醒着时立即返回）。
        let earlyWake = Task { await environment.wakeDisplay(request.displayID ?? CGMainDisplayID()) }
        async let screenAuthorized = environment.screenCaptureAuthorized()
        async let postEventsAuthorized = environment.canPostEvents()
        let (canCapture, canPostEvents) = await (screenAuthorized, postEventsAuthorized)
        // 旁观的这一路当作不能控制：不建注入器、不调窗口大小、不提窗口、不回传剪贴板，帘幕与解锁也不给它。
        let canControl = canPostEvents && !watching
        let authorizedAt = millis()
        guard isCurrentRequest() else { return }
        guard canCapture else {
            return reject(.screenPermission,
                          String(localized: "Mac 未授予 uTerm「屏幕录制」权限。在 Mac 的「设置 › 远程控制」中授权。"))
        }
        // 按需独立虚拟扩展屏：即使本机已接物理显示器，也为主控端新建一块 1:1 匹配尺寸的 2× HiDPI 虚拟屏。
        let wantsVirtualDisplay = request.virtualDisplay == true && request.windowID == nil
        var acquiredVirtualOwnerID: UUID?
        // 建好的虚拟扩展屏在登记进槽位之前，任何一条半路退出（被新请求顶掉、连接断了、被拒）都要还回去，别留孤儿屏。
        var handedVirtualDisplayToSlot = false
        defer {
            if !handedVirtualDisplayToSlot, let ownerID = acquiredVirtualOwnerID {
                environment.releaseVirtualDisplay(ownerID)
            }
        }
        var requestedDisplayID = request.displayID
        if wantsVirtualDisplay {
            let ownerID = UUID()
            if let virtualID = await environment.acquireVirtualDisplay(
                ownerID, (request.maxWidth, request.maxHeight), request.pointScale, request.maxFrameRate ?? 60
            ) {
                acquiredVirtualOwnerID = ownerID
                requestedDisplayID = virtualID
            } else {
                return rejectCapture(String(localized: "无法在这台 Mac 上创建虚拟扩展屏"))
            }
        } else if desktops.isEmpty || request.windowID == nil {
            // 已有活跃流时再开副窗口流，不要重设无头虚拟屏以免扰动现有画面。
            server.rememberDesktopRequest(peerID: peerID, width: request.maxWidth, height: request.maxHeight,
                                          pointScale: request.pointScale)
            environment.setPreferredRefreshRate(request.maxFrameRate)
            await environment.prepareDisplays((request.maxWidth, request.maxHeight), request.pointScale)
        }
        let preparedAt = millis()
        guard isCurrentRequest() else { return }
        guard var display = environment.display(requestedDisplayID) ?? (wantsVirtualDisplay ? nil : environment.display(nil)) else {
            return rejectCapture(String(localized: "找不到 Mac 的显示器"))
        }
        // 息屏时先把显示器叫醒再采集，否则 ScreenCaptureKit 找不到它。等的这会儿可能又来了新请求或断了。
        await earlyWake.value
        await environment.wakeDisplay(display.id)
        // 叫醒时系统可能换掉这块屏（无显示器的 Mac：睡着时放掉的虚拟屏、睡着的占位屏醒来都换成新号）。
        // 按醒来后的再取一次，别拿着已经撤掉的号去采。
        if let awake = environment.display(requestedDisplayID) ?? (wantsVirtualDisplay ? nil : environment.display(nil)) {
            display = awake
        }
        AppLogger.notice("远程桌面开流计时：授权 \(authorizedAt) ms · 准备显示器 \(preparedAt) ms · 显示器就绪 \(millis()) ms",
                         category: RemoteLog.category)
        guard isCurrentRequest() else { return }
        // 锁屏免密码直操：经服务端 Single-Flight 协调器统一拉起幕帘并自动解锁（或加入已有远控幕帘持有者集合），
        // 写入 `desktops[channel]` 前任何早退、取消或失败都会由 defer 立刻释放持有权，杜绝泄漏「已解锁 + 挂幕帘」。
        let curtainHolderID = UUID()
        var heldCurtain = false
        var handedCurtainToSlot = false
        defer {
            if heldCurtain, !handedCurtainToSlot {
                server.releaseCurtainHolder(curtainHolderID)
            }
        }
        if canControl, !watching {
            let wasLocked = environment.isScreenLocked()
            heldCurtain = await server.acquireAutoUnlockIfNeeded(holderID: curtainHolderID, controllerName: peerName)
            guard isCurrentRequest() else { return }
            if wasLocked {
                // 无头 Mac 上上一代远控进程遗留的孤儿虚拟屏在锁屏时可能暂未撤回，等自动解锁或亮屏脉冲后才被系统撤掉；
                // 此处重新核对一次虚拟屏与目标 display，避免拿着刚被撤掉的旧 displayID 去开采集报「找不到显示器」。
                if !wantsVirtualDisplay, (desktops.isEmpty || request.windowID == nil) {
                    await environment.prepareDisplays((request.maxWidth, request.maxHeight), request.pointScale)
                    guard isCurrentRequest() else { return }
                }
                guard let postUnlock = environment.display(requestedDisplayID)
                    ?? (wantsVirtualDisplay ? nil : environment.display(nil)) else {
                    return rejectCapture(String(localized: "找不到 Mac 的显示器"))
                }
                if postUnlock.id != display.id {
                    await environment.wakeDisplay(postUnlock.id)
                    guard isCurrentRequest() else { return }
                    display = environment.display(requestedDisplayID)
                        ?? (wantsVirtualDisplay ? nil : environment.display(nil))
                        ?? postUnlock
                } else {
                    display = postUnlock
                }
            }
        }
        // 只看一个窗口：先把它提到最前（盖住的窗口点不到，有时也采不到），再按它此刻的位置和大小当采集目标。
        var windowTitle: String?
        // 停流宽限期内的还原任务：若这次还是同一个窗口且继续调大小，取消它的延时还原并沿用原位置；否则被替换的窗口立即还原。
        if let windowID = request.windowID {
            windowRestoreTasks.removeValue(forKey: windowID)?.cancel()
            if request.windowFit == nil, let oldFrame = desktopWindowRestores.removeValue(forKey: windowID) {
                await Self.restoreFittedWindow((windowID, oldFrame), server: server)
                guard isCurrentRequest() else { return }
            }
        }
        if !peerSupportsMultiStream {
            for (restoredID, oldFrame) in desktopWindowRestores where restoredID != request.windowID {
                windowRestoreTasks.removeValue(forKey: restoredID)?.cancel()
                desktopWindowRestores.removeValue(forKey: restoredID)
                await Self.restoreFittedWindow((restoredID, oldFrame), server: server)
                guard isCurrentRequest() else { return }
            }
        }
        // 上一条连接没能放回去的同一个窗口（锁着屏时断开）：这次接着调它，结束时放回它最初的位置，
        // 而不是上一次留下的手机大小；也别让解锁后的那次还原把正在看的窗口改走。
        if let windowID = request.windowID, request.windowFit != nil, canControl,
           desktopWindowRestores[windowID] == nil,
           let frame = server.takePendingWindowRestore(windowID) {
            desktopWindowRestores[windowID] = frame
        }
        // 独立键鼠：输入直接投给窗口所在的进程，不动 Mac 上的指针，也就不用把窗口提到最前、把 App 变成当前 App。
        let independentInput = request.windowID != nil && request.windowIndependentInput == true && canControl
        // 窗口没调成要的大小、Mac 又锁着屏时：先不发画面，等调好（见 `awaitWindowFit`）。
        var awaitedFit: CGSize?
        if let windowID = request.windowID {
            var resized = false
            if canControl {
                if independentInput {
                    await environment.surfaceWindow(windowID)
                } else {
                    await environment.raiseWindow(windowID)
                }
                if let fit = request.windowFit,
                   let original = await environment.fitWindow(windowID, CGSize(width: fit.width, height: fit.height)) {
                    resized = true
                    if desktopWindowRestores[windowID] == nil { desktopWindowRestores[windowID] = original }
                }
            }
            guard isCurrentRequest() else { return }
            guard let window = environment.window(windowID) else {
                return rejectCapture(String(localized: "找不到要看的窗口，它可能已经关闭或挪到了别的桌面"))
            }
            display = window.display
            windowTitle = window.title
            if canControl, let fit = request.windowFit.map({ CGSize(width: $0.width, height: $0.height) }),
               RemoteWindowFitWait.mustWait(fit: fit, window: window.display.bounds.size, resized: resized,
                                            locked: environment.isScreenLocked()) {
                awaitedFit = fit
                AppLogger.notice("远程桌面：Mac 锁着屏，窗口暂未调成 \(Int(fit.width))×\(Int(fit.height)) 点"
                                 + "（现在 \(Int(window.display.bounds.width))×\(Int(window.display.bounds.height))），"
                                 + "先按当前尺寸出画面，解锁后再适配", category: RemoteLog.category)
            }
        }
        let size = RemoteDesktopGeometry.streamSize(
            displayPixels: CGSize(width: display.pixelWidth, height: display.pixelHeight),
            maxWidth: request.maxWidth, maxHeight: request.maxHeight)
        // 锁屏单窗口不再憋着首帧等解锁：直接报窗口当前尺寸并立即可交互，解锁后 `awaitWindowFit` 再原地改大小。
        let announced = display
        let announcedSize = size
        let device = peerName
        // 新手机（能解旁路精修帧）+ HEVC：10-bit 主流 + 旁路精修。老手机照旧，免得它把旁路帧当主流解。
        // 公网（蜂窝/跨网直连与中继）带宽紧：关闭 4:4:4 全色度，把有限比特全留给 10-bit 4:2:0 亮度文字边缘并启用低延迟 QP 上限控制；局域网照常开 4:4:4。
        let sidecar = request.codec == .hevc && request.sidecarRefine == true
        let chroma444 = !origin.path.isInternet && request.codec == .hevc && request.chroma444 == true
            && environment.supportsChroma444 && RemoteVideoEncoder.supportsHEVC444HardwareEncode(tenBit: sidecar)
        if request.videoDatagrams == true, activeVideoDatagramChannel == nil, link.videoChannel == nil {
            await link.waitForCompanionVideo(limit: .milliseconds(80))
        }
        // 本机那一路 RDMA 还没人用、或只被空闲连接占着：交给这条要推流的连接（两条都在推流时不抢）。
        server.requestRDMA(for: self, streaming: true)
        if rdmaNegotiating, let rdmaSender {
            // 正在协商：最多等 450 ms（覆盖约 250 ms 的 QP 建链），等不到先用 HEVC 开流，连上后由 `rdmaDidActivate` 热切。
            await Self.waitForRDMANegotiation(rdmaSender, limit: .milliseconds(450))
        }
        // 上面几次等待期间可能又来了同一目标的开流、或连接断了：过时的请求到此为止，不登记槽位、不占桌面。
        guard isCurrentRequest() else { return }
        // 需要被这次开流替换的旧槽位：老客户端一律替换全部；多流客户端只替换同目标（整屏换整屏、虚拟屏换虚拟屏、同窗口换同窗口）。
        // 在所有等待之后才定，等待期间登记的槽位也算在内；从这里到登记新槽位之间不再有等待。
        let replacedSlots: [DesktopStreamSlot] = if !peerSupportsMultiStream {
            Array(desktops.values)
        } else if let requestedWindowID = request.windowID {
            desktops.values.filter { $0.windowID == requestedWindowID }
        } else if wantsVirtualDisplay {
            desktops.values.filter { $0.virtualDisplayOwnerID != nil }
        } else {
            desktops.values.filter { $0.windowID == nil && $0.virtualDisplayOwnerID == nil }
        }
        for old in replacedSlots {
            // 换流：调过大小的窗口上面已经处理过了（还原，或留给新的这条流），这里不再还原。
            // 多流客户端若在另一扇窗口重复打开同一目标（同一 App 窗口或虚拟扩展屏），必须通知旧通道关闭，
            // 否则原窗口收不到 `.closed` 会一直停在最后一帧假死；同窗口自身切流前已调用 `stop()` 递增 generation，
            // 会自然忽略旧通道的关闭消息。
            stopDesktop(channel: old.channel,
                        notify: peerSupportsMultiStream,
                        reason: String(localized: "已在另一个窗口中打开"),
                        restoresWindow: false, handsOff: true)
        }

        // 同一连接上的 UDP/P2P 视频数据报通道只给一路使用，其余并发流走可靠通道避免互踩。
        let video: (any RemoteVideoDatagramChannel)? = (request.videoDatagrams == true && activeVideoDatagramChannel == nil)
            ? link.videoChannel : nil
        let injector = canControl ? environment.makeInjector(display, independentInput) : nil
        // 按进程投递时 Mac 上的指针不动：主控端的指针跟着注入器自己记的位置走，形状也不取 Mac 上那个指针的。
        let ownsPointer = injector?.virtualPointer != nil
        if display.windowID != nil, canControl {
            AppLogger.info("远程桌面：窗口模式的输入\(ownsPointer ? "直接投给窗口所在的进程（不动 Mac 上的指针）" : "走全局通道（会动 Mac 上的指针）")",
                           category: RemoteLog.category)
        }
        let pointerLocation: (@Sendable () -> CGPoint?)? = ownsPointer
            ? { @Sendable [weak injector] in injector?.virtualPointer } : environment.cursorLocation
        // 开启旁路精修时主流走低延迟 10-bit 4:2:0（大幅降低手机硬解耗时与运动帧体积），画面静止后由旁路补发 10-bit 4:4:4 全色度精修帧。
        let streamChroma444 = chroma444 && !sidecar
        // 弱网 / 公网中继帧率封顶：单 TCP 中继（4G/5G 回落）封顶 30 fps，公网直连封顶 60 fps，局域网保留 120 fps。
        // 避免在 2 Mbps / 100 ms RTT 中继上跑 120 fps 把 28 KB 在途窗口打爆引发队头阻塞与高延迟。
        let pathCappedMaxFPS: Int? = switch origin.path {
        case .relay: min(request.maxFrameRate ?? 60, 30)
        case .direct, .customAddress: min(request.maxFrameRate ?? 60, 60)
        case .localNetwork: request.maxFrameRate
        }
        let negotiatedFrameRate = RemoteEncoderCapabilities.negotiatedFrameRate(
            codec: request.codec, width: size.width, height: size.height, tenBit: sidecar, chroma444: streamChroma444,
            requestedMax: pathCappedMaxFPS)
        let rdmaZeroCodec = rdmaSender?.isActive == true
            && RemoteRDMAGeometry.supportsZeroCodec(width: size.width, height: size.height)
        let captureOptions = RemoteCaptureOptions(tenBit: sidecar, chroma444: streamChroma444,
                                                  stillChroma444: chroma444 && sidecar,
                                                  frameRate: negotiatedFrameRate,
                                                  preferRawBGRA: rdmaZeroCodec)
        let chromeLookup = environment.windowChromeState
        var windowChrome: (@Sendable () -> RemoteDesktopWindows.ChromeState?)?
        if let id = display.windowID {
            windowChrome = { chromeLookup(id) }
        }
        let streamer = RemoteDesktopStreamer(
            link: link, channel: channel, codec: request.codec, width: size.width, height: size.height, display: display,
            sidecarRefine: sidecar, chroma444: chroma444, fullFrameRate: captureOptions.frameRate,
            sendsLatency: request.latencyStats == true, path: origin.path, video: video,
            rdma: rdmaBox,
            source: environment.buildSource(display: display, width: size.width, height: size.height, options: captureOptions),
            injector: injector,
            cursorLocation: pointerLocation,
            clipboard: canControl && peerTakesClipboard ? environment.clipboard : nil,
            humanInput: server.humanInput, sendsPopups: request.popupOverlay == true,
            windowChrome: windowChrome,
            onFirstInput: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.server.desktopInputStarted(connection: self, channel: channel)
                    }
                }
            },
            onSourceStopped: { [weak self] error in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        AppLogger.info("远程桌面采集停止：\(error?.localizedDescription ?? "无错误")", category: RemoteLog.category)
                        guard let self else { return }
                        let reason = self.server.desktopEnvironment.captureFailureMessage(String(localized: "Mac 上的屏幕采集已停止"))
                        self.stopDesktop(channel: channel, notify: true, reason: reason)
                    }
                }
            })
        // 锁屏单窗口不再冻结首帧：立即发当前尺寸画面供按进程直操，解锁后由 `awaitWindowFit` 原地 retarget。
        let slot = DesktopStreamSlot(
            channel: channel, streamer: streamer, windowID: display.windowID,
            virtualDisplayOwnerID: acquiredVirtualOwnerID,
            canControl: canControl, watching: watching,
            wantsCursorImages: request.cursorImages == true, ownsPointer: ownsPointer, usesDatagrams: video != nil,
            curtainHolderID: heldCurtain ? curtainHolderID : nil,
            windowStream: display.windowID.flatMap { canControl ? ($0, request.maxWidth, request.maxHeight) : nil })
        desktops[channel] = slot
        handedVirtualDisplayToSlot = true
        handedCurtainToSlot = true
        if video != nil { activeVideoDatagramChannel = channel }
        desktopRoute.add(streamer)
        if let windowID = display.windowID, request.windowKeepFront == true, canControl {
            keepWindowFront(windowID, channel: channel)
        }
        server.claimDesktop(connection: self, channel: channel, canControl: canControl, watching: watching)
        setupScreenControl()
        let owner = display.windowID.flatMap { environment.windowOwner($0) }
        let info = RemoteDesktopInfo(
            requestID: request.requestID, displayID: display.id,
            displayWidth: announced.bounds.width, displayHeight: announced.bounds.height,
            streamWidth: announcedSize.width, streamHeight: announcedSize.height, codec: request.codec, canControl: canControl,
            controlNote: canControl || watching ? nil : String(localized: "Mac 未授予「辅助功能」权限，仅可查看。在 Mac 的「设置 › 远程控制」中授权并重启 uTerm。"),
            videoDatagrams: video != nil ? true : nil,
            displays: { let all = environment.listDisplays(); return all.isEmpty ? nil : all }(),
            windowID: display.windowID, windowTitle: windowTitle,
            chroma444: chroma444 ? true : nil,
            frameRate: captureOptions.frameRate,
            watchOnly: watching ? true : nil,
            rdmaRaw: rdmaZeroCodec ? true : nil,
            isVirtualDisplay: acquiredVirtualOwnerID != nil ? true : nil,
            appName: owner?.app,
            appPID: owner.map { Int32($0.pid) },
            appBundleID: owner.flatMap { environment.windowBundleID($0.pid) },
            appIconPNG: owner?.iconPNG)
        AppLogger.info("远程桌面：\(device) 开始\(watching ? "旁观" : "查看")，\(size.width)×\(size.height) \(request.codec.rawValue)"
                       + "\(chroma444 ? " 4:4:4" : "") \(captureOptions.frameRate)fps，可控制 \(canControl)（并发 \(self.desktops.count) 路）",
                       category: RemoteLog.category)
        Task {
            do {
                try await streamer.start()
            } catch {
                guard desktops[channel]?.streamer === streamer else { return }
                stopDesktop(channel: channel, notify: false)
                rejectCapture(String(localized: "Mac 上的屏幕采集无法启动：\(error.localizedDescription)"))
                return
            }
            guard desktops[channel]?.streamer === streamer, !isClosed else {
                streamer.stop()
                return
            }
            streamer.activate(started: RemoteMessage(.desktopStarted, channel: channel, payload: RemoteJSON.encode(info)))
            // 初始锁屏状态、光标形状排在 `desktopStarted` 之后发：对端要先靠它绑定通道，才接得到后续消息。
            sendScreenState(to: channel)
            if request.cursorImages == true, !ownsPointer { syncCursorShapes(pushInitialTo: channel) }
        }
        if let awaitedFit, let windowID = display.windowID {
            awaitWindowFit(awaitedFit, windowID: windowID, channel: channel)
        }
    }

    /// 回窗口列表。没开远程桌面、没有屏幕录制授权时回空表加一句原因（没授权时系统不给窗口标题）。
    fileprivate func listDesktopWindows(_ request: RemoteDesktopWindowListRequest) async {
        let environment = server.desktopEnvironment
        func reply(_ windows: [RemoteDesktopWindowSummary], _ message: String? = nil) {
            guard !isClosed else { return }
            link.send(RemoteMessage(.desktopWindowList, payload: RemoteJSON.encode(
                RemoteDesktopWindowList(requestID: request.requestID, windows: windows, message: message))))
        }
        guard environment.isEnabled() else {
            return reply([], String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        guard await environment.screenCaptureAuthorized() else {
            return reply([], String(localized: "Mac 未授予 uTerm「屏幕录制」权限。在 Mac 的「设置 › 远程控制」中授权。"))
        }
        if let ids = request.thumbnailsFor {
            let range = RemoteDesktopWindowListRequest.thumbnailPixelRange
            let pixels = min(range.upperBound, max(range.lowerBound, request.thumbnailPixels ?? 480))
            // 只给列表里有的窗口截：主控端拿不到列表之外的窗口的画面。
            let listed = Set(environment.listWindows().map(\.id))
            var thumbnails: [String: Data] = [:]
            for id in ids.prefix(RemoteDesktopWindowListRequest.thumbnailBatch) where listed.contains(id) {
                if let data = await environment.windowThumbnail(id, pixels) { thumbnails[String(id)] = data }
            }
            guard !isClosed else { return }
            link.send(RemoteMessage(.desktopWindowList, payload: RemoteJSON.encode(
                RemoteDesktopWindowList(requestID: request.requestID, windows: [], thumbnails: thumbnails))))
            return
        }
        let windows = environment.listWindows()
        guard !isClosed else { return }
        // 图标只给认得它的主控端；只带列表里出现的 App。
        var icons: [String: Data]?
        if peerSupportsWindowIcons {
            let apps = Set(windows.map(\.app))
            let found = environment.listWindowIcons().filter { apps.contains($0.key) }
            icons = found.isEmpty ? nil : found
        }
        link.send(RemoteMessage(.desktopWindowList, payload: RemoteJSON.encode(
            RemoteDesktopWindowList(requestID: request.requestID, windows: windows, message: nil, icons: icons))))
    }

    /// 回装着的 App，或其中几个的图标。
    private func listDesktopApps(_ request: RemoteDesktopAppsRequest) async {
        let environment = server.desktopEnvironment
        var list = RemoteDesktopAppList(requestID: request.requestID)
        if !environment.isEnabled() {
            list.message = String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。")
        } else if let ids = request.iconsFor {
            list.icons = await environment.appIcons(Array(ids.prefix(RemoteDesktopAppsRequest.iconBatch)))
        } else {
            list.apps = await environment.listApps()
        }
        guard !isClosed else { return }
        link.send(RemoteMessage(.desktopAppList, payload: RemoteJSON.encode(list)))
    }

    /// 打开一个 App，把它的窗口回给主控端。打开 App 算控制这台 Mac：门禁和注入键鼠一样（「辅助功能」授权），
    /// 锁着屏时也不做。
    private func launchDesktopApp(_ request: RemoteDesktopAppLaunchRequest) async {
        let environment = server.desktopEnvironment
        func reply(_ window: RemoteDesktopWindowSummary?, _ message: String? = nil) {
            guard !isClosed else { return }
            link.send(RemoteMessage(.desktopAppLaunchResult, payload: RemoteJSON.encode(
                RemoteDesktopAppLaunchResult(requestID: request.requestID, window: window, message: message))))
        }
        guard environment.isEnabled() else {
            return reply(nil, String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        guard await environment.canPostEvents() else {
            return reply(nil, String(localized: "Mac 未授予「辅助功能」权限，仅可查看。在 Mac 的「设置 › 远程控制」中授权并重启 uTerm。"))
        }
        guard !environment.isScreenLocked() else {
            return reply(nil, String(localized: "Mac 已锁定。请先解锁，再打开 App。"))
        }
        guard let app = await environment.listApps().first(where: { $0.id == request.id }) else {
            return reply(nil, String(localized: "找不到这个 App，它可能已被移走或删除。"))
        }
        // 从手机的 Mac 面板里直接打开时显示器可能睡着，这时窗口列不出来。
        if let display = environment.display(nil) { await environment.wakeDisplay(display.id) }
        guard !isClosed else { return }
        let device = peerName
        do {
            let window = try await environment.launchApp(app.id, request.activate)
            AppLogger.info("远控：\(device) 打开 App \(app.name)：\(window.map { "窗口 \($0.id)" } ?? "没有窗口")",
                           category: RemoteLog.category)
            reply(window)
        } catch {
            AppLogger.notice("远控：\(device) 打开 App \(app.name) 失败：\(error.localizedDescription)", category: RemoteLog.category)
            reply(nil, String(localized: "无法打开 \(app.name)：\(error.localizedDescription)"))
        }
    }

    /// 主控端的画布变了（转屏、键盘弹出收起、代理窗拖拽）：不停流，把正在看的窗口改成新的大小，流原地换尺寸
    /// （`RemoteDesktopStreamer.retarget`）。高频拖拽时采用 latest-wins 合并，仅保留最新尺寸，避免旧尺寸串行排队拖慢响应。
    private func refitDesktopWindow(_ fit: RemoteDesktopFit, channel: UInt32) {
        guard let slot = desktops[channel] else { return }
        if slot.fitWaitTask != nil {
            // 还在等锁屏解开后调大小：换成新要的大小，到时候按它调。
            slot.pendingFit = CGSize(width: fit.width, height: fit.height)
            return
        }
        slot.queuedRefit = fit
        guard slot.refitTask == nil else { return }
        slot.refitTask = Task { [weak self] in
            while let self, !self.isClosed, let currentSlot = self.desktops[channel],
                  currentSlot === slot, let nextFit = currentSlot.queuedRefit {
                currentSlot.queuedRefit = nil
                await self.performWindowRefit(nextFit, channel: channel)
            }
            slot.refitTask = nil
        }
    }

    private func handleDesktopMenuRequest(_ request: RemoteDesktopMenuRequest, channel: UInt32) {
        guard let slot = desktops[channel], let windowID = slot.windowID else { return }
        let environment = server.desktopEnvironment
        Task { [weak self] in
            guard let snapshot = await environment.readWindowMenu(windowID, request.path) else {
                AppLogger.info("远程桌面：读取窗口 \(windowID) 菜单栏失败（path=\(request.path?.description ?? "root")）",
                               category: RemoteLog.category)
                return
            }
            guard let self, !self.isClosed, self.desktops[channel] === slot else { return }
            self.link.send(RemoteMessage(.desktopMenuSnapshot, channel: channel, payload: RemoteJSON.encode(snapshot)))
        }
    }

    private func handleWindowTopologySubscribe(_ enabled: Bool) {
        windowTopologySubscription &+= 1
        if !enabled {
            stopWindowTopology()
            return
        }
        guard windowTopologyMonitor == nil else { return }
        let environment = server.desktopEnvironment
        guard environment.isEnabled(), let factory = environment.makeWindowTopologyMonitor else { return }
        let includeIcons = peerSupportsWindowIcons
        let subscription = windowTopologySubscription
        Task { [weak self] in
            guard await environment.screenCaptureAuthorized() else { return }
            guard let self, !self.isClosed, self.windowTopologySubscription == subscription,
                  self.windowTopologyMonitor == nil, environment.isEnabled() else { return }
            let monitor = factory(includeIcons) { [weak self] update in
                guard let self, !self.isClosed else { return }
                // 和窗口列表请求一样每次都看开关：Mac 上关了远程桌面，窗口标题、App 名就不再往外送。
                guard environment.isEnabled() else {
                    self.stopWindowTopology()
                    return
                }
                self.link.send(RemoteMessage(.desktopWindowTopology, payload: RemoteJSON.encode(update)))
            }
            self.windowTopologyMonitor = monitor
            monitor.start()
        }
    }

    /// Mac 上关了远程桌面、主控端退订、连接断开时：停掉拓扑推送。
    func stopWindowTopology() {
        windowTopologyMonitor?.stop()
        windowTopologyMonitor = nil
    }

    private func handleDesktopMenuInvoke(_ invoke: RemoteDesktopMenuInvoke, channel: UInt32) {
        guard let slot = desktops[channel], let windowID = slot.windowID, slot.canControl else { return }
        let environment = server.desktopEnvironment
        Task {
            _ = await environment.invokeWindowMenu(windowID, invoke.path, invoke.expectedTitle)
        }
    }

    private func handleDesktopWindowAction(_ request: RemoteDesktopWindowAction, channel: UInt32) {
        guard let slot = desktops[channel], let windowID = slot.windowID, slot.canControl else { return }
        let environment = server.desktopEnvironment
        let streamer = slot.streamer
        Task { [weak streamer] in
            switch request.action {
            case .toggleFullScreen:
                _ = await environment.toggleWindowFullScreen(windowID)
                // 原生全屏过渡动画约 0.5–0.8 秒：动作触发后与动画落定后分别补查一次全屏态与红绿灯。
                // 仅弱持有 streamer，避免在 sleep 期间强持有 connection（其 `server` 为 unowned）。
                streamer?.refreshWindowChromeNow()
                try? await Task.sleep(for: .milliseconds(300))
                streamer?.refreshWindowChromeNow()
                try? await Task.sleep(for: .milliseconds(600))
                streamer?.refreshWindowChromeNow()
            }
        }
    }

    private func performWindowRefit(_ fit: RemoteDesktopFit, channel: UInt32) async {
        guard !isClosed, let slot = desktops[channel], let target = slot.windowStream else { return }
        let environment = server.desktopEnvironment
        let fitSize = CGSize(width: fit.width, height: fit.height)
        // 拖拽进行中（live == true）走零冻结快路径：
        // - 不调用 holdForRetarget()（画面流全程保持 60–120 FPS 不冻结）；
        // - 不调用 settle() 休眠等待，也不触发 SCStream.updateConfiguration / 重建编码器；
        // - 单次 AXSize（~1–2 ms）后 SCStream 下一个 VSync 自动带出缩放后的实时窗口与 contentFraction，
        //   等用户松手（live != true）再执行一次完整的原生 2× Retina retarget。
        if fit.live == true, let liveFit = environment.liveFitWindow {
            let original = await liveFit(target.windowID, fitSize)
            if let original, desktopWindowRestores[target.windowID] == nil {
                desktopWindowRestores[target.windowID] = original
            }
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        // 松手定稿：改窗口大小到新尺寸的第一帧之间的过渡画面一张都不送，主控端停在上一张上，等原生 2× 锐利新帧一次换完。
        slot.streamer.holdForRetarget()
        let original = await environment.fitWindow(target.windowID, fitSize)
        // 第一次改它的大小时记下原来的位置，结束时还原到那儿。
        if let original, desktopWindowRestores[target.windowID] == nil {
            desktopWindowRestores[target.windowID] = original
        }
        guard !isClosed, desktops[channel] === slot, let window = environment.window(target.windowID) else {
            slot.streamer.cancelRetargetHold()
            return
        }
        let size = RemoteDesktopGeometry.streamSize(
            displayPixels: CGSize(width: window.display.pixelWidth, height: window.display.pixelHeight),
            maxWidth: target.maxWidth, maxHeight: target.maxHeight)
        AppLogger.info("远程桌面：改窗口大小 \(RemoteConnectTrace.millis(clock.now - started)) ms，流原地换成 \(size.width)×\(size.height)",
                       category: RemoteLog.category)
        slot.streamer.retarget(display: window.display, width: size.width, height: size.height)
        // 看着的时候 Mac 锁了屏、手机这时弹出 / 收起键盘：辅助功能改不动，画面照旧按窗口现在的大小走（留黑边），
        // 等解锁了再调（2026-11-27 真机：以前解锁后没人再调，下次连上来窗口还是这一次的大小）。
        if original == nil, environment.isScreenLocked(),
           !RemoteWindowFitWait.fits(fit: fitSize, window: window.display.bounds.size) {
            AppLogger.notice("远程桌面：Mac 锁着屏，窗口没调成 \(Int(fitSize.width))×\(Int(fitSize.height)) 点"
                             + "（现在 \(Int(window.display.bounds.width))×\(Int(window.display.bounds.height))），解锁后再调",
                             category: RemoteLog.category)
            awaitWindowFit(fitSize, windowID: target.windowID, channel: channel)
        }
    }

    private func awaitWindowFit(_ fit: CGSize, windowID: UInt32, channel: UInt32) {
        guard let slot = desktops[channel] else { return }
        slot.fitWaitTask?.cancel()
        slot.pendingFit = fit
        slot.fitWaitTask = Task { [weak self, weak slot] in
            let clock = ContinuousClock()
            var lastTry = clock.now
            // 这段等待里最近一次看到解锁的时刻：解锁后头几次常常还调不动，再试 `RemoteWindowFitWait.unlockGrace`。
            var unlockedAt: ContinuousClock.Instant?
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.windowFitPollInterval)
                guard !Task.isCancelled, let self, let slot, !self.isClosed, self.desktops[channel] === slot else { return }
                let environment = self.server.desktopEnvironment
                let locked = environment.isScreenLocked()
                guard !locked || clock.now - lastTry >= Self.windowFitLockedRetry else { continue }
                lastTry = clock.now
                let target = slot.pendingFit ?? fit
                let original = await environment.fitWindow(windowID, target)
                guard !Task.isCancelled, !self.isClosed, self.desktops[channel] === slot else { return }
                if let original, self.desktopWindowRestores[windowID] == nil {
                    self.desktopWindowRestores[windowID] = original
                }
                guard let window = environment.window(windowID) else {
                    // 窗口没了：放开，采集那头自己会停。
                    self.finishWindowFitWait(slot: slot, window: nil)
                    return
                }
                let stillLocked = environment.isScreenLocked()
                if stillLocked {
                    unlockedAt = nil
                } else if unlockedAt == nil {
                    unlockedAt = clock.now
                }
                if RemoteWindowFitWait.mustWait(fit: target, window: window.display.bounds.size, resized: original != nil,
                                                locked: stillLocked, unlockedFor: unlockedAt.map { clock.now - $0 }) { continue }
                AppLogger.notice("远程桌面：\(locked ? "锁屏时" : "解锁后")窗口调到了 \(Int(window.display.bounds.width))×"
                                 + "\(Int(window.display.bounds.height)) 点（要 \(Int(target.width))×\(Int(target.height))），开始发画面",
                                 category: RemoteLog.category)
                self.finishWindowFitWait(slot: slot, window: window.display)
                return
            }
        }
    }

    /// 把为流调过大小的窗口放回去；改不动（锁着屏）就交给服务端，解锁后再放（`RemoteHostServer.restoreWindowLater`）。
    /// 2026-11-27 真机：锁着屏时手机断开，窗口一直留着手机的大小，下次连上来还当成它原来的样子。
    private static func restoreFittedWindow(_ pending: (id: UInt32, frame: CGRect), server: RemoteHostServer) async {
        guard await !server.desktopEnvironment.restoreWindow(pending.id, pending.frame) else { return }
        server.restoreWindowLater(pending.id, frame: pending.frame)
    }

    /// 不等了：流原地换成窗口现在的大小（`retarget` 放开冻结，下一张新尺寸的画面就是第一帧）。
    private func finishWindowFitWait(slot: DesktopStreamSlot, window: RemoteDesktopDisplay?) {
        slot.fitWaitTask = nil
        slot.pendingFit = nil
        guard let window else {
            slot.streamer.cancelRetargetHold()
            return
        }
        if let target = slot.windowStream {
            let size = RemoteDesktopGeometry.streamSize(
                displayPixels: CGSize(width: window.pixelWidth, height: window.pixelHeight),
                maxWidth: target.maxWidth, maxHeight: target.maxHeight)
            slot.streamer.retarget(display: window, width: size.width, height: size.height)
        } else {
            slot.streamer.cancelRetargetHold()
        }
    }

    /// 这条流还在的时候把窗口保持在最前：每隔 `windowFrontInterval` 看一眼，它的 App 不是当前 App 了就再提一次。
    /// 被别的 App 盖住的窗口 macOS 不让它重绘，画面就停在最后一帧（2026-11-18 user 反馈）。
    private func keepWindowFront(_ windowID: UInt32, channel: UInt32) {
        guard let slot = desktops[channel] else { return }
        slot.frontTask?.cancel()
        slot.frontTask = Task { [weak self, weak slot] in
            var raises = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.windowFrontInterval)
                guard !Task.isCancelled, let self, let slot, !self.isClosed, self.desktops[channel] === slot else { return }
                let environment = self.server.desktopEnvironment
                guard !environment.windowAppIsFront(windowID) else { continue }
                raises += 1
                // 头几次每次都记，之后每 30 次记一行。
                if raises <= 3 || raises % 30 == 0 {
                    AppLogger.info("远程桌面：正在看的窗口退到了后面，重新提到最前（第 \(raises) 次）", category: RemoteLog.category)
                }
                await environment.raiseWindow(windowID)
            }
        }
    }

    /// 结束当前连接上的全部桌面流（被别的设备接管、Mac 上解除帘幕、或点击断开）。
    /// `handsOff`：紧接着就有新的流接手屏幕（见 `stopDesktop`）。
    func stopAllDesktops(notify: Bool, reason: String = "", restoresWindow: Bool = true, handsOff: Bool = false) {
        for channel in Array(desktops.keys) {
            stopDesktop(channel: channel, notify: notify, reason: reason, restoresWindow: restoresWindow, handsOff: handsOff)
        }
    }

    /// 结束桌面流。`notify` = 告诉手机（Mac 上断开、被别的设备接管、采集停了）。
    /// `handsOff` = 换流：新的流马上接手屏幕，不报「没人看了」。否则无头 Mac 的虚拟屏可能在新流刚建在它上面时被拆掉
    ///（会话中接上过真显示器时，没人看就立刻拆）。
    func stopDesktop(channel: UInt32, notify: Bool, reason: String = "", restoresWindow: Bool = true,
                     handsOff: Bool = false) {
        guard let slot = desktops.removeValue(forKey: channel) else { return }
        slot.cancelTasks()
        if restoresWindow, let windowID = slot.windowID, desktopWindowRestores[windowID] != nil {
            // 为这条流调过大小的窗口放回去——等一小会儿，主控端马上按新尺寸再开同一个窗口时就不用折腾了。
            windowRestoreTasks[windowID]?.cancel()
            windowRestoreTasks[windowID] = Task { [weak self] in
                try? await Task.sleep(for: Self.windowRestoreGrace)
                guard !Task.isCancelled, let self,
                      let frame = self.desktopWindowRestores.removeValue(forKey: windowID) else { return }
                self.windowRestoreTasks.removeValue(forKey: windowID)
                await Self.restoreFittedWindow((windowID, frame), server: self.server)
            }
        } else if restoresWindow, let windowID = slot.windowID, !server.hasPendingWindowRestore(windowID),
                  !desktops.values.contains(where: { $0.windowID == windowID }),
                  !server.hasActiveWindowStream(windowID: windowID, excluding: id) {
            // 没有要放回的记录、也没排着等解锁后放回，且其他连接也没有在看同一窗口：交还为它留着的虚拟屏
            // （开流时挪不动、窗口却本来就在虚拟屏上的那种，见 `RemoteWindowStage.fit`）。没上过虚拟屏的窗口这一步什么都不做。
            server.desktopEnvironment.abandonWindow(windowID)
        }
        stopAudio(channel: channel, notify: nil)
        audioRequestGenerations[channel] = nil
        if activeVideoDatagramChannel == channel {
            activeVideoDatagramChannel = nil
        }
        desktopRoute.remove(channel: channel)
        slot.streamer.stop()
        if let virtualOwnerID = slot.virtualDisplayOwnerID {
            server.desktopEnvironment.releaseVirtualDisplay(virtualOwnerID)
        }
        syncCursorShapes(pushInitialTo: nil)
        if let holderID = slot.curtainHolderID {
            slot.curtainHolderID = nil
            server.releaseCurtainHolder(holderID)
        }
        if desktops.isEmpty {
            teardownScreenControl()
        }
        server.releaseDesktop(connection: self, channel: channel, handsOff: handsOff)
        if notify {
            link.send(RemoteMessage(.closed, channel: channel, payload: Data(reason.utf8)))
        }
    }
}

// MARK: - 程序的屏幕会话（computer use）

extension RemoteHostConnection {
    /// 开程序的屏幕会话：「允许远程桌面」→ 屏幕录制（必需）、辅助功能（决定能不能操作）→ 叫醒显示器 → 取目标
    /// （窗口先提到最前）→ 登记指示条 → 回 70。不建编码器、不推流、不改窗口大小、不开帘幕、不碰人的远程桌面。
    fileprivate func openComputerUse(_ request: RemoteComputerUseOpenRequest) async {
        let channel = nextChannel
        nextChannel &+= 1
        let environment = server.desktopEnvironment
        func reply(_ info: RemoteComputerUseInfo) {
            link.send(RemoteMessage(.computerUseOpened, channel: channel, payload: RemoteJSON.encode(info)))
        }
        func reject(_ failure: RemoteComputerUseInfo.Failure, _ message: String) {
            reply(RemoteComputerUseInfo(requestID: request.requestID, failure: failure, message: message))
        }
        guard environment.isEnabled() else {
            return reject(.disabled, String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        async let screenAuthorized = environment.screenCaptureAuthorized()
        async let postEventsAuthorized = environment.canPostEvents()
        let (canCapture, canControl) = await (screenAuthorized, postEventsAuthorized)
        guard !isClosed else { return }
        guard canCapture else {
            return reject(.screenPermission,
                          String(localized: "Mac 未授予 uTerm「屏幕录制」权限。在 Mac 的「设置 › 远程控制」中授权。"))
        }
        await environment.wakeDisplay(request.displayID ?? CGMainDisplayID())
        guard !isClosed else { return }
        let curtainHolderID = UUID()
        var heldCurtain = false
        var handedCurtainToSession = false
        defer {
            if heldCurtain, !handedCurtainToSession {
                server.releaseCurtainHolder(curtainHolderID)
            }
        }
        let controllerLabel = "\(peerName) · \(request.agentName)"
        if canControl {
            heldCurtain = await server.acquireAutoUnlockIfNeeded(holderID: curtainHolderID, controllerName: controllerLabel)
            guard !isClosed else { return }
        }
        guard var display = environment.display(request.displayID) ?? environment.display(nil) else {
            return reject(.captureFailed, String(localized: "找不到 Mac 的显示器"))
        }
        var title: String?
        if let windowID = request.windowID {
            if canControl { await environment.raiseWindow(windowID) }
            guard !isClosed else { return }
            guard let window = environment.window(windowID) else {
                return reject(.windowGone, String(localized: "找不到要操作的窗口，它可能已经关闭或挪到了别的桌面"))
            }
            display = window.display
            title = window.title
        }
        if let current = computerUse {
            stopComputerUse(channel: current.channel, reason: .released, notify: true)
        }
        let serverRef = self.server
        let session = RemoteComputerUseSession(
            channel: channel, agentName: request.agentName, deviceName: peerName, canControl: canControl, target: display,
            targetTitle: title, followsMainDisplay: request.displayID == nil, link: link, environment: environment,
            humanInput: server.humanInput,
            gate: server.agentInjectionGate,
            curtainHolderID: heldCurtain ? curtainHolderID : nil,
            autoUnlock: { [weak serverRef] holderID in
                guard let serverRef else { return false }
                return await serverRef.acquireAutoUnlockIfNeeded(holderID: holderID, controllerName: controllerLabel)
            },
            releaseCurtainHolder: { [weak serverRef] holderID in
                serverRef?.releaseCurtainHolder(holderID)
            })
        handedCurtainToSession = true
        session.onClose = { [weak self] _ in self?.computerUseEnded(channel: channel) }
        computerUse = session
        server.claimAgentViewer(connection: self, channel: channel, agentName: request.agentName, canControl: canControl)
        reply(RemoteComputerUseInfo(
            requestID: request.requestID, canControl: canControl,
            controlNote: canControl ? nil : RemoteComputerUseSession.noControlMessage,
            target: session.targetInfo,
            displays: { let all = environment.listDisplays(); return all.isEmpty ? nil : all }()))
        AppLogger.notice("远控：\(self.peerName) 上的 \(request.agentName) 开始操作这台 Mac 的屏幕"
                         + "（\(display.windowID.map { "窗口 \($0)" } ?? "显示器 \(display.id)")，可操作 \(canControl)）",
                         category: RemoteLog.category)
    }

    /// 结束程序的屏幕会话。`notify`：告诉主控端（Mac 上点了停止、换了新会话）。
    func stopComputerUse(channel: UInt32, reason: RemoteComputerUseClose.Reason, notify: Bool) {
        guard let session = computerUse, session.channel == channel else { return }
        session.close(reason: reason, notify: notify)
    }

    private func computerUseEnded(channel: UInt32) {
        guard computerUse?.channel == channel else { return }
        computerUse = nil
        server.releaseAgentViewer(connection: self, channel: channel)
    }
}

// MARK: - 光标形状

extension RemoteHostConnection {
    /// 每 100 ms 看一眼系统光标，形状变了才推给所有要光标形状的桌面通道。
    func syncCursorShapes(pushInitialTo initialChannel: UInt32?) {
        let wantsChannels = desktops.values.filter { $0.wantsCursorImages && !$0.ownsPointer }.map(\.channel)
        guard !wantsChannels.isEmpty else {
            stopCursorShapes()
            return
        }
        let environment = server.desktopEnvironment
        guard let signature = environment.cursorSignature, let image = environment.cursorImage else { return }
        if cursorShapeTimer == nil {
            let tick: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                let channels = self.desktops.values.filter { $0.wantsCursorImages && !$0.ownsPointer }.map(\.channel)
                guard !channels.isEmpty, let current = signature(), current != self.lastCursorSignature else { return }
                self.lastCursorSignature = current
                guard let shape = image() else { return }
                let payload = RemoteJSON.encode(shape)
                for ch in channels {
                    self.link.send(RemoteMessage(.desktopCursorImage, channel: ch, payload: payload))
                }
            }
            tick()
            // `CGSCurrentCursorSeed()` 读取耗时约 50 ns，40 ms 轮询零开销且可实现近乎即时的指针形态同步。
            let timer = Timer(timeInterval: 0.04, repeats: true) { _ in MainActor.assumeIsolated { tick() } }
            RunLoop.main.add(timer, forMode: .common)
            cursorShapeTimer = timer
        } else if let initialChannel, desktops[initialChannel] != nil, let shape = image() {
            link.send(RemoteMessage(.desktopCursorImage, channel: initialChannel, payload: RemoteJSON.encode(shape)))
        }
    }

    func stopCursorShapes() {
        cursorShapeTimer?.invalidate()
        cursorShapeTimer = nil
        lastCursorSignature = nil
    }
}

// MARK: - 声音

extension RemoteHostConnection {
    /// 手机打开了扬声器：开一条声音流。先发格式，之后的声音包按它解。开不起来（Mac 上关了开关、编码器或采集起不来）
    /// 回一条没有编码的格式，带上原因，桌面流不受影响。
    fileprivate func startAudio(_ request: RemoteDesktopAudioRequest, channel: UInt32, generation: Int) async {
        guard generation == audioRequestGenerations[channel], let current = desktops[channel],
              peerSupportsAudio else { return }
        stopAudio(channel: channel, notify: nil)
        let windowAppOnly = request.windowAppOnly == true && current.streamer.display.windowID != nil
        if windowAppOnly {
            appAudioChannels.insert(channel)
        } else {
            for other in audios.keys where !appAudioChannels.contains(other) { stopAudio(channel: other, notify: nil) }
        }
        let stream = audioStreams.next()
        let environment = server.desktopEnvironment
        func refuse(_ message: String) {
            link.send(RemoteMessage(.desktopAudioFormat, channel: channel, payload: RemoteJSON.encode(
                RemoteDesktopAudioFormat(stream: stream, codec: nil, message: message))))
        }
        guard environment.isAudioEnabled(), let makeSource = environment.makeAudioSource else {
            return refuse(String(localized: "Mac 未开启「允许传输声音」。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        let display = current.streamer.display
        let numbers = audioStreams
        let streamer = RemoteAudioStreamer(
            link: link, channel: channel, stream: stream, codecs: request.codecs,
            nextStream: { numbers.next() },
            linkInfo: Self.audioLinkInfo(link: link, path: origin.path, video: current.streamer,
                                         lossless: peerSupportsAudioLossless),
            datagrams: current.streamer.datagramChannel,
            source: makeSource(display, windowAppOnly),
            onSourceStopped: { [weak self] error in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        AppLogger.info("远程桌面声音采集停止：\(error?.localizedDescription ?? "无错误")", category: RemoteLog.category)
                        self?.stopAudio(channel: channel, notify: String(localized: "Mac 上的声音采集已停止"))
                    }
                }
            })
        audios[channel] = streamer
        do {
            let format = try await streamer.start()
            // 等采集起来的这段时间里，桌面流可能结束了、声音可能又被关了。
            guard audios[channel] === streamer, desktops[channel] != nil, !isClosed else {
                streamer.stop()
                return
            }
            link.send(RemoteMessage(.desktopAudioFormat, channel: channel, payload: RemoteJSON.encode(format)))
            server.desktopAudioChanged(connection: self, channel: channel, on: true)
            AppLogger.info("远程桌面：开始向 \(self.peerName) 传输声音（\(streamer.codec.rawValue)）", category: RemoteLog.category)
        } catch {
            guard audios[channel] === streamer else { return }
            audios[channel] = nil
            appAudioChannels.remove(channel)
            streamer.stop()
            if case RemoteAudioStreamerError.noCodec = error {
                refuse(String(localized: "Mac 无法编码手机支持的声音格式"))
            } else {
                refuse(String(localized: "Mac 上的声音采集无法启动：\(error.localizedDescription)"))
            }
        }
    }

    /// 声音档位要的链路情况（在连接队列上调）。直连走数据报时用发送节奏与丢包率；局域网 TCP 没有节奏，
    /// 用画面编码器眼下的码率当容量（画面码控对局域网的估计）；中继给固定档。
    static func audioLinkInfo(link: RemoteLink, path: RemoteLinkPath, video: RemoteDesktopStreamer,
                              lossless: Bool) -> () -> RemoteAudioPolicy.Link {
        let datagrams = video.datagramChannel != nil
        let stats = video.stats
        return {
            if datagrams, let state = link.datagramLinkState {
                return RemoteAudioPolicy.Link(path: .direct, capacity: state.pacingRate * 8, lossRate: state.lossRate,
                                              peerDecodesLossless: lossless)
            }
            if path == .relay { return RemoteAudioPolicy.Link(path: .relay) }
            let bitrate = stats.snapshot().bitrate
            return RemoteAudioPolicy.Link(path: .localNetwork, capacity: bitrate > 0 ? Double(bitrate) : nil,
                                          peerDecodesLossless: lossless)
        }
    }

    /// 停掉声音。`notify` 不为 nil 时告诉手机原因（它会把扬声器按钮复位并提示）。
    func stopAllAudio(notify reason: String?) {
        for channel in Array(audios.keys) { stopAudio(channel: channel, notify: reason) }
    }

    private func stopAudio(channel: UInt32, notify reason: String?) {
        appAudioChannels.remove(channel)
        guard let streamer = audios.removeValue(forKey: channel) else { return }
        streamer.stop()
        if audios.isEmpty { server.desktopAudioChanged(connection: self, channel: channel, on: false) }
        if let reason {
            link.send(RemoteMessage(.desktopAudioFormat, channel: streamer.channel, payload: RemoteJSON.encode(
                RemoteDesktopAudioFormat(stream: streamer.stream, codec: nil, message: reason))))
        }
    }
}

// MARK: - 远程解锁与帘幕

extension RemoteHostConnection {
    /// 开桌面流后（手机支持远程解锁时）：挂本连接的锁屏状态监听并确保服务端统一接好本机解除幕帘出口（多流并发时幂等只挂一次）。
    func setupScreenControl() {
        // 不看开关：开关关着也要推锁屏状态，手机才能显示「已锁定、未开启远程解锁」并在开关打开后立刻可用。
        guard peerSupportsUnlock, let controller = server.screenController, lockObservers.isEmpty else { return }
        server.ensureScreenControlWired()
        let center = DistributedNotificationCenter.default()
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            let observer = center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sendScreenState() }
            }
            lockObservers.append(observer)
        }
        watchAuthPrompts(controller)
    }

    /// 验证框与 `SecureInput` 没有统一通知可听，每半秒看一次（几毫秒），框或安全输入态变了就推新状态。
    private func watchAuthPrompts(_ controller: any RemoteScreenController) {
        authPromptWatch?.cancel()
        lastAuthPrompt = peerSupportsAuthPrompt ? reportableAuthPrompt(controller) : nil
        lastSecureInput = controller.isSecureInputActive
        authPromptWatch = Task { [weak self, weak controller] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.authPromptPollInterval)
                guard let self, let controller, !Task.isCancelled else { return }
                let prompt = self.peerSupportsAuthPrompt ? self.reportableAuthPrompt(controller) : nil
                let secure = controller.isSecureInputActive
                guard prompt != self.lastAuthPrompt || secure != self.lastSecureInput else { continue }
                if prompt != self.lastAuthPrompt, let prompt {
                    AppLogger.notice("远程桌面：Mac 上出现验证框（\(prompt.kind.rawValue)）", category: RemoteLog.category)
                }
                self.sendScreenState()
            }
        }
    }

    static let authPromptPollInterval: Duration = .milliseconds(500)

    /// 要报给主控端的框：锁屏上不报（先解锁），试过不收密码的不报。
    private func reportableAuthPrompt(_ controller: any RemoteScreenController) -> RemoteDesktopAuthPrompt? {
        guard !controller.isLocked, let prompt = controller.currentAuthPrompt(),
              !nonPasswordAuthPrompts.contains(prompt.id) else { return nil }
        return prompt
    }

    private func teardownScreenControl() {
        authPromptWatch?.cancel()
        authPromptWatch = nil
        lastAuthPrompt = nil
        lastSecureInput = false
        nonPasswordAuthPrompts.removeAll()
        for observer in lockObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        lockObservers.removeAll()
    }

    /// 把当前锁屏 / 帘幕 / 安全输入状态推给主控端（传通道只推给那一路，不传则广播给当前全部桌面流）。
    func sendScreenState(to targetChannel: UInt32? = nil) {
        guard peerSupportsUnlock, let controller = server.screenController else { return }
        let channels: [UInt32] = if let targetChannel {
            desktops[targetChannel] != nil ? [targetChannel] : []
        } else {
            Array(desktops.keys)
        }
        guard !channels.isEmpty else { return }
        let secure = controller.isSecureInputActive
        lastSecureInput = secure
        var state = RemoteDesktopScreenState(
            locked: controller.isLocked, curtained: controller.isCurtained,
            unlockAvailable: server.desktopEnvironment.isUnlockEnabled() && (server.desktopViewer?.canControl ?? false),
            secureInput: secure ? true : nil)
        if peerSupportsAuthPrompt {
            // 锁屏上不会有这类框；即使有也先解锁。
            state.authPrompt = reportableAuthPrompt(controller)
            lastAuthPrompt = state.authPrompt
        }
        let payload = RemoteJSON.encode(state)
        for ch in channels {
            link.send(RemoteMessage(.desktopScreenState, channel: ch, payload: payload))
        }
    }

    /// 发请求的这条连接正是在看屏幕、能控制的那一路（另一台已配对的手机没开桌面流，不能替它解锁）。
    private func ownsControllingDesktop(channel: UInt32) -> Bool {
        guard let slot = desktops[channel], slot.canControl, let viewer = server.desktopViewer else { return false }
        return viewer.connection == id && viewer.canControl
    }

    private func canUnlockRemotely(channel: UInt32) -> Bool {
        peerSupportsUnlock && server.desktopEnvironment.isUnlockEnabled()
            && ownsControllingDesktop(channel: channel) && server.screenController != nil
    }

    fileprivate func handleUnlock(requestID: UUID, password: String, channel: UInt32) {
        func reply(_ outcome: RemoteDesktopUnlockResult.Outcome) {
            link.send(RemoteMessage(.desktopUnlockResult, channel: channel,
                                    payload: RemoteJSON.encode(RemoteDesktopUnlockResult(requestID: requestID, outcome: outcome))))
        }
        guard canUnlockRemotely(channel: channel), !unlockInFlight, !server.isAutoUnlockInFlight,
              let controller = server.screenController else { return reply(.notAllowed) }
        guard controller.isLocked else { return reply(.notLocked) }
        AppLogger.info("远程桌面：\(self.peerName) 请求解锁 Mac", category: RemoteLog.category)
        unlockInFlight = true
        // 帘幕开着时注入的按键进不了锁屏密码框（2026-11-09 真机实测，见 `RemoteUnlockTypist`）：打字时撤掉，
        // 打完密码、按回车之前再挂上——锁屏一消失物理屏已经是黑的，不会闪出桌面。打字期间物理屏上看到的只是锁屏。
        let wasCurtained = controller.isCurtained
        if wasCurtained { controller.setCurtain(false) }
        let peerName = self.peerName
        Task {
            let attempt = await controller.unlock(password: password) {
                _ = controller.enableCurtain(controllerName: peerName)
            }
            let success = attempt == .unlocked
            unlockInFlight = false
            guard !isClosed, let slot = desktops[channel] else {
                // 手机在解锁过程中走了：通过服务端幕帘持有者协调，若已无其他持有者则立刻锁回，绝不误踢其他活跃流。
                if success {
                    let tempHolder = UUID()
                    server.registerCurtainHolder(tempHolder, unlocked: true)
                    server.releaseCurtainHolder(tempHolder)
                } else if controller.isCurtained != wasCurtained, !server.hasActiveCurtainHolders {
                    controller.setCurtain(wasCurtained, controllerName: wasCurtained ? peerName : nil)
                }
                return
            }
            if success {
                // 中途被 Mac 前的人解开时没走到回车那一步，这里补上帘幕。
                if !controller.isCurtained { _ = controller.enableCurtain(controllerName: peerName) }
                let holderID = slot.curtainHolderID ?? UUID()
                slot.curtainHolderID = holderID
                server.registerCurtainHolder(holderID, unlocked: true)
                AppLogger.info("远程桌面：解锁成功，已进入帘幕", category: RemoteLog.category)
            } else {
                // 没解开：恢复解锁前的帘幕状态，Mac 前的人还能看到锁屏。
                if controller.isCurtained != wasCurtained {
                    controller.setCurtain(wasCurtained, controllerName: wasCurtained ? peerName : nil)
                }
                AppLogger.info(attempt == .inputBlocked ? "远程桌面：解锁未进行（有程序占着键盘）"
                                                        : "远程桌面：解锁未成功（输完密码仍锁着）", category: RemoteLog.category)
            }
            reply(Self.unlockOutcome(attempt, peerKnowsBlocked: peerSupportsUnlockOutcomes))
            sendScreenState()
        }
    }

    /// 回应屏上的验证框。和远程解锁同一道门：开了「允许远程解锁」、是正在看屏幕且能控制的那一路。
    fileprivate func handleAuthPrompt(_ request: RemoteDesktopAuthPromptRequest, password: String?, channel: UInt32) {
        func reply(_ outcome: RemoteDesktopAuthPromptResult.Outcome) {
            link.send(RemoteMessage(.desktopAuthPromptResult, channel: channel, payload: RemoteJSON.encode(
                RemoteDesktopAuthPromptResult(requestID: request.requestID, outcome: outcome))))
        }
        guard peerSupportsAuthPrompt, canUnlockRemotely(channel: channel), !authPromptInFlight, !unlockInFlight,
              let controller = server.screenController else { return reply(.notAllowed) }
        guard !controller.isLocked else { return reply(.gone) }
        if request.action == .fill, password?.isEmpty ?? true { return reply(.notFocused) }
        AppLogger.info("远程桌面：\(self.peerName) 回应 Mac 上的验证框（\(request.action.rawValue)）",
                       category: RemoteLog.category)
        authPromptInFlight = true
        Task {
            let attempt = await controller.answerAuthPrompt(id: request.promptID, action: request.action,
                                                            password: password)
            authPromptInFlight = false
            if attempt == .noPasswordField { nonPasswordAuthPrompts.insert(request.promptID) }
            AppLogger.notice("远程桌面：验证框回应结果 \(String(describing: attempt))", category: RemoteLog.category)
            guard !isClosed, desktops[channel] != nil else { return }
            reply(Self.authPromptOutcome(attempt))
            sendScreenState()
        }
    }

    nonisolated static func authPromptOutcome(_ attempt: RemoteAuthPromptAttempt) -> RemoteDesktopAuthPromptResult.Outcome {
        switch attempt {
        case .accepted: .accepted
        case .rejected: .rejected
        case .cancelled: .cancelled
        case .gone: .gone
        case .notFocused: .notFocused
        case .noPasswordField: .noPasswordField
        }
    }

    /// 解锁结果怎么告诉对端：老对端不认 `inputBlocked`，退回 `stillLocked`。
    nonisolated static func unlockOutcome(_ attempt: RemoteUnlockAttempt,
                                          peerKnowsBlocked: Bool) -> RemoteDesktopUnlockResult.Outcome {
        switch attempt {
        case .unlocked: .unlocked
        case .stillLocked: .stillLocked
        case .inputBlocked: peerKnowsBlocked ? .inputBlocked : .stillLocked
        }
    }

    fileprivate func setCurtain(_ on: Bool, channel: UInt32) {
        // 收到就记一笔（notice 落盘）：2026-12-11 解锁后帘幕关不掉、重连才关上，事后日志里看不出手机发没发、发的是开还是关。
        let current = server.screenController?.isCurtained
        AppLogger.notice("远程桌面：\(self.peerName) 要\(on ? "开" : "关")帘幕（现在\(current == true ? "开着" : "关着")）",
                         category: RemoteLog.category)
        guard let controller = server.screenController, ownsControllingDesktop(channel: channel) else {
            AppLogger.notice("远程桌面：帘幕请求没照办：这一路不是正在看、能控制的那一路"
                             + "（通道 \(channel)，在看的 \(self.server.desktopViewer.map { "\($0.deviceName) 通道 \($0.channel) 可控制 \($0.canControl)" } ?? "无")）",
                             category: RemoteLog.category)
            return
        }
        // 关帘幕不看开关：开关中途被关掉时，手机仍要能把帘幕撤掉。开帘幕才要求开关打开。
        if on, !canUnlockRemotely(channel: channel) {
            AppLogger.notice("远程桌面：帘幕请求没照办：没开「允许远程解锁」", category: RemoteLog.category)
            return
        }
        if on {
            if controller.enableCurtain(controllerName: peerName), let slot = desktops[channel] {
                let holderID = slot.curtainHolderID ?? UUID()
                slot.curtainHolderID = holderID
                server.registerCurtainHolder(holderID, unlocked: false)
            }
        } else {
            controller.setCurtain(false, controllerName: nil)
        }
        sendScreenState()
    }
}

/// 把镜像订阅者的积压搬上网：合并、加密、发送，全在连接队列上做。
///
/// 每次最多取 `maxOutputChunkBytes`，各通道轮流取；网络栈里在途的字节超过上限就停手，
/// 等 `onWritable` 再继续。停手期间积压留在订阅者那里，超过它的上限就会被换成快照。
nonisolated final class RemoteOutputPump: @unchecked Sendable {
    /// 发出了输出（连接队列上，最多 30 秒一次，防睡眠策略用）。在 `RemoteHostConnection.init` 里设一次，之后只读。
    var onOutputSent: (@Sendable () -> Void)?
    /// 只在 `link.queue` 上读写。
    private var lastOutputNote: DispatchTime?
    private let link: RemoteLink
    /// 只在 `link.queue` 上读写。
    private var subscribers: [(channel: UInt32, subscriber: any RemoteTerminalFeed)] = []
    private var cursor = 0

    init(link: RemoteLink) {
        self.link = link
    }

    func add(channel: UInt32, feed: any RemoteTerminalFeed) {
        link.queue.async {
            self.subscribers.append((channel, feed))
            // 订阅时生成的快照可能已经在等着了，而它的唤醒早于这里的登记。
            self.drainOnQueue()
        }
    }

    func remove(channel: UInt32) {
        link.queue.async {
            self.subscribers.removeAll { $0.channel == channel }
        }
    }

    func requestDrain() {
        link.queue.async { self.drainOnQueue() }
    }

    private func noteOutputSent() {
        let now = DispatchTime.now()
        if let lastOutputNote, now < lastOutputNote + 30 { return }
        lastOutputNote = now
        onOutputSent?()
    }

    func drainOnQueue() {
        dispatchPrecondition(condition: .onQueue(link.queue))
        guard !subscribers.isEmpty else { return }
        while link.canSendMore {
            var sentAny = false
            defer { if sentAny { noteOutputSent() } }
            for offset in 0..<subscribers.count {
                let index = (cursor + offset) % subscribers.count
                let (channel, subscriber) = subscribers[index]
                guard let chunk = subscriber.take(maxBytes: RemoteConstants.maxOutputChunkBytes) else { continue }
                switch chunk {
                case .output(let bytes):
                    link.sendOnQueue(RemoteMessage(.output, channel: channel, payload: bytes))
                case .snapshot(let piece, let isFirst, let isLast):
                    link.sendOnQueue(RemoteMessage(.terminalSnapshot, channel: channel,
                                                   payload: RemoteTerminalSnapshotPiece.encode(piece, isFirst: isFirst, isLast: isLast)))
                }
                sentAny = true
                cursor = (index + 1) % subscribers.count
                if !link.canSendMore { return }
            }
            if !sentAny { return }
        }
    }
}

/// 一条连接是从哪条路进来的。
enum RemoteConnectionOrigin {
    case localNetwork
    case customAddress
    /// 经信令打过招呼才进来的公网连接：`peerID` 是打招呼的那台设备。
    case internet(peerID: UUID, keys: RemoteHandshakeKeys, path: RemoteLinkPath)

    var isInternet: Bool {
        if case .localNetwork = self { return false }
        return true
    }

    var handshakeKeys: RemoteHandshakeKeys? {
        if case .internet(_, let keys, _) = self { return keys }
        return nil
    }

    var path: RemoteLinkPath {
        if case .customAddress = self { return .customAddress }
        if case .internet(_, _, let path) = self { return path }
        return .localNetwork
    }
}

/// 声音流号的计数器（加锁：连接在主线程上开新流，声音发送端在连接队列上换档）。
nonisolated final class RemoteAudioStreamNumbers: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt16 = 0

    func next() -> UInt16 {
        lock.lock(); defer { lock.unlock() }
        value &+= 1
        return value
    }
}
