import CoreVideo
import CryptoKit
import Foundation
@preconcurrency import Network
import Observation

/// 接入一个终端后，接收它的输出与关闭事件。回调在连接队列上直接触发，不经主线程。
nonisolated final class RemoteChannelSink: @unchecked Sendable {
    let onOutput: @Sendable (Data) -> Void
    /// 终端画面的整屏快照的一段（`terminalSnapshot`）。终端通道用；桌面通道不用。
    let onSnapshot: (@Sendable (_ piece: Data, _ isFirst: Bool, _ isLast: Bool) -> Void)?
    /// `sessionEnded` = Mac 明确结束了这个终端（关闭 / 断开 / 被别的设备接管）；
    /// false = 只是连接断了，可以重连再接入。
    let onClosed: @Sendable (_ reason: String, _ sessionEnded: Bool) -> Void
    /// 桌面通道的视频帧、光标与剪贴板（`desktopFrame` / `desktopCursor` / `desktopClipboard`）原样交给它，连同它来自的那条连接
    ///（接收端要在同一条连接上回确认，而这时开流的调用可能还没返回）。终端通道不用。
    let onMessage: (@Sendable (RemoteMessage, RemoteLink) -> Void)?
    /// 雷电 RDMA 零编码数据面收到的原始 `IOSurface` 像素帧：跳过硬解直接送入显示管线。
    let onRawFrame: (@Sendable (CVPixelBuffer, RemoteRDMAFrameMetadata) -> Void)?

    init(onOutput: @escaping @Sendable (Data) -> Void,
         onSnapshot: (@Sendable (_ piece: Data, _ isFirst: Bool, _ isLast: Bool) -> Void)? = nil,
         onClosed: @escaping @Sendable (_ reason: String, _ sessionEnded: Bool) -> Void,
         onMessage: (@Sendable (RemoteMessage, RemoteLink) -> Void)? = nil,
         onRawFrame: (@Sendable (CVPixelBuffer, RemoteRDMAFrameMetadata) -> Void)? = nil) {
        self.onOutput = onOutput
        self.onSnapshot = onSnapshot
        self.onClosed = onClosed
        self.onMessage = onMessage
        self.onRawFrame = onRawFrame
    }
}

/// 拨公网时交给 `RemoteMacClient.InternetDialer` 的东西。
nonisolated struct RemoteDialContext: Sendable {
    /// 还没用掉的邀请令牌：带着它打招呼，还不认识本机的被控端才肯回应（见 `RemoteInvitationSignal`）。
    var pairingToken: Data?
    /// 这次建连的时间线，拨号的每一步记进去。
    var trace: RemoteConnectTrace
}

/// 一次接入：往哪条连接、哪个通道发输入与尺寸。
nonisolated struct RemoteAttachment: Sendable {
    let link: RemoteLink
    let channel: UInt32
}

nonisolated enum RemoteAttachError: LocalizedError {
    /// Mac 拒绝接入（终端已关闭等），重试也没用。
    case rejected(String)
    /// 连不上 Mac（睡着了、Wi-Fi 断了、uTerm 正在重启），过一会儿可能就好了。
    case unreachable(String)

    var errorDescription: String? {
        switch self {
        case .rejected(let message), .unreachable(let message): return message
        }
    }
}

/// 通道表：连接队列上查（转发输出），主线程上增删。
///
/// 接入时先按会话 ID 登记接收方；收到 `attached` 的那一刻就在连接队列上把通道号绑上去。
/// 数据流里 `attached` 总在快照之前，在队列上同步绑定才不会丢掉第一帧。
nonisolated final class RemoteChannelTable: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [UUID: RemoteChannelSink] = [:]
    private var sinks: [UInt32: RemoteChannelSink] = [:]

    func expect(sessionID: UUID, sink: RemoteChannelSink) {
        lock.lock(); pending[sessionID] = sink; lock.unlock()
    }

    func bind(sessionID: UUID, channel: UInt32) {
        lock.lock(); defer { lock.unlock() }
        if let sink = pending.removeValue(forKey: sessionID) { sinks[channel] = sink }
    }

    func cancel(sessionID: UUID) {
        lock.lock(); pending.removeValue(forKey: sessionID); lock.unlock()
    }

    func sink(_ channel: UInt32) -> RemoteChannelSink? {
        lock.lock(); defer { lock.unlock() }
        return sinks[channel]
    }

    func remove(_ channel: UInt32) -> RemoteChannelSink? {
        lock.lock(); defer { lock.unlock() }
        return sinks.removeValue(forKey: channel)
    }

    func removeAll() -> [RemoteChannelSink] {
        lock.lock(); defer { lock.unlock() }
        let all = Array(sinks.values)
        sinks.removeAll()
        pending.removeAll()
        return all
    }
}

/// 手机这一侧与一台 Mac 的远控连接：握手、配对、会话列表、接入。同一台 Mac 的所有远控标签
/// 共用这一条连接（多路复用），断了由各个 `RemoteTerminalBackend` 发起重连。
@MainActor
@Observable
final class RemoteMacClient: Identifiable {
    enum State: Equatable {
        case idle
        case connecting
        /// 首次配对：等 Mac 上的人点「允许」。附带 6 位核对码，应与 Mac 上显示的一致。
        case awaitingApproval(String)
        case connected
        case failed(String)
    }

    nonisolated var id: String { macName }
    nonisolated let macName: String
    private(set) var state: State = .idle
    private(set) var sessions: [RemoteSessionInfo] = []
    /// 这条连接上最新收到的终端列表；还没收到（刚连上、断开了）时为 nil。那时 `sessions` 也是空的，
    /// 但不代表 Mac 上没有终端。
    private(set) var listedSessionIDs: [UUID]?
    /// 这条连接上最新收到的 Mac 的 Code 标签页（63 号消息）。nil = 还没收到：老 Mac 不发、刚连上、断开了。
    /// 那时设备照旧把每个会话开成终端标签页。新 Mac 先发它再发会话列表，收到列表时它已经在了。
    private(set) var codeTabs: [RemoteCodeTabInfo]?
    /// 这条连接上最新收到的 Mac 的控制台（66 号消息）。nil = 还没收到（老 Mac 不发、刚连上、断开了）。
    private(set) var consoles: [RemoteConsoleInfo]?
    /// Mac 上的人拒绝了配对（或没有确认）。再连只会再弹一次审批，自动重连到此为止。
    private(set) var pairingRefused = false
    /// 握手后才知道的 Mac 设备 ID（「忘记这台 Mac」要用）。
    private(set) var macDeviceID: UUID?
    /// 这条连接走的路，以及最近一次测到的往返时间（毫秒）。
    private(set) var path: RemoteLinkPath?
    private(set) var roundTripMillis: Int?
    /// 这台 Mac 报的可选能力（握手后才有；老版本 Mac 为空）。
    private(set) var macFeatures: [String] = []
    /// 正在连接时走到了哪一步（界面显示进度）。不在连接时为 nil。
    private(set) var connectStage: RemoteConnectStage?
    /// 上次失败时在什么网络、停在哪一步，如「蜂窝网络 · 经中继联系 Mac」。和 `state` 的失败原因分开放，
    /// 原因的文字保持稳定（测试与重试判断都按它）。
    private(set) var failureContext: String?
    /// 这次建连里自定义地址那条路为什么没走通（被 Mac 拒绝、连不上、超时）。之后改走别的路连上时界面据此提示一句
    ///（`routeNote`）；没试过自定义地址、或就是经它连上的，为 nil。
    private(set) var customAddressFailure: String?
    /// 失败后正在自动重试（`connectInteractively`）：界面不显示失败页，显示「正在重试」。
    private(set) var isAutoRetrying = false

    /// 一次建连（不含等 Mac 上的人审批配对）最多多久。超过就判失败、说明停在哪一步。测试里调短。
    @ObservationIgnored var connectDeadline: Duration = .seconds(25)
    /// 还有公网可走时，局域网这一步最多等多久。局域网通的时候 0.1 秒内就握完手了；
    /// 等久了的多半是 Bonjour 结果过时（刚关了 Wi-Fi）。
    @ObservationIgnored var localNetworkLimit: Duration = .seconds(3)
    /// 接入请求最多等 Mac 回多久。Mac 那头最坏要等终端接回（远控进程里 45 秒）、转给 App（15 秒）、钉尺寸（1 秒），
    /// 每段都有时限；这里只是兜底，正常不会触发。测试里调短。
    @ObservationIgnored var attachReplyTimeout: Duration = .seconds(75)
    /// 远程桌面开流请求最多等 Mac 回多久（按醒着的时间算，见 `RemoteAwakeClock`）。测试里调短。
    @ObservationIgnored var desktopReplyTimeout: Duration = .seconds(15)
    /// 用户打开时（`connectInteractively`）失败后自动再试几次、隔多久。
    nonisolated static let interactiveRetryDelays: [Duration] = [.milliseconds(500), .seconds(2)]

    /// Mac 认不认桌面消息。老版本 Mac 收到桌面消息会当作未知消息断开整条连接，所以发之前必须先看这个。
    var supportsDesktop: Bool { macFeatures.contains(RemoteFeature.desktop) }
    /// 远程桌面里能不能粘贴手机的图片 / 文字（老 Mac 收到 `desktopPaste` 会断开整条连接）。
    var supportsDesktopPaste: Bool { macFeatures.contains(RemoteFeature.desktopPaste) }
    var supportsDesktopPasteChunks: Bool { macFeatures.contains(RemoteFeature.desktopPasteChunks) }
    /// 远程桌面里能不能把文件（视频）贴过去（老 Mac 收到 `desktopPasteFile` 会断开整条连接）。
    var supportsDesktopPasteFiles: Bool { macFeatures.contains(RemoteFeature.desktopPasteFiles) }
    /// 只看一个窗口时那台 Mac 能不能把它保持在最前。
    var supportsDesktopWindowFront: Bool { macFeatures.contains(RemoteFeature.desktopWindowFront) }
    /// 只看一个窗口时那台 Mac 能不能不停流原地换尺寸。
    var supportsDesktopWindowRefit: Bool { macFeatures.contains(RemoteFeature.desktopWindowRefit) }
    /// 只看一个窗口时那台 Mac 认不认 `desktopWindowAction`（如切换远端窗口原生全屏）。
    var supportsDesktopWindowAction: Bool { macFeatures.contains(RemoteFeature.desktopWindowAction) }
    /// 那台 Mac 在只看一个窗口时能把输入直接投给窗口所在的进程（不动 Mac 上的指针）。
    var supportsDesktopWindowInput: Bool { macFeatures.contains(RemoteFeature.desktopWindowInput) }
    /// 那台 Mac 在锁屏单窗口直操时不憋首帧，主控端可直接显示窗口并交互、无需盖阻塞式解锁遮罩。
    var supportsLockedWindowDirect: Bool { macFeatures.contains(RemoteFeature.desktopLockedWindowDirect) }
    /// 那台 Mac 允许同一条连接上并发多路独立窗口流（单 Mac 多窗口投射）。
    var supportsDesktopMultiStream: Bool { macFeatures.contains(RemoteFeature.desktopMultiStream) }
    /// 那台 Mac 支持按需新建独立 2× HiDPI 虚拟扩展屏（即使已接物理显示器也能直投副屏）。
    var supportsDesktopVirtualDisplay: Bool { macFeatures.contains(RemoteFeature.desktopVirtualDisplay) }
    var supportsDesktopWindowMenu: Bool { macFeatures.contains(RemoteFeature.desktopWindowMenu) }
    /// 那台 Mac 声明支持雷电 RDMA 零编码原始像素数据面（`rdma-raw-v1`）。
    var supportsRDMARaw: Bool { macFeatures.contains(RemoteFeature.rdmaRaw) }
    /// 雷电 RDMA 激活状态或协商速率变更时通知目录刷新列表行。
    @ObservationIgnored var onRDMAStateChange: (@MainActor (_ active: Bool, _ linkGbps: Int?) -> Void)?
    /// 本条连接是否已连通雷电 RDMA 零编码数据面。
    private(set) var isRDMAActive = false
    /// 雷电 RDMA 数据面协商速率（Gbps），未激活时为 nil。
    private(set) var rdmaLinkGbps: Int?
    /// 雷电 RDMA QP0 实测真实往返延迟（微秒），未走 RDMA 或尚未测出时为 nil。
    private(set) var rdmaRoundTripMicros: Int?
    #if os(macOS)
    /// 雷电 RDMA 零编码 XPC 桥接（默认接本机 `uTermShellAgent.xpc`，测试可替换成假件）。
    @ObservationIgnored var rdmaBridge: (any LocalRDMABridgeClient)? = LocalShellService.shared.client
    @ObservationIgnored private nonisolated let rdmaReceiverLock = NSLock()
    @ObservationIgnored private nonisolated(unsafe) var rdmaReceiver: RemoteRDMAReceiverChannel?
    @ObservationIgnored private var rdmaBulkWaiters: [UUID: CheckedContinuation<RemoteRDMABulkReply, Error>] = [:]
    #endif
    /// 当前连接脚下所走的本机网卡名（如 `bridge0`、`en0`、`lo0`），未连上或未知时为 nil。
    private(set) var activeInterfaceName: String?
    /// 当前占用共享 UDP/P2P 视频数据报通道的桌面会话令牌：数据报通道目前按单路设计，并发第二路走可靠通道避免互踩。
    @ObservationIgnored private var videoDatagramOwner: UUID?

