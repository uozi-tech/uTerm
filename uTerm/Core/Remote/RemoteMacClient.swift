import CoreVideo
import CryptoKit
import Foundation
@preconcurrency import Network
import Observation
import os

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
    var sessions: [RemoteSessionInfo] = []
    /// 这条连接上最新收到的终端列表；还没收到（刚连上、断开了）时为 nil。那时 `sessions` 也是空的，
    /// 但不代表 Mac 上没有终端。
    var listedSessionIDs: [UUID]?
    /// 这条连接上最新收到的 Mac 的 Code 标签页（63 号消息）。nil = 还没收到：老 Mac 不发、刚连上、断开了。
    /// 那时设备照旧把每个会话开成终端标签页。新 Mac 先发它再发会话列表，收到列表时它已经在了。
    private(set) var codeTabs: [RemoteCodeTabInfo]?
    /// 这条连接上最新收到的 Mac 的控制台（66 号消息）。nil = 还没收到（老 Mac 不发、刚连上、断开了）。
    private(set) var consoles: [RemoteConsoleInfo]?
    /// Mac 上的人拒绝了配对（或没有确认）。再连只会再弹一次审批，自动重连到此为止。
    private(set) var pairingRefused = false
    /// 握手后才知道的 Mac 设备 ID（「忘记这台 Mac」要用）。
    private(set) var macDeviceID: UUID?
    /// 是哪台 Mac：握手报来的设备 ID，还没连上过时用配对记录里的。都没有（还没配对、调试直连）为 nil。
    var knownDeviceID: UUID? { macDeviceID ?? expectedPeer?.id }
    /// 这条连接走的路，以及最近一次测到的往返时间（毫秒）。
    private(set) var path: RemoteLinkPath?
    var roundTripMillis: Int?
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
    var isRDMAActive = false
    /// 雷电 RDMA 数据面协商速率（Gbps），未激活时为 nil。
    var rdmaLinkGbps: Int?
    /// 雷电 RDMA QP0 实测真实往返延迟（微秒），未走 RDMA 或尚未测出时为 nil。
    var rdmaRoundTripMicros: Int?
    #if os(macOS)
    /// 雷电 RDMA 零编码 XPC 桥接（默认接本机 `uTermShellAgent.xpc`，测试可替换成假件）。
    @ObservationIgnored var rdmaBridge: (any LocalRDMABridgeClient)? = LocalShellService.shared.client
    @ObservationIgnored nonisolated let rdmaReceiverLock = NSLock()
    @ObservationIgnored nonisolated(unsafe) var rdmaReceiver: RemoteRDMAReceiverChannel?
    @ObservationIgnored var rdmaBulkWaiters: [UUID: CheckedContinuation<RemoteRDMABulkReply, Error>] = [:]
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
    /// Mac 支持跨屏拖拽窗口（仅限雷电 / RDMA 或局域网以太网、Wi-Fi 直连；公网与自定义地址一律不启用）。
    var supportsScreenBridge: Bool {
        path == .localNetwork && macFeatures.contains(RemoteFeature.screenBridge)
    }
    /// 与这台 Mac 互传剪贴板 / 拖放内容的那个对象（`RemoteShareController`，只有 Mac 主控端有），和它收消息、
    /// 知道连接断了的入口。
    @ObservationIgnored var shareController: AnyObject?
    @ObservationIgnored var onShare: (@MainActor (RemoteShareMessage) -> Void)?
    @ObservationIgnored var onShareLinkClosed: (@MainActor () -> Void)?
    #if os(macOS)
    @ObservationIgnored var onScreenBridgeSync: (@MainActor (RemoteScreenBridgeSync) -> Void)?
    @ObservationIgnored var onScreenBridgeDrag: (@MainActor (RemoteScreenBridgeDragEvent) -> Void)?
    /// 跨屏协调器盯着断线用（`onLinkClosed` 归融合模式的窗口代理）。
    @ObservationIgnored var onScreenBridgeLinkClosed: (@MainActor () -> Void)?
    /// 对端键鼠中继的逐事件入口，在连接队列上直接调，不经主线程。只在接管期间有。
    /// 锁里放的是包着闭包的结构，不能直接放闭包：`withLock` 每次把闭包借出再写回都会多包一层，鼠标动几万下就套几万层，
    /// 一个事件比一个事件慢，最后释放时把栈撑爆（2026-12-22 真机闪退）。
    @ObservationIgnored nonisolated let screenBridgeRelay = OSAllocatedUnfairLock<RelayHandler?>(initialState: nil)

    /// 对端把窗口拖进本机屏幕时逐帧报来的指针，同样不经主线程：开窗那会儿主线程正忙，指针会一顿一顿。
    @ObservationIgnored nonisolated let screenBridgePeek = OSAllocatedUnfairLock<RelayHandler?>(initialState: nil)

    nonisolated struct RelayHandler: Sendable {
        let receive: @Sendable (Data) -> Void
    }

    func sendScreenBridgeSync(_ sync: RemoteScreenBridgeSync) {
        guard state == .connected, let link, supportsScreenBridge else { return }
        link.send(RemoteMessage(.screenBridgeSync, payload: RemoteJSON.encode(sync)))
    }

    func sendScreenBridgeDrag(_ event: RemoteScreenBridgeDragEvent) {
        guard state == .connected, let link, supportsScreenBridge else { return }
        link.send(RemoteMessage(.screenBridgeDrag, payload: RemoteJSON.encode(event)))
    }
    #endif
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
    /// Mac 会推自己的系统指标（`system-stats`）。
    var supportsSystemStats: Bool { macFeatures.contains(RemoteFeature.systemStats) }
    /// 这台 Mac 的系统指标，断开后留着上次的。
    let systemStats = RemoteSystemStatsFeed()
    /// 有几处界面在看系统指标。有人看才让 Mac 推，重连后自动重新订阅。
    @ObservationIgnored private var systemStatsWatchers = 0

    /// 开始 / 不再看这台 Mac 的系统指标，要成对调。
    func watchSystemStats(_ watching: Bool) {
        systemStatsWatchers += watching ? 1 : -1
        if systemStatsWatchers == (watching ? 1 : 0) { sendSystemStatsSubscription() }
    }

    private func sendSystemStatsSubscription() {
        guard state == .connected, let link, supportsSystemStats else { return }
        let request = RemoteSystemStatsSubscribe(enabled: systemStatsWatchers > 0)
        link.send(RemoteMessage(.systemStatsSubscribe, payload: RemoteJSON.encode(request)))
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
            // 取聊天到点没回复就算没取到，再取一次就是；别的不设时限：消息、附件在慢的线路上传得久，
            // 传着的时候报失败，用户会再发一遍。
            guard request.knownAction == .history else { return }
            let (id, limit) = (request.requestID, consoleReplyLimit)
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                self?.consoleWaiters.removeValue(forKey: id)?.resume(throwing: RemoteAttachError.unreachable(
                    String(localized: "Mac 没有回应。可能已睡眠，或网络不稳定。")))
            }
        }
        if let error = reply.error { throw RemoteAttachError.rejected(error) }
        return reply
    }

    /// 收到 Mac 的控制台列表。一样的不写。
    func receiveConsoles(_ update: RemoteConsolesUpdate) {
        if let chats = update.chats { Self.chatAttentionsChanged?(self, chats) }
        guard consoles != update.consoles else { return }
        consoles = update.consoles
        Self.consolesChanged?(self)
    }

    #if DEBUG
    /// 测试：不握手，当作 Mac 声明了这些能力（挂界面的用例用，真链路走 `RemoteConsoleTests`）。
    func adoptFeaturesForTesting(_ features: [String]) { macFeatures = features }
    func adoptAgentLinkForTesting(_ link: AgentdRemoteLink, server: UUID? = nil) {
        if let server { serverAgentLinks[server] = link } else { agentLink = link }
    }
    #endif

    /// 任何一台 Mac 推来的控制台列表变了（iOS 据此发本地通知，`MobileConsoleNotifier`）。没人接为 nil。
    static var consolesChanged: (@MainActor (RemoteMacClient) -> Void)?
    /// 同上，Code 里的会话要用户注意的。
    static var chatAttentionsChanged: (@MainActor (RemoteMacClient, [RemoteChatAttention]) -> Void)?

    /// 收到 Mac 对控制台请求的回复（测试直接调）。不是在等的那一次就丢掉。
    func receiveConsoleReply(_ reply: RemoteConsoleReply) {
        consoleWaiters.removeValue(forKey: reply.requestID)?.resume(returning: reply)
    }

    /// Mac 上 Code 里不进终端的会话能在这里看、接着聊（`agent-sessions`）。
    var supportsAgentSessions: Bool { macFeatures.contains(RemoteFeature.agentSessions) }
    /// 能经那台 Mac 用它的 SSH 主机上的会话。
    var supportsAgentServers: Bool { supportsAgentSessions && macFeatures.contains(RemoteFeature.agentServers) }

    /// 对 Mac 上的 `agentd` 做一件事（`AgentdRemoteLink`）。只在连着的时候发，不自己去连：断了就是这条线没了。
    func performAgentRequest(_ request: RemoteAgentRequest) async throws -> RemoteAgentReply {
        guard state == .connected, let link else { throw connectionFailure }
        guard request.server == nil ? supportsAgentSessions : supportsAgentServers else { throw RemoteProtocolError.closed }
        return try await withCheckedThrowingContinuation { continuation in
            agentWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.agentRequest, payload: RemoteJSON.encode(request)))
            let (id, limit) = (request.requestID, consoleReplyLimit)
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                self?.agentWaiters.removeValue(forKey: id)?.resume(throwing: RemoteProtocolError.timeout)
            }
        }
    }

    func receiveAgentReply(_ reply: RemoteAgentReply) {
        agentWaiters.removeValue(forKey: reply.requestID)?.resume(returning: reply)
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
            throw RemoteAttachError.rejected(String(localized: "Mac 上的 uTerm 版本太旧，不支持在 Code 中开会话。请先更新。"))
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
            waiter.resume(throwing: RemoteAttachError.rejected(result.error ?? String(localized: "Mac 上的 Code 没能完成这个操作")))
        }
    }

    /// 收到 Mac 的 Code 标签页。一样的不写（标题变化时每秒都可能来一次，不让跟随逻辑白跑）。
    func receiveCodeTabs(_ update: RemoteCodeTabsUpdate) {
        if codeTabs != update.tabs { codeTabs = update.tabs }
    }
    /// 各会话的程序状态。要在单枚标签自己的 body 里读（同 `TerminalSession.programStatus`）。
    var programStatusBook = RemoteProgramStatusBook()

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
    @ObservationIgnored var endpoint: NWEndpoint?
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
    @ObservationIgnored let identity: RemoteIdentityStore
    /// 要连的是哪台 Mac（设备 ID + 长期公钥，来自本机配对记录或邀请）。握手出来对不上就拒绝。nil = 还没配对
    /// （局域网里发现的新 Mac、调试直连），按「认识就核对、不认识就等 Mac 审批」处理。
    @ObservationIgnored private var expectedPeer: RemotePeer?
    /// 扫码拿到的一次性令牌：下一次握手带上凭据，Mac 核对通过就直接信任这台手机。配上后清掉。
    @ObservationIgnored var pairingToken: Data?
    /// 外部 Provider 临时会话的持久令牌：在租约有效期内每次重连或切换路径都重复带上，不因首次通过而清掉。
    @ObservationIgnored var persistentPairingToken: Data?
    /// 握手通过后是否把这台 Mac 记入本机长期信任表。外部 Provider 临时客户端置为 false，绝不污染用户已配对列表。
    @ObservationIgnored var persistsPairedPeer = true
    @ObservationIgnored let table = RemoteChannelTable()
    @ObservationIgnored var link: RemoteLink?
    /// 当前连接启用了链路排队（`link-flow`）。诊断和测试用。
    var usesLinkFlow: Bool {
        guard let link else { return false }
        return link.queue.sync { link.usesLinkFlow }
    }
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var outcomeWaiter: CheckedContinuation<Void, Never>?
    /// 按会话 ID 等接入结果；`token` 认出是哪一次接入（超时只作废自己那一次）。
    @ObservationIgnored var attachWaiters: [UUID: (token: UUID, continuation: CheckedContinuation<UInt32, Error>)] = [:]
    /// 接入的先后：正看着的标签先发，没人看的排队（`RemoteAttachScheduler`）。排着队的按 token 等放行。
    @ObservationIgnored var attachScheduler = RemoteAttachScheduler()
    @ObservationIgnored var queuedAttachSends: [UUID: CheckedContinuation<Void, Error>] = [:]
    /// 这条连接上接入的耗时（落盘日志，`RemoteAttachTally`）。
    @ObservationIgnored var attachTally = RemoteAttachTally()
    @ObservationIgnored var desktopWaiters: [UUID: CheckedContinuation<(UInt32, RemoteDesktopInfo), Error>] = [:]
    @ObservationIgnored var localShellWaiters: [UUID: CheckedContinuation<UUID, Error>] = [:]
    @ObservationIgnored private var codeTabActionWaiters: [UUID: CheckedContinuation<UUID, Error>] = [:]
    @ObservationIgnored private var agentWaiters: [UUID: CheckedContinuation<RemoteAgentReply, Error>] = [:]
    /// 那台 Mac 上的 `agentd`（`AgentdRemoteLink`）。第一次用时建。
    @ObservationIgnored private(set) lazy var agentLink = Self.makeAgentLink(for: self)
    /// 经那台 Mac 用的 SSH 主机上的 `agentd`，按主机。
    @ObservationIgnored private var serverAgentLinks: [UUID: AgentdRemoteLink] = [:]

    func agentLink(server: UUID) -> AgentdRemoteLink {
        if let link = serverAgentLinks[server] { return link }
        let link = Self.makeAgentLink(for: self, server: server)
        serverAgentLinks[server] = link
        return link
    }
    @ObservationIgnored private var consoleWaiters: [UUID: CheckedContinuation<RemoteConsoleReply, Error>] = [:]
    /// 取控制台聊天等 Mac 回复的上限（测试改短）。比 Mac 上远控进程等 App 的 30 秒长：App 不在时它会回原因。
    @ObservationIgnored var consoleReplyLimit: Duration = .seconds(45)
    @ObservationIgnored var workspaceWaiters: [UUID: CheckedContinuation<RemoteLocalWorkspaces?, Never>] = [:]
    @ObservationIgnored var imageWaiters: [UUID: CheckedContinuation<RemoteTerminalImageResult, Error>] = [:]
    @ObservationIgnored var vouchWaiters: [UUID: CheckedContinuation<RemoteVouchResult, Error>] = [:]
    @ObservationIgnored var windowListWaiters: [UUID: CheckedContinuation<RemoteDesktopWindowList, Error>] = [:]
    @ObservationIgnored var appListWaiters: [UUID: CheckedContinuation<RemoteDesktopAppList, Error>] = [:]
    @ObservationIgnored var appLaunchWaiters: [UUID: CheckedContinuation<RemoteDesktopAppLaunchResult, Error>] = [:]
    @ObservationIgnored var revokeWaiters: [UUID: CheckedContinuation<RemoteSiblingRevokeResult, Error>] = [:]
    /// 程序的屏幕会话（computer use）：等开好的、等回复的，和此刻开着的会话通道。
    @ObservationIgnored var computerUseOpenWaiters: [UUID: CheckedContinuation<(UInt32, RemoteComputerUseInfo), Error>] = [:]
    @ObservationIgnored var computerUseWaiters: [UUID: (channel: UInt32, continuation: CheckedContinuation<(RemoteComputerUseReply, Data?), Error>)] = [:]
    @ObservationIgnored var computerUseChannels: Set<UInt32> = []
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
    @ObservationIgnored var peer: RemoteHello?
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

    /// 握手里报给那台 Mac 的能力。测试换成旧版的。
    var localFeatures = RemoteConstants.localFeatures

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
    /// 指明了走哪个有线网口的地址。只说「走有线」（`requiredInterfaceType`）不够：有好几个有线网口时（雷电桥之外常常还有
    /// 两三个）系统一个都不选，连接永远停在 preparing，2026-12-22 真机每次都这样白等到超时。
    @ObservationIgnored private var wiredEndpoint: NWEndpoint?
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
                      preferWiredLocalNetwork: Bool = false, wiredEndpoint: NWEndpoint? = nil, internetDialer: InternetDialer?) {
        let gainedCustom = customEndpoint != nil && self.customEndpoint != customEndpoint
        self.customEndpoint = customEndpoint
        let gainedRoute = (self.endpoint == nil && endpoint != nil) || (self.internetDialer == nil && internetDialer != nil)
        self.endpoint = endpoint
        // 有线接口上重新看到这台 Mac（之前没看到）：算一次路径变化，冷却作废。
        if preferWiredLocalNetwork, !self.preferWiredLocalNetwork { wiredFailedAt = nil }
        self.preferWiredLocalNetwork = preferWiredLocalNetwork
        self.wiredEndpoint = wiredEndpoint
        self.internetDialer = internetDialer
        if gainedRoute || gainedCustom { retryGate.kick() }
        returnToLocalNetworkIfPossible()
    }

    // MARK: - 换到更好的路（公网 → 局域网 → 有线 / 雷电）

    /// 局域网里又看到这台 Mac 之后，先等多久再动（Wi-Fi 刚连上时 Bonjour 先到、路还没通）。
    @ObservationIgnored var localReturnSettle: Duration = .seconds(1)
    /// 试不通、正在传东西、或切过去又掉回公网时，隔多久再试；每次翻倍，封顶 `localReturnMaxDelay`。
    @ObservationIgnored var localReturnRetry: Duration = .seconds(5)
    nonisolated static let localReturnMaxDelay: Duration = .seconds(300)
    @ObservationIgnored private var localReturnTask: Task<Void, Never>?
    /// 上次为了回局域网主动断开的时刻与当时的间隔：很快又落回公网（局域网握手不成），下次等更久，不来回跳。
    @ObservationIgnored private var localReturnBackoff: Duration?

    /// 这条连接是指明走有线拨通的。
    @ObservationIgnored private var dialedWired = false
    /// 此刻断开重连会打断人的（键鼠正借过来用着、开着借来的窗口）：先不换路。
    @ObservationIgnored var holdsRoute: (@MainActor () -> Bool)?

    /// 连着公网，或者连着 Wi-Fi 而有线（雷电桥）上也看得到它。
    private var hasBetterRoute: Bool {
        guard state == .connected, endpoint != nil, let path else { return false }
        return path.isInternet || prefersWiredNow
    }

    private var prefersWiredNow: Bool {
        preferWiredLocalNetwork && path == .localNetwork && !dialedWired && link?.isWired != true
    }

    /// 连着公网（中继、打洞、自定义地址）而局域网里找得到这台 Mac：探通了就断开重连，重连先走局域网。
    /// 连着 Wi-Fi 而雷电桥上看得到它时同理：2026-12-22 真机，对面刚重启、雷电口上还没应答，有线试连超时后退到 Wi-Fi，
    /// 就一直用着——来回中位 24 ms、常到 60 ms 以上（雷电 0.4 ms），跨屏鼠标一顿一顿的。
    ///
    /// 不这么做的话，外出时建的中继连接回到家里还一直用着：2026-12-17 真机，手机从 4G 切回 Wi-Fi 后重新打开桌面，
    /// 仍绕公网，1 Mbps、往返 500 ms 以上。
    private func returnToLocalNetworkIfPossible() {
        guard localReturnTask == nil, hasBetterRoute else { return }
        localReturnTask = Task { [weak self] in
            await self?.returnToLocalNetwork()
            self?.localReturnTask = nil
        }
    }

    private func returnToLocalNetwork() async {
        var delay = localReturnBackoff ?? localReturnSettle
        while true {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, hasBetterRoute, let endpoint, let current = link else { return }
            if holdsRoute?() == true {
                delay = localReturnRetry
                continue
            }
            let wired = prefersWiredNow
            // 传文件、跑命令、AI 操作屏幕时不断：它们不会自己接回去。
            let isIdle = fileWaiters.isIdle && computerUseWaiters.isEmpty
            if isIdle, await reaches(endpoint, wired: wired), link === current, hasBetterRoute,
               fileWaiters.isIdle, computerUseWaiters.isEmpty, holdsRoute?() != true {
                localReturnBackoff = min(max(delay, localReturnRetry) * 4, Self.localReturnMaxDelay)
                AppLogger.notice(wired ? "远控：\(self.macName) 在有线 / 雷电上连得通了，从 \(current.interfaceName ?? "Wi-Fi") 换过去"
                                 : "远控：局域网里又找到了 \(self.macName)，从\(self.path?.label ?? "公网")换回局域网", category: RemoteLog.category)
                wiredFailedAt = nil
                current.close()
                return
            }
            delay = min(max(delay, localReturnRetry / 2) * 2, Self.localReturnMaxDelay)
        }
    }

    private func localTransport(to endpoint: NWEndpoint, required: NWInterface.InterfaceType?) -> any RemoteTransport {
        if let localTransportFactory { return localTransportFactory(endpoint, required) }
        if required != nil, let wiredEndpoint {
            return RemoteNWTransport(connection: NWConnection(to: wiredEndpoint, using: RemoteLink.parameters()))
        }
        return RemoteNWTransport(connection: NWConnection(to: endpoint, using: RemoteLink.parameters(requiredInterfaceType: required)))
    }

    /// 局域网那个地址此刻真连得上（只建 TCP，不握手）。
    private func reaches(_ endpoint: NWEndpoint, wired: Bool) async -> Bool {
        let transport = localTransport(to: endpoint, required: wired ? .wiredEthernet : nil)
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
    /// `quietly`：不是用户点的（看系统监控）。那台 Mac 已经不认得本机、要人审批时就作罢，不让审批框一直挂在那边；
    /// 也不让它为此叫醒显示器。
    func connect(quietly: Bool = false) async {
        if state == .connected { return }
        if connectTask == nil {
            connectsQuietly = quietly
            connectTask = Task { await runConnect() }
        } else if !quietly {
            connectsQuietly = false
        }
        await connectTask?.value
    }

    /// 这次建连只有 `connect(quietly: true)` 在等。
    @ObservationIgnored private var connectsQuietly = false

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
                let transport = localTransport(to: target, required: requiredInterface)
                let dialed = RemoteDialedPath(transport: transport, handshakeKeys: nil, path: route)
                let limit: Duration = requiredInterface != nil
                    ? wiredLocalNetworkLimit
                    : (local ? localNetworkLimit : Duration.seconds(6))
                await attempt(dialed, isWired: requiredInterface != nil, trace: trace, establishLimit: hasFallback ? limit : nil)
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

    private func attempt(_ dialed: RemoteDialedPath, isWired: Bool = false, trace: RemoteConnectTrace, establishLimit: Duration?) async {
        let link = RemoteLink(transport: dialed.transport)
        // 上一条连接没经 `linkClosed` 收尾（建连途中被换掉）时，排在它上面的接入别挂着。
        dropQueuedAttaches()
        _ = attachTally.reset()
        self.link = link
        path = dialed.path
        roundTripMillis = nil
        handshakeDone = false
        dialedWired = isWired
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
            if dialed.path != .customAddress, let activeToken = pairingToken ?? persistentPairingToken, let expectedPeer {
                proof = RemotePairingInvitation.proof(token: activeToken, phoneKey: phoneKey, macKey: expectedPeer.publicKey)
            }
            var features = localFeatures
            if dialed.path != .localNetwork {
                features = RemoteFeature.strippingNonLocalScreenBridgeFeatures(features)
            }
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
                                    terminalEngine: TerminalEngineVersion.current,
                                    quiet: connectsQuietly ? true : nil)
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

    func finishPong(token: Int?, millis: Double?) {
        guard let waiter = pongWaiter, token == nil || waiter.token == token else { return }
        pongWaiter = nil
        waiter.continuation.resume(returning: millis)
    }
    /// `state == .failed` 时这次失败是否重试也没用。false = 网络问题，调用方可以退避重试。
    @ObservationIgnored private var failureIsPermanent = false

    /// 连接没成功时该抛给调用方的错误。
    var connectionFailure: Error {
        guard case .failed(let message) = state else { return RemoteProtocolError.closed }
        return failureIsPermanent ? RemoteAttachError.rejected(message) : RemoteAttachError.unreachable(message)
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    func handlePairing(_ pairing: RemotePairingState) {
        // 这边已经判了失败（比如连上的不是要找的那台 Mac）：Mac 在那之前发出的配对结果还在路上，不能把状态改回去。
        guard !isFailed else { return }
        switch pairing {
        case .trusted, .approved:
            if persistsPairedPeer, let peer {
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
            if !hasBetterRoute { localReturnBackoff = nil }
            returnToLocalNetworkIfPossible()
            link?.startHeartbeat(heartbeat)
            if wantsWindowTopology, supportsWindowTopology {
                link?.send(RemoteMessage(.desktopWindowTopologySubscribe,
                                         payload: RemoteJSON.encode(RemoteDesktopWindowTopologySubscribe(enabled: true))))
            }
            if systemStatsWatchers > 0 { sendSystemStatsSubscription() }
            resumeOutcome()
            // 一个标签把连接接回来了：同一台 Mac 的其它标签与桌面流还睡在各自的退避里（没人看的最长一分钟），
            // 叫醒它们在这条现成的连接上接入，不必各自再等、再建连。
            retryGate.kick()
        case .awaitingApproval:
            state = .awaitingApproval(pendingCode)
            if connectsQuietly { link?.close(RemoteProtocolError.notPaired) }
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

    func linkClosed(_ closedLink: RemoteLink, error: Error?) {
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
        #if os(macOS)
        onScreenBridgeLinkClosed?()
        #endif
        onShareLinkClosed?()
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
        for (_, waiter) in agentWaiters { waiter.resume(throwing: RemoteProtocolError.closed) }
        agentWaiters.removeAll()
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
}