    func claimVideoDatagram(owner: UUID) -> Bool {
        if videoDatagramOwner == nil || videoDatagramOwner == owner {
            videoDatagramOwner = owner
            return true
        }
        return false
    }

    func releaseVideoDatagram(owner: UUID) {
        if videoDatagramOwner == owner {
            videoDatagramOwner = nil
        }
    }
    /// Mac 支持远程解锁 / 帘幕（会发 `desktopScreenState`、认得 `desktopUnlock`）。
    var supportsUnlock: Bool { macFeatures.contains(RemoteFeature.desktopUnlock) }
    /// Mac 会报屏上的系统验证框、认得 `desktopAuthPrompt`（老 Mac 收到会断开整条连接）。
    var supportsAuthPrompt: Bool { macFeatures.contains(RemoteFeature.desktopAuthPrompt) }
    /// Mac 认得 `desktopPause`：手机退到后台时能让它停止推流（老 Mac 收到会断开整条连接）。
    var supportsDesktopPause: Bool { macFeatures.contains(RemoteFeature.desktopPause) }
    /// Mac 支持融合模式窗口拓扑实时推送（`desktop-window-topology`）。
    var supportsWindowTopology: Bool { macFeatures.contains(RemoteFeature.desktopWindowTopology) }
    /// 融合模式主控中心挂接的窗口拓扑回调与断连回调。
    @ObservationIgnored var onWindowTopologyUpdate: (@MainActor (RemoteDesktopWindowTopologyUpdate) -> Void)?
    @ObservationIgnored var onLinkClosed: (@MainActor () -> Void)?
    @ObservationIgnored private var wantsWindowTopology = false

    func setWindowTopologySubscribed(_ enabled: Bool) {
        wantsWindowTopology = enabled
        guard state == .connected, let link, supportsWindowTopology else { return }
        link.send(RemoteMessage(.desktopWindowTopologySubscribe,
                                payload: RemoteJSON.encode(RemoteDesktopWindowTopologySubscribe(enabled: enabled))))
    }
    /// Mac 能把声音传过来（认得 `desktopAudio`）。
    var supportsDesktopAudio: Bool { macFeatures.contains(RemoteFeature.desktopAudio) }
    var supportsDesktopAudioLossless: Bool { macFeatures.contains(RemoteFeature.desktopAudioLossless) }
    /// Mac 会推终端里程序的状态（`programStatus`）。老 Mac 不推，标签只显示连接状态。
    var supportsProgramStatus: Bool { macFeatures.contains(RemoteFeature.programStatus) }
    /// Mac 会报它的 Code 标签页（`codeTabs`）。
    var supportsCodeTabs: Bool { macFeatures.contains(RemoteFeature.codeTabs) }

    /// 设备上开成 Code 标签页的那一个里面跑着的会话（`Array.mirrored`；认不出工具的不算，它们照旧开成终端标签页）。
    /// 还没收到 Mac 的 Code 标签页时为空。
    var codeRunSessionIDs: Set<UUID> { codeRunSessionIDs(serverIDs: [RemoteConstants.localShellServerID]) }

    /// 这几台主机（`RemoteCodeTabInfo.serverID`）开成 Code 标签页的那一个（每台一个，`mirroredPerHost`）里面跑着的会话。
    func codeRunSessionIDs(serverIDs: Set<UUID>) -> Set<UUID> {
        let tabs = (codeTabs ?? []).mirroredPerHost.filter { serverIDs.contains($0.serverID) }
        return Set(tabs.flatMap { $0.runs.filter { AgentHistoryTool(rawValue: $0.tool) != nil }.map(\.session) })
    }

    /// Mac 会报它的控制台、认得设备对控制台的请求（`consoles`）。
    var supportsConsoles: Bool { macFeatures.contains(RemoteFeature.consoles) }

    /// 对 Mac 上的一个控制台做一件事（`RemoteConsoleRequest`），返回 Mac 的回复。Mac 做不成抛 `RemoteAttachError.rejected`
    ///（带给人看的原因），连不上抛连接失败，老 Mac 不认抛 `.rejected`。
    func performConsoleRequest(_ request: RemoteConsoleRequest) async throws -> RemoteConsoleReply {
        await connect()
        guard state == .connected, let link else { throw connectionFailure }
        guard supportsConsoles else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持远程控制台。请先更新。"))
        }
        let reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RemoteConsoleReply, Error>) in
            consoleWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.consoleRequest, payload: RemoteJSON.encode(request)))
        }
        if let error = reply.error { throw RemoteAttachError.rejected(error) }
        return reply
    }

    /// 收到 Mac 的控制台列表。一样的不写。
    func receiveConsoles(_ update: RemoteConsolesUpdate) {
        guard consoles != update.consoles else { return }
        consoles = update.consoles
        Self.consolesChanged?(self)
    }

    #if DEBUG
    /// 测试：不握手，当作 Mac 声明了这些能力（挂界面的用例用，真链路走 `RemoteConsoleTests`）。
    func adoptFeaturesForTesting(_ features: [String]) { macFeatures = features }
    #endif

    /// 任何一台 Mac 推来的控制台列表变了（iOS 据此发本地通知，`MobileConsoleNotifier`）。没人接为 nil。
    static var consolesChanged: (@MainActor (RemoteMacClient) -> Void)?

    /// 收到 Mac 对控制台请求的回复（测试直接调）。不是在等的那一次就丢掉。
    func receiveConsoleReply(_ reply: RemoteConsoleReply) {
        consoleWaiters.removeValue(forKey: reply.requestID)?.resume(returning: reply)
    }

    /// Mac 也报 SSH 主机的 Code 标签页、能在它们里面做事（`code-tab-hosts`）。
    var supportsCodeTabHosts: Bool { macFeatures.contains(RemoteFeature.codeTabHosts) }

    /// Mac 能在它的 Code 标签页里继续、新开、重新开始会话，能把会话移到新标签页（`codeTabAction`）。
    var supportsCodeTabActions: Bool { macFeatures.contains(RemoteFeature.codeTabActions) }

    /// 请 Mac 在它的 Code 标签页里做一件事（`RemoteCodeTabAction`），返回做完之后的那个会话 id（见
    /// `RemoteCodeTabActionResult.session`）。Mac 做不成抛 `RemoteAttachError.rejected`（带给人看的原因），连不上抛
    /// 连接失败，老 Mac 不认抛 `.rejected`。这个会话随后出现在 Mac 推来的 Code 标签页（63）里，不一定比回复先到。
    func performCodeTabAction(_ action: RemoteCodeTabAction) async throws -> UUID {
        await connect()
        guard state == .connected, let link else { throw connectionFailure }
        guard supportsCodeTabActions else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持在 Code 标签页中开会话。请先更新。"))
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UUID, Error>) in
            codeTabActionWaiters[action.requestID] = continuation
            link.send(RemoteMessage(.codeTabAction, payload: RemoteJSON.encode(action)))
        }
    }

    /// 收到 Mac 对 `codeTabAction` 的回复（测试直接调）。不是在等的那一次就丢掉。
    func receiveCodeTabActionResult(_ result: RemoteCodeTabActionResult) {
        guard let waiter = codeTabActionWaiters.removeValue(forKey: result.requestID) else { return }
        if let session = result.session {
            waiter.resume(returning: session)
        } else {
            waiter.resume(throwing: RemoteAttachError.rejected(result.error ?? String(localized: "Mac 上的 Code 标签页没能完成这个操作")))
        }
    }

    /// 收到 Mac 的 Code 标签页。一样的不写（标题变化时每秒都可能来一次，不让跟随逻辑白跑）。
    func receiveCodeTabs(_ update: RemoteCodeTabsUpdate) {
        if codeTabs != update.tabs { codeTabs = update.tabs }
    }
    /// 各会话的程序状态。要在单枚标签自己的 body 里读（同 `TerminalSession.programStatus`）。
    private(set) var programStatusBook = RemoteProgramStatusBook()

    /// 标签上显示的程序状态：`idle` 与在这台设备上看过的结果不显示。
    func programStatus(for sessionID: UUID) -> ProgramStatusRecord? {
        programStatusBook.display(for: sessionID)
    }

    /// 含 `idle`：那个终端的前台是在报告状态的程序（Agent），不是 shell。
    func programReport(for sessionID: UUID) -> ProgramStatusRecord? {
        programStatusBook.report(for: sessionID)
    }

    /// 用户在这台设备上看过了这个终端的结果。
    func acknowledgeProgramStatus(for sessionID: UUID) {
        programStatusBook.acknowledge(sessionID)
    }

    /// 问「用户此刻正看着这个终端吗」的入口，由显示它的标签登记（nil = 撤掉）。状态到达时问一次：
    /// 正看着，结果一到就算看过（同本机终端在收到报告那一刻按 `isLooking` 处理）。没看着的结果留到
    /// 标签再被看见时由它调 `acknowledgeProgramStatus`。
    func setProgramStatusLooker(_ sessionID: UUID, _ isLooking: (@MainActor () -> Bool)?) {
        programStatusLookers[sessionID] = isLooking
    }

    func receiveProgramStatus(_ update: RemoteProgramStatusUpdate) {
        programStatusBook.apply(update)
        for entry in update.entries where programStatusLookers[entry.sessionID]?() == true {
            programStatusBook.acknowledge(entry.sessionID)
        }
    }

    @ObservationIgnored private var programStatusLookers: [UUID: @MainActor () -> Bool] = [:]

    /// 局域网里能找到它时的地址；nil = 此刻局域网里没有。
    @ObservationIgnored private var endpoint: NWEndpoint?
    @ObservationIgnored private var customEndpoint: NWEndpoint?
    /// 跨公网连它的办法（配了中继、知道它的公钥才有）。
    typealias InternetDialer = @Sendable (_ context: RemoteDialContext) async throws -> RemoteDialedPath
    @ObservationIgnored private var internetDialer: InternetDialer?
    /// 先试局域网时顺手把公网那路的准备做了（连上中继的控制连接）：局域网不通再走公网时少等几个往返。
    @ObservationIgnored var prewarmInternet: (@Sendable () -> Void)?
    /// Mac 发来的中继配置交给谁存。
    @ObservationIgnored var onRelayConfig: (@MainActor (RemoteRelayConfig) -> Void)?
    /// 这次连接让本机新记住了这台 Mac（局域网审批通过、或第一次连邀请里的 Mac）：目录据此把它挪进「已配对」。
    @ObservationIgnored var onPaired: (@MainActor () -> Void)?
    @ObservationIgnored private let identity: RemoteIdentityStore
    /// 要连的是哪台 Mac（设备 ID + 长期公钥，来自本机配对记录或邀请）。握手出来对不上就拒绝。nil = 还没配对
    /// （局域网里发现的新 Mac、调试直连），按「认识就核对、不认识就等 Mac 审批」处理。
    @ObservationIgnored private var expectedPeer: RemotePeer?
    /// 扫码拿到的一次性令牌：下一次握手带上凭据，Mac 核对通过就直接信任这台手机。配上后清掉。
    @ObservationIgnored var pairingToken: Data?
    @ObservationIgnored private let table = RemoteChannelTable()
    @ObservationIgnored private var link: RemoteLink?
    /// 当前连接启用了链路排队（`link-flow`）。诊断和测试用。
    var usesLinkFlow: Bool {
        guard let link else { return false }
        return link.queue.sync { link.usesLinkFlow }
    }
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var outcomeWaiter: CheckedContinuation<Void, Never>?
    /// 按会话 ID 等接入结果；`token` 认出是哪一次接入（超时只作废自己那一次）。
    @ObservationIgnored private var attachWaiters: [UUID: (token: UUID, continuation: CheckedContinuation<UInt32, Error>)] = [:]
    /// 接入的先后：正看着的标签先发，没人看的排队（`RemoteAttachScheduler`）。排着队的按 token 等放行。
    @ObservationIgnored private var attachScheduler = RemoteAttachScheduler()
    @ObservationIgnored private var queuedAttachSends: [UUID: CheckedContinuation<Void, Error>] = [:]
    /// 这条连接上接入的耗时（落盘日志，`RemoteAttachTally`）。
    @ObservationIgnored private var attachTally = RemoteAttachTally()
    @ObservationIgnored private var desktopWaiters: [UUID: CheckedContinuation<(UInt32, RemoteDesktopInfo), Error>] = [:]
    @ObservationIgnored private var localShellWaiters: [UUID: CheckedContinuation<UUID, Error>] = [:]
    @ObservationIgnored private var codeTabActionWaiters: [UUID: CheckedContinuation<UUID, Error>] = [:]
    @ObservationIgnored private var consoleWaiters: [UUID: CheckedContinuation<RemoteConsoleReply, Error>] = [:]
    @ObservationIgnored private var workspaceWaiters: [UUID: CheckedContinuation<RemoteLocalWorkspaces?, Never>] = [:]
    @ObservationIgnored private var imageWaiters: [UUID: CheckedContinuation<RemoteTerminalImageResult, Error>] = [:]
    @ObservationIgnored private var vouchWaiters: [UUID: CheckedContinuation<RemoteVouchResult, Error>] = [:]
    @ObservationIgnored private var windowListWaiters: [UUID: CheckedContinuation<RemoteDesktopWindowList, Error>] = [:]
    @ObservationIgnored private var appListWaiters: [UUID: CheckedContinuation<RemoteDesktopAppList, Error>] = [:]
    @ObservationIgnored private var appLaunchWaiters: [UUID: CheckedContinuation<RemoteDesktopAppLaunchResult, Error>] = [:]
    @ObservationIgnored private var revokeWaiters: [UUID: CheckedContinuation<RemoteSiblingRevokeResult, Error>] = [:]
    /// 程序的屏幕会话（computer use）：等开好的、等回复的，和此刻开着的会话通道。
    @ObservationIgnored private var computerUseOpenWaiters: [UUID: CheckedContinuation<(UInt32, RemoteComputerUseInfo), Error>] = [:]
    @ObservationIgnored private var computerUseWaiters: [UUID: (channel: UInt32, continuation: CheckedContinuation<(RemoteComputerUseReply, Data?), Error>)] = [:]
    @ObservationIgnored private var computerUseChannels: Set<UInt32> = []
    /// 一个屏幕会话结束了（Mac 发来 73，或连接断了）：通道与原因。命令行的屏幕授权层据此收尾。
    @ObservationIgnored var onComputerUseClosed: (@MainActor (UInt32, RemoteComputerUseClose.Reason) -> Void)?
    /// 等文件应答的请求。应答在连接队列上直接交付，不经主线程（传文件时一秒几十条）。
    @ObservationIgnored nonisolated let fileWaiters = RemoteFileWaiters()
    /// 被控的 Mac 反过来读写本机文件时的门禁与执行。nil = 本机不提供文件（手机；握手时也不声明 `file-sharing`）。
    /// 要在连接之前设好。
    @ObservationIgnored var fileSharing: RemoteFileSharingAccess?
    /// 握手里报的本机身份。nil = 真实的设备 ID 与电脑名；测试里一个进程要扮几台设备时才设。
    @ObservationIgnored var localDeviceOverride: (id: UUID, name: String)?
    /// 这条连接要不要用雷电 RDMA。网络诊断之类的临时连接设成 false（连接之前设）：握手里不声明 `rdma-raw-v1`，
    /// 被控端就不会把它算进去——Mac 上只有一路 RDMA，同一台设备的新连接会接手，临时连接一连上就会把正式连接的
    /// RDMA 接走、打断正在传的文件。
    @ObservationIgnored var participatesInRDMA = true
    @ObservationIgnored private var peer: RemoteHello?
    @ObservationIgnored private let heartbeat: RemoteHeartbeat
    /// 各个标签与桌面流的退避等待都挂在这里，网络恢复、回到前台时一起叫醒。
    nonisolated let retryGate = RemoteRetryGate()

    /// - Parameters:
    ///   - macName: 显示用（Bonjour 服务名，即 Mac 的电脑名）。
    ///   - endpoint: Bonjour 发现的服务端点；测试里直接给 127.0.0.1 的端口。
    init(macName: String, endpoint: NWEndpoint, identity: RemoteIdentityStore, expectedPeer: RemotePeer? = nil,
         heartbeat: RemoteHeartbeat = .standard) {
        self.macName = macName
        self.endpoint = endpoint
        // 主控端只往「本机控制的主机」那张表里记。记进被控端那张，这台 Mac 就能反过来免审批控制本机。
        precondition(identity.role == .hosts, "主控端必须用 hosts 方向的信任表")
        self.identity = identity
        self.expectedPeer = expectedPeer
        self.heartbeat = heartbeat
    }

    /// 网络变了。没网：现在的连接肯定不行了，马上断开。有网：现在的连接可能已经走不通（换了 Wi-Fi），
    /// 问一声；正在退避等待重连的，马上再试一次。
    func networkChanged(isSatisfied: Bool) {
        guard isSatisfied else {
            if link != nil { AppLogger.notice("远控：没网了，断开与 \(self.macName) 的连接", category: RemoteLog.category) }
            link?.close(RemoteProtocolError.closed)
            return
        }
        // 网络路径变了（插拔网线、雷电桥起落、换 Wi-Fi）：上次有线试连失败的冷却作废，下次照样先试有线。
        wiredFailedAt = nil
        link?.probe(replyLimit: heartbeat.probeReplyLimit)
        retryGate.kick()
    }

    /// 同上，带着变化后的网卡：连接走的网卡已经不在了（关了 Wi-Fi 改走蜂窝），不用等探测超时，直接断开重连。
    func networkChanged(_ snapshot: RemoteNetworkSnapshot) {
        currentTrace?.event(String(localized: "网络变化：\(snapshot.label)（\(snapshot.interfaces.joined(separator: ","))）"))
        if snapshot.isSatisfied, let link, let name = link.interfaceName, !snapshot.interfaces.contains(name) {
            AppLogger.notice("远控连接走的网卡 \(name) 没了，断开重连", category: RemoteLog.category)
            link.close(RemoteProtocolError.closed)
            retryGate.kick()
            return
        }
        networkChanged(isSatisfied: snapshot.isSatisfied)
    }

    /// App 回到前台：挂起期间连接可能已经死了，问一声（挂起久到 Mac 一定断开了就直接重连）；
    /// 正在退避等待重连的，马上再试一次。
    func returnedToForeground() {
        link?.checkAfterResume(probeReplyLimit: heartbeat.probeReplyLimit, droppedAfter: heartbeat.resumeDropLimit)
        retryGate.kick()
    }

    func updateEndpoint(_ endpoint: NWEndpoint) {
        self.endpoint = endpoint
    }

    /// 更新能走的路。已经连着的不受影响，下次连接或重连时按新的走。
    ///
    /// 多出一条路（局域网又找到了它、刚配好中继）是 Mac 可能连得上了的迹象：正在退避的标签马上重试。
    /// 没人看的标签在 Mac 长时间离线后最长一分钟才试一次（`RemoteReconnectPolicy`），靠这里不让 Mac 回来时干等。
    /// 本机有线 / 雷电桥（`.wiredEthernet`）上也能看到这台 Mac 时优先试有线，避免 macOS 网络服务顺序把雷电直连导回 Wi-Fi。
    @ObservationIgnored private var preferWiredLocalNetwork = false
    /// 有线优先试连的时限：雷电桥 / 以太网通常数毫秒完成握手，超时或不可达时立刻回退到系统默认局域网选路。
    @ObservationIgnored var wiredLocalNetworkLimit: Duration = .milliseconds(800)
    /// 有线试连失败后多久内不再先试有线：Bonjour 在有线接口上看得到、实际却连不通时（雷电桥只有链路本地地址、
    /// 对面防火墙），不让之后每次建连、重连都白等 `wiredLocalNetworkLimit`。网络路径变化或有线重新出现时清掉。
    @ObservationIgnored var wiredRetryCooldown: Duration = .seconds(60)
    /// 上次有线试连（网络原因）失败的时刻；nil = 没失败过或已清掉。
    @ObservationIgnored private var wiredFailedAt: ContinuousClock.Instant?
    /// 局域网传输工厂：默认建 `NWConnection`，测试里注入以核对有线优先与回退顺序。
    @ObservationIgnored var localTransportFactory: (@Sendable (NWEndpoint, NWInterface.InterfaceType?) -> any RemoteTransport)?

    func updateRoutes(endpoint: NWEndpoint?, customEndpoint: NWEndpoint? = nil,
                      preferWiredLocalNetwork: Bool = false, internetDialer: InternetDialer?) {
        let gainedCustom = customEndpoint != nil && self.customEndpoint != customEndpoint
        self.customEndpoint = customEndpoint
        let gainedRoute = (self.endpoint == nil && endpoint != nil) || (self.internetDialer == nil && internetDialer != nil)
        self.endpoint = endpoint
        // 有线接口上重新看到这台 Mac（之前没看到）：算一次路径变化，冷却作废。
        if preferWiredLocalNetwork, !self.preferWiredLocalNetwork { wiredFailedAt = nil }
        self.preferWiredLocalNetwork = preferWiredLocalNetwork
        self.internetDialer = internetDialer
        if gainedRoute || gainedCustom { retryGate.kick() }
        returnToLocalNetworkIfPossible()
    }

    // MARK: - 回到局域网

    /// 局域网里又看到这台 Mac 之后，先等多久再动（Wi-Fi 刚连上时 Bonjour 先到、路还没通）。
    @ObservationIgnored var localReturnSettle: Duration = .seconds(1)
    /// 试不通、正在传东西、或切过去又掉回公网时，隔多久再试；每次翻倍，封顶 `localReturnMaxDelay`。
    @ObservationIgnored var localReturnRetry: Duration = .seconds(5)
    nonisolated static let localReturnMaxDelay: Duration = .seconds(300)
    @ObservationIgnored private var localReturnTask: Task<Void, Never>?
    /// 上次为了回局域网主动断开的时刻与当时的间隔：很快又落回公网（局域网握手不成），下次等更久，不来回跳。
    @ObservationIgnored private var localReturnBackoff: Duration?

    private var canReturnToLocalNetwork: Bool {
        state == .connected && path?.isInternet == true && endpoint != nil
    }

    /// 连着公网（中继、打洞、自定义地址）而局域网里找得到这台 Mac：探通了就断开重连，重连先走局域网。
    ///
    /// 不这么做的话，外出时建的中继连接回到家里还一直用着：2026-12-17 真机，手机从 4G 切回 Wi-Fi 后重新打开桌面，
    /// 仍绕公网，1 Mbps、往返 500 ms 以上。
    private func returnToLocalNetworkIfPossible() {
        guard localReturnTask == nil, canReturnToLocalNetwork else { return }
        localReturnTask = Task { [weak self] in
            await self?.returnToLocalNetwork()
            self?.localReturnTask = nil
        }
    }

    private func returnToLocalNetwork() async {
        var delay = localReturnBackoff ?? localReturnSettle
        while true {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, canReturnToLocalNetwork, let endpoint, let current = link else { return }
            // 传文件、跑命令、AI 操作屏幕时不断：它们不会自己接回去。
            let isIdle = fileWaiters.isIdle && computerUseWaiters.isEmpty
            if isIdle, await reaches(endpoint), link === current, canReturnToLocalNetwork,
               fileWaiters.isIdle, computerUseWaiters.isEmpty {
                localReturnBackoff = min(max(delay, localReturnRetry) * 4, Self.localReturnMaxDelay)
                AppLogger.notice("远控：局域网里又找到了 \(self.macName)，从\(self.path?.label ?? "公网")换回局域网", category: RemoteLog.category)
                current.close()
                return
            }
            delay = min(max(delay, localReturnRetry / 2) * 2, Self.localReturnMaxDelay)
        }
    }

    /// 局域网那个地址此刻真连得上（只建 TCP，不握手）。
    private func reaches(_ endpoint: NWEndpoint) async -> Bool {
        let transport = localTransportFactory?(endpoint, nil)
            ?? RemoteNWTransport(connection: NWConnection(to: endpoint, using: RemoteLink.parameters()))
        defer { transport.cancel() }
        let (events, continuation) = AsyncStream.makeStream(of: Bool.self)
        transport.start(queue: DispatchQueue(label: "com.uozi.uTerm.remote.local-probe")) { event in
            switch event {
            case .ready: continuation.yield(true)
            case .waiting, .failed, .cancelled: continuation.yield(false)
            }
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(1))
            continuation.yield(false)
        }
        defer { timeout.cancel() }
        for await reached in events { return reached }
        return false
    }

    /// 中继上一次报的这台 Mac 在不在线（只有界面在显示在线状态时才会去问，见 `RemoteMacDirectory`）。
    @ObservationIgnored private var seenOnRelay = false

    /// 中继报的在线情况。从不在变成在：Mac 醒了或刚打开公网接入，正在退避的标签马上重试。
    /// 只用作叫醒的信号，不拿它拦建连：这份结果可能是十几秒前的，Mac 不在时建连自己会很快失败。
    func relayPresenceChanged(_ isOnRelay: Bool) {
        let cameOnline = isOnRelay && !seenOnRelay
        seenOnRelay = isOnRelay
        if cameOnline { retryGate.kick() }
    }

    /// 连接断了、可以不打扰任何人地自动连回去。
    var canAutoReconnect: Bool {
        switch state {
        case .idle: return true
        case .failed: return !pairingRefused && !failureIsPermanent
        case .connecting, .awaitingApproval, .connected: return false
        }
    }

    // MARK: - 连接与配对

    /// 确保已连上并通过配对。首次配对时会一直等到 Mac 上的人作出决定（或超时）。
    func connect() async {
        if state == .connected { return }
        if connectTask == nil {
            connectTask = Task { await runConnect() }
        }
        await connectTask?.value
    }

    /// 用户主动打开时（Mac 详情、远程桌面）：网络问题导致的失败自动再试两次，期间界面显示「正在重试」，
    /// 不让人对着失败页自己反复点。永久性失败（拒绝配对、身份变了）不重试。
    func connectInteractively() async {
        var delays = Self.interactiveRetryDelays[...]
        while true {
            await connect()
            guard isFailed, canAutoReconnect, let delay = delays.popFirst(), !Task.isCancelled else { break }
            isAutoRetrying = true
            AppLogger.notice("连接 \(self.macName) 失败，\(Self.secondsText(delay)) 后自动重试", category: RemoteLog.category)
            _ = await retryGate.wait(delay)
            guard !Task.isCancelled, isFailed else { break }
        }
        isAutoRetrying = false
    }

    nonisolated private static func secondsText(_ duration: Duration) -> String {
        String(format: "%.1f s", Double(RemoteConnectTrace.millis(duration)) / 1000)
    }

    /// 正在进行的这次建连（网络变化等事件记进去）。
    @ObservationIgnored private var currentTrace: RemoteConnectTrace?
    @ObservationIgnored private var connectAttempts = 0
    /// 这次建连的握手完成了没有（局域网时限只管握手之前）。
    @ObservationIgnored private var handshakeDone = false

    private func runConnect() async {
        defer { connectTask = nil }
        state = .connecting
        failureContext = nil
        customAddressFailure = nil
        connectAttempts = isAutoRetrying ? connectAttempts + 1 : 1
        let trace = RemoteConnectTrace(kind: .connect, macName: macName, attempt: connectAttempts) { [weak self] stage in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.stageChanged(stage) } }
        }
        currentTrace = trace
        let network = await RemoteNetworkLabel.current()
        trace.setNetwork(network)
        let deadline = ContinuousClock.now + connectDeadline
        let watchdog = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.connectDeadlinePassed(trace)
        }
        defer {
            watchdog.cancel()
            finishTrace(trace, network: network)
        }
        // Bonjour（有线 / 雷电优先，再退默认局域网）→ 自定义地址 → 打洞 / 中继。只有网络失败才换路，身份不符立即停止。
        if endpoint != nil, internetDialer != nil { prewarmInternet?() }
        for route in [RemoteLinkPath.localNetwork, .customAddress] {
            let local = route == .localNetwork
            guard let target = local ? endpoint : customEndpoint else { continue }
            guard local || expectedPeer != nil else { continue }
            let wiredCoolingDown = wiredFailedAt.map { ContinuousClock.now - $0 < wiredRetryCooldown } ?? false
            let interfaceAttempts: [NWInterface.InterfaceType?] =
                (local && preferWiredLocalNetwork && !wiredCoolingDown) ? [.wiredEthernet, nil] : [nil]
            for requiredInterface in interfaceAttempts {
                let hasMoreLocal = requiredInterface != nil
                let hasFallback = hasMoreLocal || internetDialer != nil || (local && customEndpoint != nil)
                let transport = localTransportFactory?(target, requiredInterface)
                    ?? RemoteNWTransport(connection: NWConnection(
                        to: target, using: RemoteLink.parameters(requiredInterfaceType: requiredInterface)))
                let dialed = RemoteDialedPath(transport: transport, handshakeKeys: nil, path: route)
                let limit: Duration = requiredInterface != nil
                    ? wiredLocalNetworkLimit
                    : (local ? localNetworkLimit : Duration.seconds(6))
                await attempt(dialed, trace: trace, establishLimit: hasFallback ? limit : nil)
                if requiredInterface != nil {
                    wiredFailedAt = isFailed && !failureIsPermanent ? .now : nil
                }
                if !local, case .failed(let message) = state { customAddressFailure = message }
                guard isFailed, !failureIsPermanent, !deadlinePassed(trace) else { return }
                guard hasMoreLocal || internetDialer != nil || (local && customEndpoint != nil) else { return }
                state = .connecting
            }
        }
        guard let internetDialer else {
            state = .failed(String(localized: "Mac 不在线"))
            return
        }
        let context = RemoteDialContext(pairingToken: pairingToken, trace: trace)
        do {
            let remaining = deadline - ContinuousClock.now
            let dialed = try await RemoteDeadline.run(remaining, timeoutError: RemoteProtocolError.timeout,
                                                      discard: { $0.transport.cancel() }) {
                try await internetDialer(context)
            }
            await attempt(dialed, trace: trace, establishLimit: nil)
        } catch {
            if case RemoteProtocolError.timeout = error, ContinuousClock.now >= deadline {
                connectDeadlinePassed(trace)
            }
            if deadlinePassed(trace) { return }
            failureIsPermanent = (error as? RemoteProtocolError)?.isPermanent ?? false
            state = .failed(error.localizedDescription)
        }
    }

    private func stageChanged(_ stage: RemoteConnectStage) {
        guard state == .connecting else { return }
        connectStage = stage
    }

    /// 总时限到了，还没连上也不在等人审批：判失败，说明停在哪一步。
    @ObservationIgnored private var expiredTraceID: String?

    private func deadlinePassed(_ trace: RemoteConnectTrace) -> Bool { expiredTraceID == trace.id }

    private func connectDeadlinePassed(_ trace: RemoteConnectTrace) {
        guard currentTrace === trace, state == .connecting else { return }
        expiredTraceID = trace.id
        let stage = connectStage?.label ?? "?"
        trace.event(String(localized: "总时限 \(Self.secondsText(connectDeadline)) 到了，停在「\(stage)」"))
        failureIsPermanent = false
        state = .failed(String(localized: "连接超时（停在「\(stage)」）"))
        link?.close(RemoteProtocolError.timeout)
        link = nil
        resumeOutcome()
    }

    private func finishTrace(_ trace: RemoteConnectTrace, network: String) {
        defer {
            if currentTrace === trace { currentTrace = nil }
            connectStage = nil
        }
        switch state {
        case .connected:
            trace.finish(ok: true, outcome: path?.label ?? "")
        case .awaitingApproval:
            trace.finish(ok: true, outcome: String(localized: "等 Mac 上确认配对"))
        case .failed(let message):
            failureContext = connectStage.map { String(localized: "\(network)，停在「\($0.label)」") } ?? network
            trace.finish(ok: false, outcome: message)
        case .idle, .connecting:
            trace.finish(ok: false, outcome: String(localized: "已取消"))
        }
    }

    private func attempt(_ dialed: RemoteDialedPath, trace: RemoteConnectTrace, establishLimit: Duration?) async {
        let link = RemoteLink(transport: dialed.transport)
        // 上一条连接没经 `linkClosed` 收尾（建连途中被换掉）时，排在它上面的接入别挂着。
        dropQueuedAttaches()
        _ = attachTally.reset()
        self.link = link
        path = dialed.path
        roundTripMillis = nil
        handshakeDone = false
        let stage: RemoteConnectStage = switch dialed.path {
        case .localNetwork: .localNetwork
        case .customAddress: .direct
        case .direct, .relay: .handshake
        }
        let stepIndex = trace.begin(stage, detail: dialed.path == .localNetwork ? nil : dialed.path.label)
        var stepOpen = true
        func endStep(ok: Bool, detail: String? = nil) {
            guard stepOpen else { return }
            stepOpen = false
            trace.end(stepIndex, ok: ok, detail: detail ?? (ok ? link.interfaceName : nil))
        }
        if let establishLimit {
            Task { [weak self, weak link] in
                try? await Task.sleep(for: establishLimit)
                guard let self, let link, self.link === link else { return }
                // 自定义直连没有人工审批，等对端确认身份也计入时限，给中继回退留时间。
                guard self.path == .customAddress ? self.state == .connecting : !self.handshakeDone else { return }
                link.close(RemoteProtocolError.timeout)
            }
        }
        let table = self.table
        link.setHandlers(
            onMessage: { [weak self, weak link] message in
                guard let link else { return }
                // 读数：配对结果到了链路（还没回主线程）。和「等待配对结果」这一步的结束对照，看是路上慢还是主线程慢。
                if message.kind == .pairing { trace.event(String(localized: "配对结果到了链路")) }
                Self.route(message, link: link, table: table, client: self)
            },
            onClose: { [weak self] error in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.linkClosed(link, error: error) } }
            }
        )
        do {
            let staticKey = try identity.localIdentity()
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            let phoneKey = staticKey.publicKey.rawRepresentation
            var proof: Data?
            if dialed.path != .customAddress, let pairingToken, let expectedPeer {
                proof = RemotePairingInvitation.proof(token: pairingToken, phoneKey: phoneKey, macKey: expectedPeer.publicKey)
            }
            var features = RemoteConstants.localFeatures
            if dialed.path == .customAddress {
                features = RemoteFeature.customAddressFeatures(features)
            }
            if !participatesInRDMA {
                features.removeAll { $0 == RemoteFeature.rdmaRaw }
            }
            let hello = RemoteHello(version: RemoteConstants.protocolVersion,
                                    deviceID: localDeviceOverride?.id ?? RemoteLocalDevice.id(),
                                    deviceName: localDeviceOverride?.name ?? LANSyncCoordinator.localDeviceName(),
                                    ephemeralKey: ephemeral.publicKey.rawRepresentation,
                                    staticKey: phoneKey,
                                    features: features + (fileSharing == nil ? [] : [RemoteFeature.fileSharing]),
                                    pairingProof: proof,
                                    deviceModel: RemoteDeviceModel.current(),
                                    platform: RemoteDevicePlatform.current.rawValue,
                                    terminalEngine: TerminalEngineVersion.current)
            let established = try await link.establish(role: .initiator, hello: hello, staticKey: staticKey,
                                                       ephemeralKey: ephemeral, handshakeKeys: dialed.handshakeKeys)
            // 连上的不是要找的那台（同一地址上换了台机器，或有人冒充）：不往下走。
            if let expectedPeer, expectedPeer.id != established.peer.deviceID
                || expectedPeer.publicKey != established.peer.staticKey {
                throw RemoteProtocolError.peerIdentityChanged
            }
            // 配对过的 Mac 换了长期密钥：可能是冒充，也可能是重装过 uTerm。宁可拒绝，让用户手动忘记重配。
            // 给了 `expectedPeer` 时以它为准（上面已经核对过）：扫到的新邀请替换本机记的旧公钥。
            if expectedPeer == nil, let known = identity.peer(id: established.peer.deviceID),
               known.publicKey != established.peer.staticKey {
                throw RemoteProtocolError.peerIdentityChanged
            }
            if dialed.path == .customAddress, !established.peer.supports(RemoteFeature.customAddress) {
                throw RemoteProtocolError.notPaired
            }
            handshakeDone = true
            activeInterfaceName = link.interfaceName
            endStep(ok: true)
            peer = established.peer
            macDeviceID = established.peer.deviceID
            macFeatures = established.peer.features ?? []
            // 等 Mac 告诉我们配对结果（已信任 / 等审批 / 同意 / 拒绝）。核对码先备着，等审批时显示。
            pendingCode = established.verificationCode
            // 配对结果要等 Mac 认定身份之后才来，所以先证明身份。
            if established.peer.supports(RemoteFeature.keyConfirmation) {
                link.send(RemoteMessage(.keyConfirm))
            }
            let pairingStep = trace.begin(.pairing)
            await withCheckedContinuation { continuation in
                if state == .connected || isFailed {
                    continuation.resume()
                } else {
                    outcomeWaiter = continuation
                }
            }
            trace.end(pairingStep, ok: state == .connected)
            if state == .connected {
                link.send(RemoteMessage(.subscribeSessions))
            }
        } catch {
            endStep(ok: false, detail: error.localizedDescription)
            if deadlinePassed(trace) { return }
            failureIsPermanent = (error as? RemoteProtocolError)?.isPermanent ?? false
            state = .failed(error.localizedDescription)
            link.close(error)
            if self.link === link { self.link = nil }
        }
    }

    @ObservationIgnored private var pendingCode = ""
    /// 网络诊断在等的那一个 pong（毫秒；超时为 nil）与它的编号，超时和 pong 谁先到谁收。
    @ObservationIgnored private var pongWaiter: (token: Int, continuation: CheckedContinuation<Double?, Never>)?
    @ObservationIgnored private var pongToken = 0

    /// 网络诊断：连着的时候逐个发 ping、等 pong，返回每次往返（毫秒）与丢了几次。
    /// 每次最多等 `timeout`；心跳只在链路安静时才发，这里一直在发，不会和它抢。
    func measureRoundTrips(count: Int, interval: Duration = .milliseconds(50),
                           timeout: Duration = .seconds(1)) async -> (millis: [Double], lost: Int) {
        var millis: [Double] = []
        var lost = 0
        for _ in 0..<count {
            guard let link, state == .connected, !Task.isCancelled else {
                lost += 1
                continue
            }
            pongToken += 1
            let token = pongToken
            let trip = await withCheckedContinuation { (continuation: CheckedContinuation<Double?, Never>) in
                pongWaiter = (token, continuation)
                link.send(RemoteMessage(.ping))
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.finishPong(token: token, millis: nil)
                }
            }
            if let trip { millis.append(trip) } else { lost += 1 }
            try? await Task.sleep(for: interval)
        }
        return (millis, lost)
    }

    private func finishPong(token: Int?, millis: Double?) {
        guard let waiter = pongWaiter, token == nil || waiter.token == token else { return }
        pongWaiter = nil
        waiter.continuation.resume(returning: millis)
    }
    /// `state == .failed` 时这次失败是否重试也没用。false = 网络问题，调用方可以退避重试。
    @ObservationIgnored private var failureIsPermanent = false

    /// 连接没成功时该抛给调用方的错误。
    private var connectionFailure: Error {
        guard case .failed(let message) = state else { return RemoteProtocolError.closed }
        return failureIsPermanent ? RemoteAttachError.rejected(message) : RemoteAttachError.unreachable(message)
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    private func handlePairing(_ pairing: RemotePairingState) {
        // 这边已经判了失败（比如连上的不是要找的那台 Mac）：Mac 在那之前发出的配对结果还在路上，不能把状态改回去。
        guard !isFailed else { return }
        switch pairing {
        case .trusted, .approved:
            if let peer {
                // 第一次见到这台 Mac（或手机这边忘过）：记住它的长期公钥，之后每次握手都核对。
                // 早就记着的：只跟着更新名字与机型，本机起的别名与配对时间不动。
                let known = identity.peer(id: peer.deviceID).flatMap { $0.publicKey == peer.staticKey ? $0 : nil }
                var updated = known ?? RemotePeer(id: peer.deviceID, name: peer.deviceName, publicKey: peer.staticKey,
                                                  pairedAt: Date())
                updated.name = peer.deviceName
                if let model = peer.deviceModel { updated.model = model }
                if let platform = peer.platform { updated.platform = platform }
                if updated != known { try? identity.trust(updated) }
                // 从「附近的 Mac」首次配对的客户端会一直复用，之后按这次配对的身份核验直连。
                if expectedPeer == nil { expectedPeer = updated }
                if known == nil { onPaired?() }
            }
            pairingToken = nil
            pairingRefused = false
            state = .connected
            connectedAt = .now
            if path?.isInternet == false { localReturnBackoff = nil }
            returnToLocalNetworkIfPossible()
            link?.startHeartbeat(heartbeat)
            if wantsWindowTopology, supportsWindowTopology {
                link?.send(RemoteMessage(.desktopWindowTopologySubscribe,
                                         payload: RemoteJSON.encode(RemoteDesktopWindowTopologySubscribe(enabled: true))))
            }
            resumeOutcome()
            // 一个标签把连接接回来了：同一台 Mac 的其它标签与桌面流还睡在各自的退避里（没人看的最长一分钟），
            // 叫醒它们在这条现成的连接上接入，不必各自再等、再建连。
            retryGate.kick()
        case .awaitingApproval:
            state = .awaitingApproval(pendingCode)
        case .rejected:
            // 自定义地址上被拒：Mac 没有放行这台设备走这条路，不是配对被拒。说明原因，还有别的路（中继）就接着试。
            if path == .customAddress {
                failureIsPermanent = false
                state = .failed(String(localized: "Mac 未允许此设备经自定义地址连接"))
                resumeOutcome()
                return
            }
            pairingRefused = true
            failureIsPermanent = true
            state = .failed(RemoteProtocolError.pairingRejected.localizedDescription)
            resumeOutcome()
        }
    }

    private func resumeOutcome() {
        outcomeWaiter?.resume()
        outcomeWaiter = nil
    }

    /// 排着队的接入以「已断开」交还（各个标签照常退避重连），在途计数清零。
    private func dropQueuedAttaches() {
        for token in attachScheduler.reset() {
            queuedAttachSends.removeValue(forKey: token)?.resume(throwing: RemoteProtocolError.closed)
        }
        for (_, waiter) in queuedAttachSends { waiter.resume(throwing: RemoteProtocolError.closed) }
        queuedAttachSends.removeAll()
    }

    func disconnect() {
        if link != nil { AppLogger.notice("远控：本机断开与 \(self.macName) 的连接", category: RemoteLog.category) }
        link?.close()
    }

    /// 这条连接什么时候通过配对的（日志用：断开时记下连了多久）。
    @ObservationIgnored private var connectedAt: ContinuousClock.Instant?

    /// 忘记这台 Mac：下次连接重新配对。
    func forget() {
        if let macDeviceID { try? identity.revoke(id: macDeviceID) }
        disconnect()
    }

    private func linkClosed(_ closedLink: RemoteLink, error: Error?) {
        guard closedLink === link else { return }
        let unanswered = attachTally.reset()
        if state == .connected, let connectedAt {
            // 哪条路、连了多久、为什么断：回前台后连接刚建好就断这类问题只能靠它查（手机上抓不到别的现场）。
            AppLogger.notice("远控：与 \(self.macName) 的连接断开（\(self.path?.label ?? "?")，连上 "
                             + "\(RemoteConnectTrace.millis(ContinuousClock.now - connectedAt)) ms"
                             + (unanswered > 0 ? "，还有 \(unanswered) 个接入没回" : "") + "）："
                             + (error?.localizedDescription ?? "正常关闭"), category: RemoteLog.category)
        }
        connectedAt = nil
        link = nil
        path = nil
        activeInterfaceName = nil
        videoDatagramOwner = nil
        #if os(macOS)
        closeRDMAReceiver()
        for (_, waiter) in rdmaBulkWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        rdmaBulkWaiters.removeAll()
        #endif
        let wasRDMA = isRDMAActive || rdmaLinkGbps != nil
        isRDMAActive = false
        rdmaLinkGbps = nil
        rdmaRoundTripMicros = nil
        if wasRDMA { onRDMAStateChange?(false, nil) }
        onLinkClosed?()
        roundTripMillis = nil
        sessions = []
        listedSessionIDs = nil
        codeTabs = nil
        consoles = nil
        programStatusBook.removeAllReports()
        if state == .connected || state == .connecting {
            failureIsPermanent = false
            state = error.map { .failed($0.localizedDescription) } ?? .idle
        } else if case .awaitingApproval = state {
            pairingRefused = true
            failureIsPermanent = true
            state = .failed(error?.localizedDescription ?? String(localized: "Mac 没有确认配对"))
        }
        resumeOutcome()
        for (_, waiter) in attachWaiters { waiter.continuation.resume(throwing: RemoteProtocolError.closed) }
        attachWaiters.removeAll()
        dropQueuedAttaches()
        for (_, waiter) in desktopWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        desktopWaiters.removeAll()
        for (_, waiter) in localShellWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        localShellWaiters.removeAll()
        for (_, waiter) in codeTabActionWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        codeTabActionWaiters.removeAll()
        for (_, waiter) in consoleWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        consoleWaiters.removeAll()
        for (_, waiter) in workspaceWaiters { waiter.resume(returning: nil) }
        workspaceWaiters.removeAll()
        for (_, waiter) in imageWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        imageWaiters.removeAll()
        for (_, waiter) in vouchWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        vouchWaiters.removeAll()
        for (_, waiter) in windowListWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        windowListWaiters.removeAll()
        for (_, waiter) in appListWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        appListWaiters.removeAll()
        for (_, waiter) in appLaunchWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        appLaunchWaiters.removeAll()
        for (_, waiter) in revokeWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        revokeWaiters.removeAll()
        for (_, waiter) in computerUseOpenWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        computerUseOpenWaiters.removeAll()
        for (_, waiter) in computerUseWaiters { waiter.continuation.resume(throwing: RemoteProtocolError.closed) }
        computerUseWaiters.removeAll()
        let endedScreens = computerUseChannels
        computerUseChannels.removeAll()
        for channel in endedScreens { onComputerUseClosed?(channel, .targetGone) }
        let closedReason = String(localized: "与 Mac 的连接已断开")
        fileWaiters.failAll(RemoteFileError(.unreachable, closedReason))
        for sink in table.removeAll() { sink.onClosed(closedReason, false) }
    }

    // MARK: - 收消息

    /// 在连接队列上分发：终端字节直接交给通道的接收方；控制消息跳回主线程。
    private nonisolated static func route(_ message: RemoteMessage, link: RemoteLink, table: RemoteChannelTable,
                                          client: RemoteMacClient?) {
        switch message.kind {
        case .output:
            table.sink(message.channel)?.onOutput(message.payload)
        case .terminalSnapshot:
            if let piece = RemoteTerminalSnapshotPiece.decode(message.payload) {
                table.sink(message.channel)?.onSnapshot?(piece.data, piece.isFirst, piece.isLast)
            }
        case .desktopFrame, .desktopCursor, .desktopClipboard, .desktopLatency, .desktopScreenState, .desktopUnlockResult,
             .desktopCursorImage, .desktopAudioFormat, .desktopAudioFrame, .desktopGeometry, .desktopMenuSnapshot, .desktopAuthPromptResult,
             .desktopPopupOverlay:
            table.sink(message.channel)?.onMessage?(message, link)
        case .desktopStarted:
            // 同 `attached`：在队列上先绑定通道，紧随其后的第一帧（关键帧）才不会丢。
            if let info = try? RemoteJSON.decode(RemoteDesktopInfo.self, from: message.payload), info.failure == nil {
                table.bind(sessionID: info.requestID, channel: message.channel)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { client?.handleControl(message) } }
        case .closed:
            table.remove(message.channel)?.onClosed(String(decoding: message.payload, as: UTF8.self), true)
        case .attached:
            if let result = try? RemoteJSON.decode(RemoteAttachResult.self, from: message.payload), result.error == nil {
                table.bind(sessionID: result.sessionID, channel: message.channel)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { client?.handleControl(message) } }
        case .computerUseReply:
            // 一张截图几百 KB：拆帧在连接队列上做，主线程只认领等着它的那一次请求。
            guard let (reply, image) = try? RemoteComputerUseReplyFrame.decode(message.payload) else { return }
            let channel = message.channel
            DispatchQueue.main.async {
                MainActor.assumeIsolated { client?.receiveComputerUseReply(reply, image: image, channel: channel) }
            }
        case .fileReply:
            client?.fileWaiters.deliver(message.payload)
        case .fileRequest:
            DispatchQueue.main.async { MainActor.assumeIsolated { client?.handleSharedFileRequest(message.payload, link: link) } }
        #if os(macOS)
        case .rdmaWake:
            if let wake = try? RemoteJSON.decode(RemoteRDMAWake.self, from: message.payload) {
                client?.handleRDMAWakeOnQueue(wake)
            }
        #endif
        case .pong:
            let precise = link.latestRoundTrip.map { $0 * 1000 }
            let millis = precise.map { Int($0.rounded()) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if client?.roundTripMillis != millis { client?.roundTripMillis = millis }
                    client?.finishPong(token: nil, millis: precise)
                }
            }
        default:
            DispatchQueue.main.async { MainActor.assumeIsolated { client?.handleControl(message) } }
        }
    }

    /// 标签名变化时列表每秒都可能来一次。id 没变就不写 `listedSessionIDs`，不让跟随逻辑白跑。
    func receiveSessions(_ list: [RemoteSessionInfo]) {
        if sessions != list { sessions = list }
        let ids = list.map(\.id)
        if listedSessionIDs != ids {
            listedSessionIDs = ids
            programStatusBook.retain(Set(ids))
        }
    }

    private func handleControl(_ message: RemoteMessage) {
        switch message.kind {
        case .pairing:
            if let raw = message.payload.first, let pairing = RemotePairingState(rawValue: raw) {
                handlePairing(pairing)
            }
        case .relayConfig:
            if let config = RemoteRelayConfig(importing: message.payload) { onRelayConfig?(config) }
        case .sessions:
            if let list = try? RemoteJSON.decode([RemoteSessionInfo].self, from: message.payload) {
                receiveSessions(list)
            }
        case .attached:
            guard let result = try? RemoteJSON.decode(RemoteAttachResult.self, from: message.payload),
                  let waiter = attachWaiters.removeValue(forKey: result.sessionID)?.continuation else { return }
            if let error = result.error {
                table.cancel(sessionID: result.sessionID)
                // 暂时的失败（Mac 上的 uTerm 正在重启）不能当成会话结束：标签照常退避重试，App 回来就接上。
                waiter.resume(throwing: result.retryable == true ? RemoteAttachError.unreachable(error)
                                                                 : RemoteAttachError.rejected(error))
            } else {
                waiter.resume(returning: message.channel)
            }
        case .desktopStarted:
            guard let info = try? RemoteJSON.decode(RemoteDesktopInfo.self, from: message.payload),
                  let waiter = desktopWaiters.removeValue(forKey: info.requestID) else { return }
            if info.failure != nil { table.cancel(sessionID: info.requestID) }
            waiter.resume(returning: (message.channel, info))
        case .localShellOpened:
            guard let result = try? RemoteJSON.decode(RemoteOpenLocalShellResult.self, from: message.payload),
                  let waiter = localShellWaiters.removeValue(forKey: result.requestID) else { return }
            if let sessionID = result.sessionID {
                waiter.resume(returning: sessionID)
            } else {
                waiter.resume(throwing: RemoteAttachError.rejected(result.error ?? String(localized: "Mac 无法打开本机终端")))
            }
        case .localWorkspaces:
            guard let workspaces = try? RemoteJSON.decode(RemoteLocalWorkspaces.self, from: message.payload),
                  let waiter = workspaceWaiters.removeValue(forKey: workspaces.requestID) else { return }
            waiter.resume(returning: workspaces)
        case .programStatus:
            if let update = try? RemoteJSON.decode(RemoteProgramStatusUpdate.self, from: message.payload) {
                receiveProgramStatus(update)
            }
        case .codeTabs:
            if let update = try? RemoteJSON.decode(RemoteCodeTabsUpdate.self, from: message.payload) {
                receiveCodeTabs(update)
            }
        case .codeTabActionResult:
            guard let result = try? RemoteJSON.decode(RemoteCodeTabActionResult.self, from: message.payload) else { return }
            receiveCodeTabActionResult(result)
        case .consoles:
            if let update = try? RemoteJSON.decode(RemoteConsolesUpdate.self, from: message.payload) {
                receiveConsoles(update)
            }
        case .consoleReply:
            guard let reply = try? RemoteJSON.decode(RemoteConsoleReply.self, from: message.payload) else { return }
            receiveConsoleReply(reply)
        case .terminalImageResult:
            guard let result = try? RemoteJSON.decode(RemoteTerminalImageResult.self, from: message.payload),
                  let waiter = imageWaiters.removeValue(forKey: result.requestID) else { return }
            waiter.resume(returning: result)
        case .vouchResult:
            guard let result = try? RemoteJSON.decode(RemoteVouchResult.self, from: message.payload),
                  let waiter = vouchWaiters.removeValue(forKey: result.requestID) else { return }
            waiter.resume(returning: result)
        case .desktopWindowList:
            guard let list = try? RemoteJSON.decode(RemoteDesktopWindowList.self, from: message.payload),
                  let waiter = windowListWaiters.removeValue(forKey: list.requestID) else { return }
            waiter.resume(returning: list)
        case .desktopAppList:
            guard let list = try? RemoteJSON.decode(RemoteDesktopAppList.self, from: message.payload),
                  let waiter = appListWaiters.removeValue(forKey: list.requestID) else { return }
            waiter.resume(returning: list)
        case .desktopAppLaunchResult:
            guard let result = try? RemoteJSON.decode(RemoteDesktopAppLaunchResult.self, from: message.payload),
                  let waiter = appLaunchWaiters.removeValue(forKey: result.requestID) else { return }
            waiter.resume(returning: result)
        case .desktopWindowTopology:
            guard let update = try? RemoteJSON.decode(RemoteDesktopWindowTopologyUpdate.self, from: message.payload) else { return }
            onWindowTopologyUpdate?(update)
        case .revokeSiblingResult:
            guard let result = try? RemoteJSON.decode(RemoteSiblingRevokeResult.self, from: message.payload),
                  let waiter = revokeWaiters.removeValue(forKey: result.requestID) else { return }
            waiter.resume(returning: result)
        case .computerUseOpened:
            guard let info = try? RemoteJSON.decode(RemoteComputerUseInfo.self, from: message.payload) else { return }
            guard let waiter = computerUseOpenWaiters.removeValue(forKey: info.requestID) else {
                // 等的那一方已经超时走了，Mac 却开好了：关掉，别让它一直挂着指示条。
                if info.failure == nil, let link {
                    link.send(RemoteMessage(.computerUseClose, channel: message.channel,
                                            payload: RemoteJSON.encode(RemoteComputerUseClose(reason: .released))))
                }
                return
            }
            if info.failure == nil { computerUseChannels.insert(message.channel) }
            waiter.resume(returning: (message.channel, info))
        case .computerUseClose:
            let reason = (try? RemoteJSON.decode(RemoteComputerUseClose.self, from: message.payload))?.reason ?? .error
            endComputerUseChannel(message.channel, reason: reason)
        #if os(macOS)
        case .rdmaOffer:
            guard path != .relay, let link,
                  let offer = try? RemoteJSON.decode(RemoteRDMAOffer.self, from: message.payload) else { return }
            handleRDMAOffer(offer, link: link)
        case .rdmaReady:
            guard let link,
                  let ready = try? RemoteJSON.decode(RemoteRDMAReady.self, from: message.payload) else { return }
            currentRDMAReceiver()?.handleHostReady(ready, link: link)
        case .rdmaTeardown:
            guard let teardown = try? RemoteJSON.decode(RemoteRDMATeardown.self, from: message.payload) else { return }
            currentRDMAReceiver()?.handleTeardown(teardown)
        case .rdmaBulkReply:
            guard let reply = try? RemoteJSON.decode(RemoteRDMABulkReply.self, from: message.payload) else { return }
            rdmaBulkWaiters.removeValue(forKey: reply.requestID)?.resume(returning: reply)
        #endif
        default:
            break
        }
    }

    #if os(macOS)
    private nonisolated func currentRDMAReceiver() -> RemoteRDMAReceiverChannel? {
        rdmaReceiverLock.withLock { rdmaReceiver }
    }

    private nonisolated func handleRDMAWakeOnQueue(_ wake: RemoteRDMAWake) {
        currentRDMAReceiver()?.handleWake(wake)
    }

    private func handleRDMAOffer(_ offer: RemoteRDMAOffer, link: RemoteLink) {
        guard let bridge = rdmaBridge else {
            link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
                RemoteRDMAReady(sessionID: offer.sessionID, accepted: false, reason: "rdma_bridge_disabled"))))
            return
        }
        closeRDMAReceiver()
        let table = self.table
        let receiver = RemoteRDMAReceiverChannel(
            bridge: bridge,
            onRawFrame: { channel, image, metadata in
                table.sink(channel)?.onRawFrame?(image, metadata)
            },
            onStateChange: { [weak self] active, gbps in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.isRDMAActive = active
                        self?.rdmaLinkGbps = gbps
                        if !active { self?.rdmaRoundTripMicros = nil }
                        self?.onRDMAStateChange?(active, gbps)
                    }
                }
            },
            onRTTMicros: { [weak self] micros in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.rdmaRoundTripMicros = micros
                    }
                }
            }
        )
        rdmaReceiverLock.withLock { rdmaReceiver = receiver }
        receiver.handleHostOffer(offer, link: link)
    }

    /// 经雷电 RDMA QP0 直发远程桌面输入事件（微秒级直达，绕过 Wi-Fi TCP 抖动）。
    @discardableResult
    nonisolated func sendRDMAInput(channel: UInt32, sequence: UInt32, payload: Data) -> Bool {
        currentRDMAReceiver()?.sendInput(channel: channel, sequence: sequence, payload: payload) ?? false
    }

    /// 上报本机 `CAMetalDisplayLink` 的 VBlank 相位给 RDMA 引擎，由 QP0 PING 同步至被控端。
    nonisolated func updateRDMAVBlank(targetNanos: UInt64, periodNanos: UInt32) {
        currentRDMAReceiver()?.updateVBlank(targetNanos: targetNanos, periodNanos: periodNanos)
    }

    private func closeRDMAReceiver() {
        let old = rdmaReceiverLock.withLock { () -> RemoteRDMAReceiverChannel? in
            let current = rdmaReceiver
            rdmaReceiver = nil
            return current
        }
        old?.close()
    }

    /// 经雷电 RDMA QP2 直传下载大文件到 `localFD`。返回 `true` 表示已完成且 SHA-256 校验通过，`false` 退回 TCP。
    func rdmaDownloadFile(remotePath: String, localFD: Int32, offset: UInt64, length: UInt64) async -> Bool {
        guard state == .connected, link != nil,
              let receiver = currentRDMAReceiver(), receiver.isBulkActive else { return false }
        return await receiver.downloadFile(remotePath: remotePath, localFD: localFD, offset: offset, length: length) { [weak self] request in
            guard let self else { throw RemoteProtocolError.closed }
            return try await self.exchangeRDMABulk(request)
        }
    }

    /// 经雷电 RDMA QP2 直传上传 `localFD` 到远端 `remotePath`。返回 `true` 表示已完成且 SHA-256 校验通过，`false` 退回 TCP。
    func rdmaUploadFile(localFD: Int32, remotePath: String, offset: UInt64, length: UInt64) async -> Bool {
        guard state == .connected, link != nil,
              let receiver = currentRDMAReceiver(), receiver.isBulkActive else { return false }
        return await receiver.uploadFile(localFD: localFD, remotePath: remotePath, offset: offset, length: length) { [weak self] request in
            guard let self else { throw RemoteProtocolError.closed }
            return try await self.exchangeRDMABulk(request)
        }
    }

    private func exchangeRDMABulk(_ request: RemoteRDMABulkRequest) async throws -> RemoteRDMABulkReply {
        guard state == .connected, let link else { throw RemoteProtocolError.closed }
        return try await withCheckedThrowingContinuation { continuation in
            rdmaBulkWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.rdmaBulkRequest, payload: RemoteJSON.encode(request)))
        }
    }
    #endif

    // MARK: - 接入

    /// 接入 Mac 上的一个终端。返回后输出开始经 `sink` 流入（第一帧是快照）。
    ///
    /// `watched`：这个标签此刻有没有人看。有人看的马上发；没人看的排队，同时只放几个在途（见 `RemoteAttachScheduler`）。
    func attach(sessionID: UUID, size: RemoteGridSize, sink: RemoteChannelSink,
                watched: Bool = true) async throws -> RemoteAttachment {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        // 那台 Mac 的终端引擎和本机快照格式不互认：两边都认得回放流就由 Mac 改发回放流（收到时在本机重画，见
        // `RemoteTerminalReplay.restorable`），否则它发来的快照解不开，不接入（Mac 那边也会拒绝）。
        let replayBothWays = peer?.supports(RemoteFeature.terminalReplay) == true
            && RemoteConstants.localFeatures.contains(RemoteFeature.terminalReplay)
        guard RemoteTerminalEngine.snapshotFormat(peer: peer?.terminalEngine, replayBothWays: replayBothWays) != nil else {
            throw RemoteAttachError.rejected(RemoteTerminalEngine.mismatchMessage)
        }
        let token = UUID()
        let begun = ContinuousClock.now
        attachTally.begin(token, at: begun)
        if !attachScheduler.request(token, sessionID: sessionID, watched: watched) {
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    queuedAttachSends[token] = continuation
                }
            } catch {
                _ = attachTally.end(token, sessionID: sessionID, error: error.localizedDescription)
                throw error
            }
            // 放行时连接已经换了（断开会以「已断开」交还排队者，这里只是兜底）。
            guard self.link === link, state == .connected else {
                attachSlotFreed(token)
                _ = attachTally.end(token, sessionID: sessionID, error: RemoteProtocolError.closed.localizedDescription)
                throw RemoteProtocolError.closed
            }
        }
        defer { attachSlotFreed(token) }
        table.expect(sessionID: sessionID, sink: sink)
        let timeout = attachReplyTimeout
        let timer = Task { [weak self, weak link] in
            // 按醒着的时间算：挂起回来不让几十个接入同时到点，把一条可能还活着的连接断掉。
            guard (try? await RemoteAwakeClock.sleep(for: timeout)) != nil else { return }
            self?.attachTimedOut(sessionID: sessionID, token: token, link: link)
        }
        defer { timer.cancel() }
        do {
            let channel = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt32, Error>) in
                attachWaiters.removeValue(forKey: sessionID)?.continuation.resume(throwing: RemoteProtocolError.closed)
                attachWaiters[sessionID] = (token, continuation)
                link.send(RemoteMessage(.attach, payload: RemoteJSON.encode(
                    RemoteAttachRequest(sessionID: sessionID, cols: size.cols, rows: size.rows))))
            }
            attachEnded(token, sessionID: sessionID, watched: watched, since: begun, error: nil)
            return RemoteAttachment(link: link, channel: channel)
        } catch {
            attachEnded(token, sessionID: sessionID, watched: watched, since: begun, error: error)
            throw error
        }
    }

    /// 排着队的那个标签被切到眼前：马上发它的接入，不再等前面的。
    func promoteAttach(sessionID: UUID) {
        for token in attachScheduler.promote(sessionID: sessionID) {
            queuedAttachSends.removeValue(forKey: token)?.resume()
        }
    }

    private func attachSlotFreed(_ token: UUID) {
        for next in attachScheduler.finish(token) {
            queuedAttachSends.removeValue(forKey: next)?.resume()
        }
    }

    /// 接入结束的落盘日志：失败逐个记（连接断开导致的不记，断开那条日志里有）；正看着的慢了单独记；一批结束记一行汇总。
    private func attachEnded(_ token: UUID, sessionID: UUID, watched: Bool, since begun: ContinuousClock.Instant,
                             error: Error?) {
        let took = RemoteConnectTrace.millis(ContinuousClock.now - begun)
        let session = sessionID.uuidString.prefix(8)
        if let error {
            switch error {
            case RemoteProtocolError.closed, RemoteProtocolError.timeout: break
            default:
                AppLogger.notice("远控：\(self.macName) 接入终端 \(session) 失败（\(took) ms）：\(error.localizedDescription)",
                                 category: RemoteLog.category)
            }
        } else if watched, took >= 1000 {
            AppLogger.notice("远控：\(self.macName) 正看着的终端 \(session) 接入用了 \(took) ms", category: RemoteLog.category)
        }
        if let summary = attachTally.end(token, sessionID: sessionID, error: error?.localizedDescription) {
            AppLogger.notice("远控：\(self.macName) \(summary.logLine)", category: RemoteLog.category)
        }
    }

    /// Mac 一直没回接入结果：断开这条连接重连，而不是在同一条连接上再要一次（迟到的回执会和下一次接入对错号）。
    /// 断开时所有等待都以「连接已断开」结束，各个标签照常退避重连。
    private func attachTimedOut(sessionID: UUID, token: UUID, link: RemoteLink?) {
        guard let link, self.link === link, attachWaiters[sessionID]?.token == token else { return }
        AppLogger.notice("远控：\(self.macName) \(RemoteConnectTrace.millis(self.attachReplyTimeout) / 1000) 秒没回接入结果，"
                         + "断开重连", category: RemoteLog.category)
        link.close(RemoteProtocolError.timeout)
    }

    func detach(_ attachment: RemoteAttachment) {
        attachment.link.send(RemoteMessage(.detach, channel: attachment.channel))
        _ = table.remove(attachment.channel)
    }

    /// 这台 Mac 能不能开本机终端（老 Mac 收到 `openLocalShell` 会断开整条连接）。
    var supportsLocalShell: Bool { macFeatures.contains(RemoteFeature.localShell) }

    /// 这台 Mac 认不认担保（老 Mac 收到 `vouchDevice` 会断开整条连接）。连上之后才知道。
    var supportsDeviceVouch: Bool { macFeatures.contains(RemoteFeature.deviceVouch) }

    /// 这台 Mac 认不认撤销同组设备。
    var supportsSiblingRevoke: Bool { macFeatures.contains(RemoteFeature.siblingRevoke) }

    /// 请 Mac 撤销同一组里丢了的那台设备。Mac 版本太旧抛 `RemoteAttachError.rejected`；Mac 不肯撤看结果。
    func revokeSibling(_ deviceID: UUID, publicKey: Data) async throws -> RemoteSiblingRevokeResult {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        guard supportsSiblingRevoke else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持代为撤销。请先更新，或在那台 Mac 上撤销。"))
        }
        let request = RemoteSiblingRevokeRequest(requestID: UUID(), deviceID: deviceID, publicKey: publicKey)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RemoteSiblingRevokeResult, Error>) in
            revokeWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.revokeSibling, payload: RemoteJSON.encode(request)))
        }
    }

    /// 请 Mac 记下同一个人的另一台设备（和本机同在一个设备组里）。Mac 版本太旧抛 `RemoteAttachError.rejected`；
    /// 连不上照常抛连接失败。Mac 不肯记不算错误，看结果里的 `outcome`。
    func vouch(for device: RemoteGroupDevice) async throws -> RemoteVouchResult {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        guard supportsDeviceVouch else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持为其他设备开通。请先更新，或在该设备上单独配对。"))
        }
        let request = RemoteVouchRequest(requestID: UUID(), deviceID: device.id, name: device.name, model: device.model,
                                         platform: device.platform, publicKey: device.publicKey)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RemoteVouchResult, Error>) in
            vouchWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.vouchDevice, payload: RemoteJSON.encode(request)))
        }
    }

    /// 远程桌面放大后能不能按看得见的那块重新取画面（老 Mac 收到 `desktopRegion` 会断开整条连接）。
    var supportsDesktopRegion: Bool { macFeatures.contains(RemoteFeature.desktopRegion) }

    /// 远程桌面能不能只看一个窗口（老 Mac 不认开流请求里的 `windowID`，收到 `desktopWindows` 会断开整条连接）。
    var supportsDesktopWindows: Bool { macFeatures.contains(RemoteFeature.desktopWindows) }

    /// 那台 Mac 上此刻能单独看的窗口，最前面的在前。Mac 版本太旧抛 `RemoteAttachError.rejected`；列不出来
    ///（没开远程桌面、没授权）不算错误，看结果里的 `message`。
    func desktopWindows() async throws -> RemoteDesktopWindowList {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        guard supportsDesktopWindows else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持窗口模式。请先更新。"))
        }
        let request = RemoteDesktopWindowListRequest(requestID: UUID())
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RemoteDesktopWindowList, Error>) in
            windowListWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.desktopWindows, payload: RemoteJSON.encode(request)))
        }
    }

    var supportsDesktopWindowThumbnails: Bool { macFeatures.contains(RemoteFeature.desktopWindowThumbnails) }

    /// 这几个窗口此刻的缩略图（JPEG，长边约 `pixels` 像素），键是窗口号。一次最多 `thumbnailBatch` 个；
    /// Mac 不支持、截不到的返回里没有。
    func desktopWindowThumbnails(_ ids: [UInt32], pixels: Int) async throws -> [UInt32: Data] {
        guard supportsDesktopWindowThumbnails, !ids.isEmpty else { return [:] }
        await connect()
        guard state == .connected, let link else { throw connectionFailure }
        let request = RemoteDesktopWindowListRequest(requestID: UUID(), thumbnailsFor: Array(ids.prefix(RemoteDesktopWindowListRequest.thumbnailBatch)),
                                                     thumbnailPixels: pixels)
        let list = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RemoteDesktopWindowList, Error>) in
            windowListWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.desktopWindows, payload: RemoteJSON.encode(request)))
        }
        var result: [UInt32: Data] = [:]
        for (key, data) in list.thumbnails ?? [:] { if let id = UInt32(key) { result[id] = data } }
        return result
    }

    /// 能不能列出那台 Mac 装着的 App 并打开一个（老 Mac 收到 `desktopApps` 会断开整条连接）。
    var supportsDesktopApps: Bool { macFeatures.contains(RemoteFeature.desktopApps) }

    /// 那台 Mac 上装着的 App（不含图标）。列不出来（没开远程桌面）不算错误，看结果里的 `message`。
    func desktopApps() async throws -> RemoteDesktopAppList {
        try await requestApps(RemoteDesktopAppsRequest(requestID: UUID()))
    }

    /// 其中几个 App 的图标（PNG），键是 `RemoteDesktopApp.id`。一次最多 `RemoteDesktopAppsRequest.iconBatch` 个。
    func desktopAppIcons(_ ids: [String]) async throws -> [String: Data] {
        try await requestApps(RemoteDesktopAppsRequest(requestID: UUID(), iconsFor: ids)).icons ?? [:]
    }

    /// 打开那台 Mac 上的一个 App，等它的窗口出来（最多十几秒）。
    func launchDesktopApp(_ id: String, activate: Bool) async throws -> RemoteDesktopAppLaunchResult {
        let link = try await appsLink()
        let request = RemoteDesktopAppLaunchRequest(requestID: UUID(), id: id, activate: activate)
        return try await withCheckedThrowingContinuation { continuation in
            appLaunchWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.desktopAppLaunch, payload: RemoteJSON.encode(request)))
        }
    }

    private func requestApps(_ request: RemoteDesktopAppsRequest) async throws -> RemoteDesktopAppList {
        let link = try await appsLink()
        return try await withCheckedThrowingContinuation { continuation in
            appListWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.desktopApps, payload: RemoteJSON.encode(request)))
        }
    }

    private func appsLink() async throws -> RemoteLink {
        await connect()
        guard state == .connected, let link else { throw connectionFailure }
        guard supportsDesktopApps else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持打开 App。请先更新。"))
        }
        return link
    }

    /// 关远控标签时能不能连 Mac 上的终端一起关（老 Mac 收到 `closeSession` 会断开整条连接）。
    var supportsCloseSession: Bool { macFeatures.contains(RemoteFeature.closeSession) }

    /// 请 Mac 关掉它上面的一条会话（所在标签连同连接 / shell）。只发不等：手机这边随后照常关自己的标签，
    /// Mac 关掉以后会话列表会推来新的一份。没连着或 Mac 不支持时什么也不做。
    func closeSessionOnMac(_ sessionID: UUID) {
        guard state == .connected, let link, supportsCloseSession else { return }
        link.send(RemoteMessage(.closeSession, payload: RemoteJSON.encode(RemoteCloseSessionRequest(sessionID: sessionID))))
    }

    /// 设备上排过的标签顺序能不能让 Mac 跟着排（老 Mac 收到 `arrangeSessions` 会断开整条连接）。
    var supportsArrangeSessions: Bool { macFeatures.contains(RemoteFeature.arrangeSessions) }

    /// 请 Mac 照设备上的顺序排它的标签（`RemoteArrangeSessionsRequest`）。只发不等：排完 Mac 会推新的会话列表。
    /// 没连着、Mac 不支持或顺序里不到两个标签时什么也不做。
    func arrangeSessionsOnMac(_ order: [UUID]) {
        guard order.count > 1, state == .connected, let link, supportsArrangeSessions else { return }
        link.send(RemoteMessage(.arrangeSessions, payload: RemoteJSON.encode(RemoteArrangeSessionsRequest(order: order))))
    }

    /// 远控终端里能不能贴图片（老 Mac 收到 `terminalImage` 会断开整条连接）。
    var supportsTerminalImage: Bool { macFeatures.contains(RemoteFeature.terminalImage) }

    /// 贴图等 Mac 回复的上限：SSH 会话要先把图片传到服务器上。
    private static let terminalImageTimeout = Duration.seconds(60)

    /// 把一张图片交给接入的终端，等 Mac 处理完：本机 shell 放进 Mac 剪贴板并按了 Ctrl+V（`.clipboard`），
    /// SSH 会话传成了服务器上的文件（`.file`，路径由调用方粘进终端）。
    func sendTerminalImage(_ image: TerminalImage, over attachment: RemoteAttachment) async throws -> TerminalImageDelivery {
        guard supportsTerminalImage else {
            throw TerminalImageError.unsupported(String(localized: "Mac 上的 uTerm 版本太旧，不支持向终端粘贴图片。请先更新。"))
        }
        guard image.data.count <= RemoteTerminalImageRequest.maxImageBytes else {
            throw TerminalImageError.unsupported(String(localized: "图片太大"))
        }
        // 重连的空档里调用方手上可能还是旧连接的接入：发出去不会有回音，断开时也不会被收尾（只认当前连接）。
        guard attachment.link === link else { throw RemoteProtocolError.closed }
        let request = RemoteTerminalImageRequest(requestID: UUID(), image: image)
        let requestID = request.requestID
        // 整张图是一条消息，量不出发了多少：发出去之前停在「发送」的起点，链路接走之后进「等对方处理」。
        // 进度的接收方要在这个任务里取，下面的回调在链路队列上。
        let progress = PasteProgressReporter.sink
        progress?(PasteProgress(.sending))
        let result = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<RemoteTerminalImageResult, Error>) in
            imageWaiters[requestID] = continuation
            let link = attachment.link, channel = attachment.channel
            link.queue.async {
                // 几 MB 的拼装不放主线程。
                link.sendOnQueue(RemoteMessage(.terminalImage, channel: channel, payload: request.encoded())) { error in
                    if error == nil { progress?(PasteProgress(.finishing)) }
                }
            }
            // Mac 一直不回（处理途中出错、旧版本丢了请求）也不能让贴图一直转圈。
            Task { [weak self] in
                try? await Task.sleep(for: Self.terminalImageTimeout)
                self?.imageWaiters.removeValue(forKey: requestID)?.resume(throwing: RemoteProtocolError.timeout)
            }
        }
        if let error = result.error { throw TerminalImageError.unsupported(error) }
        return result.path.map { .file(path: $0) } ?? .clipboard
    }

    /// 请 Mac 开一个本机 shell（Mac 上同时弹出它的终端窗口），返回会话 id；之后照常 `attach`。
    /// Mac 上没开「允许打开本机终端」、辅助程序没授权等情况抛 `RemoteAttachError.rejected`，带给人看的原因；
    /// 连不上 Mac 抛 `.unreachable`。
    func openLocalShell(directory: String? = nil) async throws -> UUID {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        guard supportsLocalShell else {
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持新建本机终端。请先更新。"))
        }
        let requestID = UUID()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UUID, Error>) in
            localShellWaiters[requestID] = continuation
            link.send(RemoteMessage(.openLocalShell, payload: RemoteJSON.encode(RemoteOpenLocalShellRequest(requestID: requestID, directory: directory))))
        }
    }

    /// 问 Mac 最近的工作区，给「开在哪」用。连不上、老 Mac、Mac 没开本机终端都回 nil 或空列表：这时不用问，
    /// 直接走 `openLocalShell()`，开不了的原因由它报。
    func localWorkspaces() async -> RemoteLocalWorkspaces? {
        await connect()
        guard state == .connected, let link, macFeatures.contains(RemoteFeature.localWorkspaces) else { return nil }
        let requestID = UUID()
        return await withCheckedContinuation { continuation in
            workspaceWaiters[requestID] = continuation
            link.send(RemoteMessage(.listLocalWorkspaces, payload: RemoteJSON.encode(RemoteLocalWorkspacesRequest(requestID: requestID))))
        }
    }
}

// MARK: - 文件

extension RemoteMacClient {
    /// 这台 Mac 认得文件请求（老 Mac 收到 `fileRequest` 会断开整条连接）。
    var supportsFiles: Bool { macFeatures.contains(RemoteFeature.files) }

    /// 发一条文件请求，等应答。打包、压缩、解包都不在主线程上做。被控端回了错误就抛 `RemoteFileError`。
    nonisolated func performFile(_ request: RemoteFileRequest, body: Data = Data(),
                                 timeout: Duration? = nil) async throws -> (reply: RemoteFileReply, body: Data) {
        var request = request
        request.acceptsCompression = true
        let payload = RemoteFileCodec.packRequest(request, body: body, compress: true)
        let raw = try await sendFile(payload, id: request.id, timeout: timeout ?? RemoteFileTimeouts.limit(for: request))
        let (reply, data) = try RemoteFileCodec.unpackReply(raw)
        if let error = reply.error { throw error }
        return (reply, data)
    }

    private func sendFile(_ payload: Data, id: UUID, timeout: Duration) async throws -> Data {
        await connect()
        guard state == .connected, let link else {
            let reason: String
            if case .failed(let message) = state { reason = message } else { reason = String(localized: "没有连上 Mac") }
            throw RemoteFileError(.unreachable, reason)
        }
        guard supportsFiles else {
            throw RemoteFileError(.unsupported, String(localized: "Mac 上的 uTerm 版本太旧，不支持远程访问文件。请先更新。"))
        }
        return try await fileWaiters.exchange(payload, id: id, timeout: timeout, peer: "Mac") { payload in
            link.send(RemoteMessage(.fileRequest, channel: RemoteConstants.fileChannel, payload: payload))
        }
    }

    /// 被控的 Mac 反过来要读写本机的文件：只在用户给它共享了文件夹时放行，而且只放行那些文件夹里的。
    /// 主程序不解释内容，只为了过门禁和记日志看一眼头。
    fileprivate func handleSharedFileRequest(_ payload: Data, link: RemoteLink) {
        let send: @Sendable (Data) -> Void = { reply in
            link.queue.async {
                link.sendOnQueue(RemoteMessage(.fileReply, channel: RemoteConstants.fileChannel, payload: reply),
                                 countsTowardBackpressure: false)
            }
        }
        func refuse(_ error: RemoteFileError) {
            send(RemoteFileCodec.packReply(.failure(RemoteFileCodec.requestID(of: payload) ?? UUID(), error), compress: false))
        }
        guard let access = fileSharing else {
            refuse(RemoteFileError(.unsupported, String(localized: "那台设备不提供文件")))
            return
        }
        guard let (request, _) = try? RemoteFileCodec.decode(RemoteFileRequest.self, from: payload) else {
            refuse(RemoteFileError(.invalid, String(localized: "请求解不开")))
            return
        }
        let scope = access.scope() ?? RemoteFileScope(roots: [])
        // 什么都没共享时，只有「问共享了什么」照常回（回一个空列表）。
        if scope.roots.isEmpty, request.op != .roots {
            refuse(RemoteFileError(.disabled, String(localized: "那台 Mac 未向这台 Mac 共享文件夹。请用户在那台 Mac 的「我的 Mac」页选中这台 Mac，添加共享文件夹。")))
            return
        }
        if request.op.isMutation, request.op != .write {
            AppLogger.info("远控：\(self.macName) 改共享文件夹里的东西 \(request.op.rawValue) \(request.path ?? "")",
                           category: RemoteLog.category)
        }
        Task.detached {
            send(await access.perform(payload, scope))
        }
    }
}

// MARK: - 桌面

extension RemoteMacClient {
    /// 这条连接此刻仍是客户端当前活跃的那一条。
    func isCurrentConnectedLink(_ candidate: RemoteLink) -> Bool {
        state == .connected && link === candidate
    }

    /// 开一条桌面流。返回 Mac 的回复：`info.failure != nil` 表示被拒（没开开关、没授权……），
    /// 此时没有通道可用。成功后视频帧与光标经 `sink.onMessage` 在连接队列上流入（第一帧是关键帧）。
    ///
    /// 调用前应已确认 `supportsDesktop`；这里再挡一次，老 Mac 收到桌面消息会断开整条连接。
    /// `prepareVideo`：这条连接能从数据报通道收视频时调用，要在开流之前挂好接收端（第一帧可能比回复先到）。
    func startDesktop(_ request: RemoteDesktopStartRequest, sink: RemoteChannelSink,
                      prepareVideo: ((any RemoteVideoDatagramChannel, RemoteLink) -> Void)? = nil) async throws
        -> (attachment: RemoteAttachment, info: RemoteDesktopInfo) {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        guard supportsDesktop else { throw RemoteDesktopError.macTooOld }
        await link.waitForCompanionVideo(limit: .milliseconds(120))
        // 等待伴随 UDP 探测或切回主线程期间，旧连接可能已经断开并跑完 `linkClosed`（2026-12-09 Duo 回前台复现）：
        // 不能再往旧连接发开流，也不能在 `linkClosed` 清空之后把等待塞进 `desktopWaiters`。
        guard self.link === link, state == .connected, !Task.isCancelled else {
            throw Task.isCancelled ? CancellationError() : RemoteProtocolError.closed
        }
        var request = request
        if let video = link.videoChannel, let prepareVideo {
            prepareVideo(video, link)
            request.videoDatagrams = true
        }
        let startRequest = request
        let requestID = startRequest.requestID
        table.expect(sessionID: requestID, sink: sink)
        let timeout = desktopReplyTimeout
        let timer = Task { [weak self, weak link] in
            guard (try? await RemoteAwakeClock.sleep(for: timeout)) != nil else { return }
            self?.desktopStartTimedOut(requestID: requestID, link: link)
        }
        defer { timer.cancel() }
        let (channel, info) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<(UInt32, RemoteDesktopInfo), Error>) in
                guard self.link === link, self.state == .connected, !Task.isCancelled else {
                    self.table.cancel(sessionID: requestID)
                    continuation.resume(throwing: Task.isCancelled ? CancellationError() : RemoteProtocolError.closed)
                    return
                }
                self.desktopWaiters.removeValue(forKey: requestID)?.resume(throwing: RemoteProtocolError.closed)
                self.desktopWaiters[requestID] = continuation
                link.send(RemoteMessage(.desktopStart, payload: RemoteJSON.encode(startRequest))) { [weak self] error in
                    guard let error else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, let waiter = self.desktopWaiters.removeValue(forKey: requestID) else { return }
                            self.table.cancel(sessionID: requestID)
                            waiter.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiter = self.desktopWaiters.removeValue(forKey: requestID) else { return }
                self.table.cancel(sessionID: requestID)
                waiter.resume(throwing: CancellationError())
            }
        }
        guard self.link === link, state == .connected else {
            if info.failure == nil { _ = table.remove(channel) }
            throw RemoteProtocolError.closed
        }
        return (RemoteAttachment(link: link, channel: channel), info)
    }

    /// Mac 一直没回桌面开流结果：断开这条连接触发重连，不在假死连接上一直挂着。
    private func desktopStartTimedOut(requestID: UUID, link: RemoteLink?) {
        guard desktopWaiters[requestID] != nil else { return }
        if let link, self.link === link {
            AppLogger.notice("远控：\(self.macName) \(RemoteConnectTrace.millis(self.desktopReplyTimeout) / 1000) 秒没回开流结果，"
                             + "断开重连", category: RemoteLog.category)
            link.close(RemoteProtocolError.timeout)
        } else if let waiter = desktopWaiters.removeValue(forKey: requestID) {
            table.cancel(sessionID: requestID)
            waiter.resume(throwing: RemoteProtocolError.timeout)
        }
    }

    func stopDesktop(_ attachment: RemoteAttachment) {
        attachment.link.send(RemoteMessage(.desktopStop, channel: attachment.channel))
        _ = table.remove(attachment.channel)
    }
}

// MARK: - 程序的屏幕会话（computer use）

/// 一个开着的屏幕会话：在哪条连接、哪个通道上，和 Mac 开会话时报的目标与能力。
nonisolated struct RemoteComputerUseHandle: Sendable {
    let link: RemoteLink
    let channel: UInt32
    let info: RemoteComputerUseInfo
}

nonisolated enum RemoteComputerUseClientError: LocalizedError, Equatable {
    /// Mac 上的 uTerm 不认得屏幕会话。
    case macTooOld
    /// Mac 拒绝了（没开远程桌面、没有屏幕录制授权、窗口没了……）。
    case openFailed(RemoteComputerUseInfo.Failure, String)
    /// 会话结束了（Mac 上点了停止、闲太久、主控端放掉了）。
    case closed(RemoteComputerUseClose.Reason)

    var errorDescription: String? {
        switch self {
        case .macTooOld:
            return String(localized: "那台 Mac 上的 uTerm 版本太旧，不支持程序操作屏幕。请先更新。")
        case .openFailed(_, let message):
            return message
        case .closed(let reason):
            switch reason {
            case .stoppedOnMac: return String(localized: "那台 Mac 上有人点了「停止」，结束了程序对屏幕的操作")
            case .idle: return String(localized: "屏幕会话闲置太久，已经结束")
            case .released, .targetGone, .error: return String(localized: "屏幕会话已经结束")
            }
        }
    }
}

extension RemoteMacClient {
    /// 那台 Mac 认得屏幕会话（老 Mac 收到 70 会断开整条连接）。
    var supportsComputerUse: Bool { macFeatures.contains(RemoteFeature.computerUse) }

    static let computerUseOpenTimeout: Duration = .seconds(20)

    /// 这个会话还开着（同一条连接、Mac 没关）。
    func isComputerUseOpen(_ handle: RemoteComputerUseHandle) -> Bool {
        handle.link === link && computerUseChannels.contains(handle.channel)
    }

    /// 开一个程序的屏幕会话。Mac 拒绝抛 `RemoteComputerUseClientError.openFailed`，老 Mac 抛 `.macTooOld`。
    func openComputerUse(_ request: RemoteComputerUseOpenRequest) async throws -> RemoteComputerUseHandle {
        await connect()
        guard state == .connected, let link else { throw connectionFailure }
        guard supportsComputerUse else { throw RemoteComputerUseClientError.macTooOld }
        let requestID = request.requestID
        let timeout = Self.computerUseOpenTimeout
        let (channel, info) = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<(UInt32, RemoteComputerUseInfo), Error>) in
            computerUseOpenWaiters.removeValue(forKey: requestID)?.resume(throwing: RemoteProtocolError.closed)
            computerUseOpenWaiters[requestID] = continuation
            link.send(RemoteMessage(.computerUseOpen, payload: RemoteJSON.encode(request)))
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.computerUseOpenWaiters.removeValue(forKey: requestID)?.resume(throwing: RemoteProtocolError.timeout)
            }
        }
        if let failure = info.failure {
            throw RemoteComputerUseClientError.openFailed(failure, info.message ?? String(localized: "Mac 拒绝了屏幕会话"))
        }
        return RemoteComputerUseHandle(link: link, channel: channel, info: info)
    }

    /// 发一条请求，等 Mac 的回复（连同截图字节）。会话已经结束抛 `RemoteComputerUseClientError.closed`。
    func performComputerUse(_ handle: RemoteComputerUseHandle, _ request: RemoteComputerUseRequest,
                            timeout: Duration) async throws -> (reply: RemoteComputerUseReply, image: Data?) {
        guard handle.link === link, computerUseChannels.contains(handle.channel) else {
            throw RemoteComputerUseClientError.closed(.targetGone)
        }
        let requestID = request.requestID
        let (reply, image) = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<(RemoteComputerUseReply, Data?), Error>) in
            computerUseWaiters[requestID] = (handle.channel, continuation)
            handle.link.send(RemoteMessage(.computerUseRequest, channel: handle.channel, payload: RemoteJSON.encode(request)))
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.computerUseWaiters.removeValue(forKey: requestID)?.continuation.resume(throwing: RemoteProtocolError.timeout)
            }
        }
        return (reply, image)
    }

    /// 主控端放掉一个会话（Mac 上的指示条随之消失）。
    func closeComputerUse(_ handle: RemoteComputerUseHandle, reason: RemoteComputerUseClose.Reason) {
        guard computerUseChannels.remove(handle.channel) != nil else { return }
        if handle.link === link {
            handle.link.send(RemoteMessage(.computerUseClose, channel: handle.channel,
                                           payload: RemoteJSON.encode(RemoteComputerUseClose(reason: reason))))
        }
        failComputerUseWaiters(channel: handle.channel, reason: reason)
    }

    fileprivate func receiveComputerUseReply(_ reply: RemoteComputerUseReply, image: Data?, channel: UInt32) {
        guard let waiter = computerUseWaiters[reply.requestID], waiter.channel == channel else { return }
        computerUseWaiters[reply.requestID] = nil
        waiter.continuation.resume(returning: (reply, image))
    }

    fileprivate func endComputerUseChannel(_ channel: UInt32, reason: RemoteComputerUseClose.Reason) {
        guard computerUseChannels.remove(channel) != nil else { return }
        failComputerUseWaiters(channel: channel, reason: reason)
        onComputerUseClosed?(channel, reason)
    }

    private func failComputerUseWaiters(channel: UInt32, reason: RemoteComputerUseClose.Reason) {
        for (id, waiter) in computerUseWaiters where waiter.channel == channel {
            computerUseWaiters[id] = nil
            waiter.continuation.resume(throwing: RemoteComputerUseClientError.closed(reason))
        }
    }
}

nonisolated enum RemoteDesktopError: LocalizedError, Equatable {
    /// Mac 上的 uTerm 是 P1 的版本，不认桌面消息。
    case macTooOld

    var errorDescription: String? {
        switch self {
        case .macTooOld: return String(localized: "Mac 上的 uTerm 版本太旧，不支持远程桌面。请先更新。")
        }
    }
}

extension RemoteMacClient {
    /// 不连任何 Mac 的客户端。外部画面源的会话（`RemoteDesktopExternalSource`）要一个名字给界面用，
    /// 别的都是空的：没有能力位，也从不建连。
    static func standIn(name: String) -> RemoteMacClient {
        RemoteMacClient(macName: name, endpoint: .hostPort(host: .ipv4(.loopback), port: 9),
                        identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
    }
}
