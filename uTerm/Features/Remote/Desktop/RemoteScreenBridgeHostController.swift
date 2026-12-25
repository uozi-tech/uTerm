#if os(macOS)
import AppKit
import CoreGraphics
import Foundation

/// 跨屏拖拽窗口在被控端（源 Mac）的控制器，挂载在真实提供服务的 `RemoteHostServer` 上
///（遵守 `uTermRemoteHost` 与进程内回退「同源双跑」不变式）：
/// - 检测本机原生窗口拖向接缝：进入 48 pt 预热区发 `.approach` 并亮起边缘光带，越界后实时发 `.peek`，松手过界发
///   `.handoffCommit`、把原窗停泊到屏幕外角，记下原位（同时落盘，见 `RemoteScreenBridgeLedger`）；
/// - 响应对端的归还事件。只认确实借给**那台**对端的窗口，别的窗口号一律不理；
/// - 窗口不会丢在屏幕外：对端迟迟没开始看、断线、关掉跨屏或远程桌面、退出进程，都会把窗口放回原位；
/// - 把本机键鼠借给对端用（中继）：先问，对端回了「可以」才开始吞本机输入；对端不接受、没回话、中途没了动静就放开。
///
/// 监视系统输入的开销：没有连着的对端时什么都不装；连着但空闲时只看左键按下；按下之后才看拖动，查窗口表也只在
/// 窗口快到接缝时查；指针移动只在「推到边上就能切过去」（对端允许）或本机正被对端操作时才看。
@MainActor
final class RemoteScreenBridgeHostController {
    private weak var server: RemoteHostServer?
    private let system: RemoteScreenBridgeHostSystem
    /// 对端的键鼠往本机注入。远控进程的 XPC 端点直接调它，不经主线程。
    nonisolated let injector: RemoteScreenBridgeRelayInjector
    private(set) var configs: [String: RemoteScreenBridgeConfig]
    /// 配置经对端 94 号消息更新时通知外部（`RemoteHostAgentService` 写回 App；进程内直接同步 store）。
    var onConfigsPersisted: ((Data) -> Void)?
    /// 本机正被对端的键鼠操作，而坐在本机前的人动了键鼠（或远程桌面关了）：让 App 告诉对端停下。
    var onLocalTakeover: (() -> Void)?
    /// 不许用它的键鼠操作本机的 Mac。App 从 `RemoteScreenBridgeStore` 交来，对端改不了；nil = 还没送到。
    private var pointerBlocked: Set<UUID>?

    private struct Lent {
        let home: CGRect
        /// 等对端开始看它；等不到就收回。
        var deadline: Task<Void, Never>?
    }
    /// 借给各台对端、停泊在屏幕外角的窗口。
    private var lent: [UUID: [UInt32: Lent]] = [:]
    /// 正在由 `.returnCommit` 主动归还落位并前置的窗口号，防止并发 `.desktopStop` 覆盖其目标坐标。
    private(set) var returningWindows: Set<UInt32> = []

    // 按窗口号串行化所有停泊 / 露头 / 取消 / 归还落位，防止早发慢到的异步放置把已归还的窗口重新推回屏幕外。
    private var placementGeneration: [UInt32: UInt64] = [:]
    /// 排在最后的那个动作，后来的等它做完再开始。
    private var placementChain: [UInt32: (token: UInt64, finish: @MainActor () async -> Void)] = [:]
    private var lastPlacementToken: UInt64 = 0
    /// 正在 `.returnPeek` 露头中的窗口号（首次露头时提至最前，避免压在最大化前台窗下方）。
    private var peekingReturnWindows: Set<UInt32> = []
    // 归还露头防堆积：只执行最新坐标。
    private var pendingReturnPeek: (windowID: UInt32, frame: CGRect)?
    private var returnPeekRunning = false
    private var lastReturnSeq: [UInt32: UInt64] = [:]
    /// 刚通过 `.returnCommit` 归还的窗口守护记录：在通用控制过渡盾牌切换焦点后的短窗口内保证它稳居最顶层。
    private var recentlyReturnedWindow: (windowID: UInt32, pid: pid_t, until: ContinuousClock.Instant, generation: UInt64)?

    // 监视与光带
    private var pressMonitors: [Any] = []
    private var dragMonitors: [Any] = []
    private var moveMonitors: [Any] = []
    private var takeoverMonitors: [Any] = []
    private var stagedActivityMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var workspaceActivationObserver: NSObjectProtocol?
    private var glowPanel: RemoteScreenBridgeGlowPanel?

    /// 一条连着的接缝。几何与对端都定好了，逐事件处理时不查 `NSScreen`、不遍历连接。
    private struct Seam {
        let peerID: UUID
        let edge: RemoteScreenEdge
        let screen: RemoteScreenBounds
        let peerBounds: RemoteScreenBounds
        let alignmentOffset: Double
        let acceptsPointer: Bool
    }
    private var seams: [Seam] = []

    /// 把本机键鼠借给对端用的这一次。
    private final class Relay {
        let session: UInt32
        let peerID: UUID
        let connectionID: UUID
        let edge: RemoteScreenEdge
        let seamFrame: CGRect
        /// 开始时指针在哪儿。
        let anchor: CGPoint
        /// 空手推到边上触发的（不是交接窗口时带起的）：等回话的工夫里指针走开了就不接管。
        let byPushing: Bool
        /// 左键按着，拖着本机的文件过去：对端答应后先把这次拖放接下来，再接管键鼠。
        let carriesFiles: Bool
        var catcher: (any RemoteScreenBridgeDropCatching)?
        var replyDeadline: Task<Void, Never>?
        var outbox: RemoteScreenBridgeRelayOutbox?
        var tap: (any RemoteScreenBridgeRelayTapping)?
        var activity: WorkActivity?
        /// 已经在吞本机键鼠。
        var isActive: Bool { tap != nil }

        init(session: UInt32, peerID: UUID, connectionID: UUID, edge: RemoteScreenEdge, seamFrame: CGRect,
             anchor: CGPoint, byPushing: Bool, carriesFiles: Bool) {
            self.carriesFiles = carriesFiles
            self.session = session
            self.peerID = peerID
            self.connectionID = connectionID
            self.edge = edge
            self.seamFrame = seamFrame
            self.anchor = anchor
            self.byPushing = byPushing
        }
    }
    private var relay: Relay?

    /// 本机正被对端的键鼠操作，它拖着本机的文件推回自己的屏幕。
    private final class FileReturn {
        let session = UInt32.random(in: 1...UInt32.max)
        let connection: RemoteHostConnection
        var catcher: (any RemoteScreenBridgeDropCatching)?
        /// 已经替对端松开左键了，等东西落进面板。
        var isArmed = false
        var deadline: Task<Void, Never>?
        init(_ connection: RemoteHostConnection) { self.connection = connection }
    }
    private var fileReturn: FileReturn?
    /// 刚被拒绝、没回话的对端：这之前推到边上不再问。只为不连珠炮似地问，用户还在推就得很快再试。
    private var relayRetryAfter: [UUID: ContinuousClock.Instant] = [:]
    /// 空手靠边切屏的防抖 / 超时门控（按对端独立追踪）。
    private var magicEdgeGates: [UUID: RemoteScreenBridgeGeometry.MagicEdgeGate] = [:]
    /// 问过系统、有辅助功能授权（授权在进程活着时不会没）。
    private var canCaptureInput = false
    private var shownNotices: [String: ContinuousClock.Instant] = [:]
    /// 本机此刻正被哪台对端的键鼠操作。
    private var remoteDrivenByPeerID: UUID?
    private var driveActivity: WorkActivity?
    private var localMotion: (distance: CGFloat, at: ContinuousClock.Instant) = (0, .now)
    private var wasAvailable: Bool?
    /// 锁屏、睡眠、切走用户的监听。第一次用到（键鼠要借出去、要被对端操作、指针拖到了对端屏上）才装。
    private var sessionWatch: AnyObject?
    /// 远程桌面关着时收到的布局，打开后补上。
    private var deferredSyncs: [UUID: RemoteScreenBridgeSync] = [:]

    // 进行中的单次原生窗口拖拽
    private struct Press {
        let at: CGPoint
        /// 按下时拖放剪贴板的版本号。
        let dragChange: Int
        /// 本次按下的 `mouseEventNumber`，用于给 macOS 27 窗口拖拽回撤帧成组。
        var mouseEventNumber: Int64? = nil
        var isResolved = false
        /// 拖着的是不是带得过去的文件或图。nil = 还没看，或系统的拖放还没开始。
        var carriesFiles: Bool?
        /// 顶着接缝往外推了多远。
        var push: CGFloat = 0
    }
    private struct ActiveDrag {
        let window: RemoteDesktopWindows.Entry
        let bundleID: String?
        /// 开始拖之前的位置。
        var home: CGRect
        /// 按下的那一点到认出窗口时指针已经走了多远：认出来时窗口最多跟着动了这么多。
        let travelled: CGPoint
        /// 起拖时光标相对窗口左上角的 CG 偏移，用于跨缝进入对端屏后保持 1:1 抓点与虚拟指针位置。
        let grabOffset: CGPoint
        var lastBounds: CGRect
        var confirmedMove = false
        var lastProbe: ContinuousClock.Instant?
        var virtualCursor = RemoteScreenBridgeGeometry.VirtualSeamCursorState()
        var target: Seam?
        var sentApproach = false
        var isPeeking = false
        var sequence: UInt64 = 0
        var lastPeekSentAt: ContinuousClock.Instant?
    }
    private var press: Press?
    private var activeDrag: ActiveDrag?
    /// 窗口在对端时截着本机的拖动。
    private var heldDrag: (any RemoteScreenBridgeRelayTapping)?
    private var releaseWatch: Task<Void, Never>?

    init(server: RemoteHostServer, system: RemoteScreenBridgeHostSystem = .live,
         injector: RemoteScreenBridgeRelayInjector = RemoteScreenBridgeRelayInjector()) {
        self.server = server
        self.system = system
        self.injector = injector
        configs = RemoteScreenBridgeStore.shared.configs
    }

    /// 关掉远程桌面就等于关掉跨屏：收发都停。
    private var isAvailable: Bool {
        guard let server else { return false }
        return server.isRunning && server.desktopEnvironment.isEnabled()
    }

    /// 和这台对端的跨屏两边都开着。
    func isActive(with peerID: UUID) -> Bool { isAvailable && config(for: peerID).isActive }

    private func config(for peerID: UUID) -> RemoteScreenBridgeConfig {
        configs[peerID.uuidString] ?? RemoteScreenBridgeConfig()
    }

    // MARK: - 起停

    /// 上次进程没来得及放回去的窗口：还停在屏幕外的挪回原位。
    func recoverParkedWindows() {
        let screens = system.screens()
        // 正在归还的自己会落位，别抢在前头把它放到别处。
        let staged = allStagedWindowIDs.union(returningWindows)
        for record in system.ledger.records where !staged.contains(record.windowID) {
            guard let window = system.window(record.windowID), window.pid == record.pid, window.app == record.app,
                  !RemoteScreenBridgeGeometry.isReachable(window.bounds, on: screens.map(\.frame)) else {
                system.ledger.forget([record.windowID])
                continue
            }
            AppLogger.notice("跨屏：找回上次没归还的窗口（\(record.app)）", category: RemoteLog.category)
            bringHome(record.windowID, to: record.home, peerID: nil, raises: false)
        }
    }

    /// 服务停了（关掉远程控制、进程要退）。窗口在这里当场放回去，不留给异步任务：远控进程随后 0.3 秒就退出。
    func stop() {
        uninstallMonitors()
        hideGlow()
        stopRelay(notifyPeer: false)
        dropFileReturn(tellsPeer: false)
        injector.end(cancelsDrag: isDraggingContent)
        remoteDrivenByPeerID = nil
        sessionWatch = nil
        seams.removeAll()
        magicEdgeGates.removeAll()
        press = nil
        activeDrag = nil
        releaseWatch?.cancel()
        system.cursorHider.forceReset()
        letPointerGo()
        peekingReturnWindows.removeAll()
        lastReturnSeq.removeAll()
        recentlyReturnedWindow = nil
        deferredSyncs.removeAll()

        let homes = lent.values.reduce(into: [UInt32: CGRect]()) { all, windows in
            all.merge(windows.mapValues(\.home)) { first, _ in first }
        }
        for window in lent.values.flatMap(\.values) { window.deadline?.cancel() }
        lent.removeAll()
        reconcileStagedActivityMonitor()
        guard !homes.isEmpty else { return }
        let screens = system.screens()
        let targets = homes.mapValues { RemoteScreenBridgeGeometry.reachableFrame($0, on: screens) }
        let restored = system.placeNow(targets, Self.exitRestoreLimit)
        // 还有停泊动作在路上的先不划掉：它可能晚一步又把窗口推出去，下面排在它后面再放一次。
        system.ledger.forget(restored.filter { placementChain[$0] == nil })
        for (id, frame) in targets { bringHome(id, to: frame, peerID: nil, raises: false) }
    }

    static let exitRestoreLimit: TimeInterval = 1.5

    /// 「允许远程桌面」开关变了。
    func desktopAvailabilityChanged() {
        let available = isAvailable
        guard available != wasAvailable else { return }
        wasAvailable = available
        if available {
            let syncs = deferredSyncs
            deferredSyncs.removeAll()
            for connection in server?.connections.values.filter(\.peerSupportsScreenBridge) ?? [] {
                if let sync = syncs[connection.id] {
                    handleIncomingSync(sync, from: connection)
                } else {
                    handleConnectionAuthorized(connection)
                }
            }
        } else {
            stopRelay(notifyPeer: true)
            endRemoteDrive(tellsPeer: true)
            recallWindows(for: nil, notifyPeer: true)
        }
        reconcileMonitoring()
    }

    // MARK: - 配置与连接

    func replacePointerBlocked(_ peers: Set<UUID>) {
        pointerBlocked = peers
        if let driver = remoteDrivenByPeerID, peers.contains(driver) { endRemoteDrive(tellsPeer: true) }
    }

    func replaceConfigs(from data: Data, broadcast: Bool) {
        guard let decoded = try? JSONDecoder().decode([String: RemoteScreenBridgeConfig].self, from: data) else { return }
        let previous = configs
        configs = decoded
        for (key, old) in previous where old.isActive && decoded[key]?.isActive == false {
            if let peerID = UUID(uuidString: key) { shutDown(peerID) }
        }
        reconcileMonitoring()
        guard broadcast, isAvailable else { return }
        for (key, config) in decoded where previous[key] != config {
            if let peerID = UUID(uuidString: key), let connection = activeConnection(for: peerID) {
                sendSync(to: connection, config: config, isGeometryReply: false)
            }
        }
    }

    /// 和这台对端的跨屏关了（哪边关的都一样）：两个方向都停，借出的窗口收回。
    private func shutDown(_ peerID: UUID) {
        if relay?.peerID == peerID { stopRelay(notifyPeer: true) }
        if remoteDrivenByPeerID == peerID { endRemoteDrive(tellsPeer: true) }
        recallWindows(for: peerID, notifyPeer: true)
        connections(for: peerID).forEach { $0.shareGateChanged() }
    }

    func handleConnectionAuthorized(_ connection: RemoteHostConnection) {
        guard isAvailable, let peerID = connection.peerID, connection.peerSupportsScreenBridge else { return }
        reconcileMonitoring()
        sendSync(to: connection, config: config(for: peerID), isGeometryReply: true)
    }

    func handleConnectionClosed(_ connection: RemoteHostConnection) {
        deferredSyncs[connection.id] = nil
        guard let peerID = connection.peerID else { return }
        if relay?.connectionID == connection.id { stopRelay(notifyPeer: false) }
        if fileReturn?.connection === connection { dropFileReturn(tellsPeer: false) }
        // 同一台 Mac 常常不止一条连接（协调器的长连、设备组探针、网络诊断）：都断了才算它走了。
        if connections(for: peerID).isEmpty {
            if activeDrag?.target?.peerID == peerID { abandonDrag() }
            if remoteDrivenByPeerID == peerID { endRemoteDrive(tellsPeer: true) }
            recallWindows(for: peerID, notifyPeer: false)
        }
        reconcileMonitoring()
    }

    func handleIncomingSync(_ sync: RemoteScreenBridgeSync, from connection: RemoteHostConnection) {
        guard let peerID = connection.peerID, let server else { return }
        if let accepts = sync.acceptsPointer { connection.screenBridgeAcceptsPointer = accepts }
        guard isAvailable else {
            deferredSyncs[connection.id] = sync
            return
        }
        let previous = config(for: peerID)
        let merged = sync.mirroredConfig(
            previous: previous, peerWinsTie: RemoteScreenBridgeConfig.peerWinsTie(local: server.localID, peer: peerID))
        if merged != configs[peerID.uuidString] {
            configs[peerID.uuidString] = merged
            if let encoded = try? JSONEncoder().encode(configs) { onConfigsPersisted?(encoded) }
        }
        if previous.isActive, !merged.isActive { shutDown(peerID) }
        reconcileMonitoring()
        if !sync.isGeometryReply { sendSync(to: connection, config: merged, isGeometryReply: true) }
    }

    private func enabledConnectedPeers() -> [(peerID: UUID, connection: RemoteHostConnection, config: RemoteScreenBridgeConfig)] {
        guard isAvailable, let server else { return [] }
        // 同一台对端 Mac 可能同时存在设备组快通道探针连接与 `RemoteScreenBridgeCoordinator` 主连接：
        // 按 peerID 归并，每个对端只挑出最合适的一条连接（优先已完成 94 号同步的主连接，避免事件发给无回调的快通道）。
        var bestByPeer: [UUID: (connection: RemoteHostConnection, config: RemoteScreenBridgeConfig)] = [:]
        for conn in server.connections.values where !conn.isClosed && conn.peerSupportsScreenBridge {
            guard let pid = conn.peerID else { continue }
            let cfg = config(for: pid)
            guard cfg.isActive else { continue }
            if let existing = bestByPeer[pid], !Self.prefersBridgeConnection(conn, over: existing.connection) { continue }
            bestByPeer[pid] = (conn, cfg)
        }
        var result = bestByPeer.map { (peerID: $0.key, connection: $0.value.connection, config: $0.value.config) }
        // 多台局域网 Mac 同边冲突时：优先走已完成同步且雷电 RDMA 激活的连接，其次取最近显式调整过布局的对端。
        result.sort { lhs, rhs in
            if lhs.connection.hasScreenBridgeSync != rhs.connection.hasScreenBridgeSync {
                return lhs.connection.hasScreenBridgeSync
            }
            if lhs.connection.isRDMAActive != rhs.connection.isRDMAActive {
                return lhs.connection.isRDMAActive
            }
            if lhs.config.updatedAtMillis != rhs.config.updatedAtMillis {
                return lhs.config.updatedAtMillis > rhs.config.updatedAtMillis
            }
            return (lhs.connection.authorizedAt ?? .distantPast) > (rhs.connection.authorizedAt ?? .distantPast)
        }
        return result
    }

    /// 同设备多连接择优：已完成 94 号 `screenBridgeSync` 的协调器连接 > 上次接成了键鼠的 > 非静默连接 > RDMA 活跃连接 > 最近认证连接。
    static func prefersBridgeConnection(_ candidate: RemoteHostConnection, over existing: RemoteHostConnection) -> Bool {
        if candidate.hasScreenBridgeSync != existing.hasScreenBridgeSync {
            return candidate.hasScreenBridgeSync
        }
        if candidate.screenBridgeFailedRelay != existing.screenBridgeFailedRelay {
            return existing.screenBridgeFailedRelay
        }
        if candidate.isQuiet != existing.isQuiet {
            return !candidate.isQuiet
        }
        if candidate.isRDMAActive != existing.isRDMAActive {
            return candidate.isRDMAActive
        }
        return (candidate.authorizedAt ?? .distantPast) > (existing.authorizedAt ?? .distantPast)
    }

    private func connections(for peerID: UUID) -> [RemoteHostConnection] {
        guard let server else { return [] }
        return server.connections.values.filter { !$0.isClosed && $0.peerID == peerID && $0.peerSupportsScreenBridge }
    }

    private func activeConnection(for peerID: UUID) -> RemoteHostConnection? {
        connections(for: peerID).reduce(nil as RemoteHostConnection?) { best, candidate in
            guard let best else { return candidate }
            return Self.prefersBridgeConnection(candidate, over: best) ? candidate : best
        }
    }

    private func sendSync(to connection: RemoteHostConnection, config: RemoteScreenBridgeConfig, isGeometryReply: Bool) {
        let screens = system.screens()
        let seam = RemoteScreenBridgeGeometry.seamScreen(for: config.peerEdge, in: screens)
            ?? RemoteScreenBounds.normalized(width: 1512, height: 982, visibleRect: CGRect(x: 0, y: 32, width: 1512, height: 950))
        connection.sendScreenBridgeSync(RemoteScreenBridgeSync(
            enabled: config.enabled, peerEdge: config.peerEdge, alignmentOffset: config.alignmentOffset,
            seamScreenWidth: seam.frame.width, seamScreenHeight: seam.frame.height,
            seamVisibleRect: seam.normalizedVisibleRect, updatedAtMillis: config.updatedAtMillis,
            isGeometryReply: isGeometryReply))
    }

    private func screensChanged() {
        reconcileMonitoring()
        for (_, connection, config) in enabledConnectedPeers() {
            sendSync(to: connection, config: config, isGeometryReply: true)
        }
    }

    // MARK: - 借出的窗口

    var allStagedWindowIDs: Set<UInt32> { lent.values.reduce(into: []) { $0.formUnion($1.keys) } }

    /// 借给 `peerID` 的窗口的原位；没借给它返回 nil。
    func homeFrame(for windowID: UInt32, peerID: UUID?) -> CGRect? {
        peerID.flatMap { lent[$0]?[windowID]?.home }
    }

    private func lend(_ window: RemoteDesktopWindows.Entry, home: CGRect, to peerID: UUID) {
        let deadline = system.handoffDeadline
        let id = window.id
        lent[peerID, default: [:]][id] = Lent(home: home, deadline: Task { [weak self] in
            guard (try? await Task.sleep(for: deadline)) != nil else { return }
            self?.checkHandoffLanded(id, peerID: peerID)
        })
        // 上次归还留下的「停流时别管它」不能管到这一次。
        for connection in connections(for: peerID) { connection.suppressedRestoreWindowIDs.remove(id) }
        system.ledger.note(.init(windowID: id, pid: window.pid, app: window.app, home: home))
        reconcileStagedActivityMonitor()
    }

    /// 对端的代理窗没开起来、又没说一声（它那头崩了、版本不对）：窗口在两台 Mac 上都看不见，收回来。
    private func checkHandoffLanded(_ windowID: UInt32, peerID: UUID) {
        guard homeFrame(for: windowID, peerID: peerID) != nil,
              !connections(for: peerID).contains(where: { $0.hasActiveWindowStream(windowID: windowID) }) else { return }
        AppLogger.notice("跨屏：对端没有开始显示借出的窗口，收回", category: RemoteLog.category)
        let peer = activeConnection(for: peerID)
        peer?.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: windowID, phase: .recallAll, projectedFrame: .zero, sequence: 0))
        returnLent(windowID, peerID: peerID)
        if let name = peer?.peerName {
            notify(String(localized: "「\(name)」没能打开这个窗口，已放回这台 Mac。"), key: "handoff", every: .zero)
        }
    }

    private func takeBack(_ windowID: UInt32, peerID: UUID) -> CGRect? {
        guard let window = lent[peerID]?.removeValue(forKey: windowID) else { return nil }
        window.deadline?.cancel()
        if lent[peerID]?.isEmpty == true { lent[peerID] = nil }
        lastReturnSeq[windowID] = nil
        peekingReturnWindows.remove(windowID)
        if pendingReturnPeek?.windowID == windowID { pendingReturnPeek = nil }
        for connection in connections(for: peerID) where connection.hasActiveWindowStream(windowID: windowID) {
            connection.suppressDesktopWindowRestore(for: windowID)
        }
        reconcileStagedActivityMonitor()
        return window.home
    }

    private func returnLent(_ windowID: UInt32, peerID: UUID) {
        guard let home = takeBack(windowID, peerID: peerID) else { return }
        system.keepActive(windowID)
        bringHome(windowID, to: home, peerID: peerID)
    }

    /// 收回借给 `peerID`（nil = 所有对端）的窗口。
    func recallWindows(for peerID: UUID?, notifyPeer: Bool) {
        if notifyPeer { recoverParkedWindows() }
        for pid in peerID.map({ [$0] }) ?? Array(lent.keys) {
            if notifyPeer {
                activeConnection(for: pid)?.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                    windowID: 0, phase: .recallAll, projectedFrame: .zero, sequence: 0))
            }
            for windowID in lent[pid].map({ Array($0.keys) }) ?? [] { returnLent(windowID, peerID: pid) }
        }
    }

    /// 任一连接上的窗口桌面流停止时调用（例如对端直接关掉代理进程、点击返回或网络断开）：
    /// 若该窗口正借给它且尚未被 `.returnCommit` 接管，放回原位并前置。返回 true 表示窗口由这里管，别处不用再还原。
    @discardableResult
    func handleDesktopStreamStopped(windowID: UInt32, peerID: UUID?) -> Bool {
        if returningWindows.contains(windowID) { return true }
        guard let peerID, homeFrame(for: windowID, peerID: peerID) != nil else { return false }
        returnLent(windowID, peerID: peerID)
        return true
    }

    /// 把窗口放回 `frame`。放不回去（锁着屏，辅助功能改不动）交给服务端，解锁后再放；记录留到放回去为止。
    private func bringHome(_ windowID: UInt32, to frame: CGRect, peerID: UUID?, raises: Bool = true) {
        let target = RemoteScreenBridgeGeometry.reachableFrame(frame, on: system.screens())
        let generation = nextPlacementGeneration(for: windowID)
        enqueuePlacement(windowID: windowID, generation: generation) { [weak self] in
            guard let self else { return }
            await self.settle(windowID, at: target, peerID: peerID)
            if raises { await self.raise(windowID) }
        }
    }

    private func settle(_ windowID: UInt32, at frame: CGRect, peerID: UUID?) async {
        let placed = await system.place(windowID, frame, true)
        if let peerID {
            for connection in connections(for: peerID) { connection.notifyBridgedWindowMoved(windowID, bounds: frame) }
        }
        if placed || system.window(windowID) == nil {
            system.ledger.forget([windowID])
        } else {
            server?.restoreWindowLater(windowID, frame: frame)
        }
    }

    private func raise(_ windowID: UInt32) async {
        let raise = system.raise
        _ = await Task.detached(priority: .userInitiated) { raise(windowID) }.value
    }

    /// 新动作顶替还没轮到的旧动作。被顶替的归还不会再跑，「正在归还」随它一起作废。
    private func nextPlacementGeneration(for windowID: UInt32) -> UInt64 {
        let next = (placementGeneration[windowID] ?? 0) &+ 1
        placementGeneration[windowID] = next
        returningWindows.remove(windowID)
        return next
    }

    /// 排到这扇窗口前一个动作后面。轮到时已经被顶替就不做，返回 nil。
    @discardableResult
    private func enqueuePlacement<Result: Sendable>(windowID: UInt32, generation: UInt64,
                                                    work: @escaping @MainActor () async -> Result) -> Task<Result?, Never> {
        let previous = placementChain[windowID]?.finish
        lastPlacementToken &+= 1
        let token = lastPlacementToken
        let task = Task { @MainActor [weak self] () -> Result? in
            await previous?()
            guard let self else { return nil }
            defer { if self.placementChain[windowID]?.token == token { self.placementChain[windowID] = nil } }
            guard self.placementGeneration[windowID] == generation else { return nil }
            return await work()
        }
        placementChain[windowID] = (token, { _ = await task.value })
        return task
    }

    // MARK: - 接收对端归还 / 收回事件（Flow 2）与中继应答

    func handleIncomingDrag(_ event: RemoteScreenBridgeDragEvent, from connection: RemoteHostConnection) {
        guard isAvailable, let peerID = connection.peerID, config(for: peerID).isActive else { return }
        switch event.phase {
        case .returnPeek:
            guard let home = homeFrame(for: event.windowID, peerID: peerID), let seam = seamScreen(for: peerID),
                  event.sequence > lastReturnSeq[event.windowID] ?? 0 else { return }
            lastReturnSeq[event.windowID] = event.sequence
            system.keepActive(event.windowID)
            showPeekPointer(event.cursorOnPeer.map { onScreen($0, seam: seam.frame) }, from: peerID)
            scheduleReturnPeek(windowID: event.windowID, frame: localFrame(event.projectedFrame, seam: seam.frame, home: home))

        case .returnCancel:
            let wid = event.windowID
            guard homeFrame(for: wid, peerID: peerID) != nil else { return }
            peekingReturnWindows.remove(wid)
            if pendingReturnPeek?.windowID == wid { pendingReturnPeek = nil }
            // 代理那头每次拖动都从头计数，留着上次的号会把下一次的露头都当成旧的丢掉。
            lastReturnSeq[wid] = nil
            system.cursorHider.setInboundPeekCursorVisible(false)
            park(wid, peerID: peerID, edge: config(for: peerID).peerEdge)

        case .returnCommit:
            commitReturn(event, from: peerID)

        case .recallAll:
            if event.windowID != 0 {
                returnLent(event.windowID, peerID: peerID)
            } else {
                recallWindows(for: peerID, notifyPeer: false)
            }

        case .pointerRelayAccept:
            acceptRelay(session: event.relaySession, on: connection)

        case .pointerRelayAlive:
            guard let relay, relay.connectionID == connection.id, relay.session == event.relaySession else { return }
            relay.outbox?.acknowledge(UInt32(truncatingIfNeeded: event.sequence))

        case .pointerRelayStop:
            guard let relay, relay.peerID == peerID, event.relaySession == nil || event.relaySession == relay.session else { return }
            system.cursorHider.setInboundPeekCursorVisible(false)
            stopRelay(notifyPeer: false, reenterAt: event.cursorOnPeer)
            if let refusal = event.relayRefusal {
                relayRefused(RemoteScreenBridgeRelayRefusal(rawValue: refusal) ?? .unavailable, by: connection, seam: relay.seamFrame)
            }

        case .fileReturnReady:
            if let fileReturn, fileReturn.connection === connection, fileReturn.session == event.relaySession { catchReturningFiles(fileReturn) }

        case .fileReturnStop:
            if let fileReturn, fileReturn.connection === connection, fileReturn.session == event.relaySession { dropFileReturn(tellsPeer: false) }

        case .approach, .peek, .handoffCommit, .cancelOutbound, .pointerRelayStart, .fileReturnStart, .fileReturnGo:
            // 这些是源端发给目标端的，不经这条路。
            break
        }
    }

    private func seamScreen(for peerID: UUID) -> RemoteScreenBounds? {
        RemoteScreenBridgeGeometry.seamScreen(for: config(for: peerID).peerEdge, in: system.screens())
    }

    /// 对端报来的投影框换成本机坐标。大小不超过这块屏和窗口原来的大小里较大的那个。
    private func localFrame(_ projected: CGRect, seam: CGRect, home: CGRect) -> CGRect {
        CGRect(x: projected.minX + seam.minX, y: projected.minY + seam.minY,
               width: min(projected.width, max(seam.width, home.width)),
               height: min(projected.height, max(seam.height, home.height)))
    }

    private func onScreen(_ point: CGPoint, seam: CGRect) -> CGPoint {
        let inner = seam.insetBy(dx: 1, dy: 1)
        return CGPoint(x: min(max(seam.minX + point.x, inner.minX), inner.maxX),
                       y: min(max(seam.minY + point.y, inner.minY), inner.maxY))
    }

    /// 用户没关掉它的键鼠。名单还没从 App 送到时不算允许：里面可能正好有它。
    private func allowsPointer(_ peerID: UUID) -> Bool { pointerBlocked.map { !$0.contains(peerID) } ?? false }

    /// 对端能不能动本机的指针：用户允许过它，或者此刻握着的正是本机的鼠标（本机键鼠借给它用着）。
    private func mayMovePointer(_ peerID: UUID) -> Bool {
        allowsPointer(peerID) || relay.map { $0.isActive && $0.peerID == peerID } ?? false
    }

    private func showPeekPointer(_ point: CGPoint?, from peerID: UUID) {
        guard let point, mayMovePointer(peerID) else { return system.cursorHider.setInboundPeekCursorVisible(false) }
        system.cursorHider.setInboundPeekCursorVisible(true)
        system.warpPointer(point)
    }

    private func park(_ windowID: UInt32, peerID: UUID, edge: RemoteScreenEdge) {
        let pid = system.window(windowID)?.pid ?? 0
        let generation = nextPlacementGeneration(for: windowID)
        enqueuePlacement(windowID: windowID, generation: generation) { [weak self] in
            guard let self, self.homeFrame(for: windowID, peerID: peerID) != nil else { return }
            guard await self.system.park(windowID, edge) else { return }
            for connection in self.connections(for: peerID) { connection.notifyBridgedWindowMoved(windowID) }
            if pid > 0 { self.system.yieldFocus(windowID, pid, self.allStagedWindowIDs) }
            // 不占着 `placementChain` 等 60 ms：立即放行后续露头/归还，延迟补发焦点在独立 Task 中进行。
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, self.placementGeneration[windowID] == generation,
                      self.homeFrame(for: windowID, peerID: peerID) != nil else { return }
                for connection in self.connections(for: peerID) { connection.reprimeBridgedWindowFocus(windowID) }
            }
        }
    }

    /// 对端改了代理窗大小：停泊着的真窗口跟着改。返回改完它在哪儿；nil = 没改，或改完时它已经不归停泊管（正在归还、露头）。
    /// 和停泊、归还排同一条队，不顶替它们：晚一步落下的改动不会把还回来的窗口又推到屏幕外。
    func resizeParkedWindow(_ windowID: UInt32, to size: CGSize, peerID: UUID) async -> CGRect? {
        let generation = placementGeneration[windowID] ?? 0
        let resized = await enqueuePlacement(windowID: windowID, generation: generation) { [weak self] () -> CGRect? in
            guard let self, self.homeFrame(for: windowID, peerID: peerID) != nil, !self.peekingReturnWindows.contains(windowID)
            else { return nil }
            return await self.system.resizeParked(windowID, size, self.config(for: peerID).peerEdge)
        }.value
        return placementGeneration[windowID] ?? 0 == generation ? resized ?? nil : nil
    }

    private func commitReturn(_ event: RemoteScreenBridgeDragEvent, from peerID: UUID) {
        let wid = event.windowID
        guard let home = takeBack(wid, peerID: peerID) else { return }
        system.keepActive(wid)
        let config = config(for: peerID)
        var landing = home
        var pointer: CGPoint?
        if let seam = seamScreen(for: peerID), event.projectedFrame.width >= 160, event.projectedFrame.height >= 120 {
            let projected = localFrame(event.projectedFrame, seam: seam.frame, home: home)
            landing = RemoteScreenBridgeGeometry.settledLandingFrame(
                projected: projected, enteringFrom: config.peerEdge, targetVisible: seam.visibleFrame)
            pointer = event.cursorOnPeer.map {
                RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(
                    CGPoint(x: seam.frame.minX + $0.x + landing.minX - projected.minX,
                            y: seam.frame.minY + $0.y + landing.minY - projected.minY),
                    in: seam.frame, seamEdge: config.peerEdge, minSeamInset: 4)
            }
        }
        landing = RemoteScreenBridgeGeometry.reachableFrame(landing, on: system.screens())
        let movesPointer = mayMovePointer(peerID)
        system.cursorHider.setInboundPeekCursorVisible(false)
        if relay?.peerID == peerID { stopRelay(notifyPeer: true) }
        if let pointer, movesPointer { system.warpPointer(pointer) }

        let generation = nextPlacementGeneration(for: wid)
        recentlyReturnedWindow = (wid, system.window(wid)?.pid ?? 0, .now + .seconds(2.5), generation)
        returningWindows.insert(wid)
        enqueuePlacement(windowID: wid, generation: generation) { [weak self] in
            guard let self else { return }
            defer { if self.placementGeneration[wid] == generation { self.returningWindows.remove(wid) } }
            await self.settle(wid, at: landing, peerID: peerID)
            await self.raise(wid)
            // 等待并发 `.desktopStop` 与通用控制焦点过渡后再补复核两次，确保归还窗口稳居 Z 序最顶层。
            for delay in [90, 240] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard await self.keepOnTop(wid, generation: generation) else { return }
            }
        }
    }

    /// 返回 false：窗口不再归这次归还管（又被拖走、守护期过了）。
    private func keepOnTop(_ windowID: UInt32, generation: UInt64) async -> Bool {
        guard placementGeneration[windowID] == generation, recentlyReturnedWindow?.windowID == windowID else { return false }
        let isTopmost = system.isTopmost
        if await !Task.detached(priority: .userInitiated, operation: { isTopmost(windowID) }).value { await raise(windowID) }
        return true
    }

    private func scheduleReturnPeek(windowID: UInt32, frame: CGRect) {
        pendingReturnPeek = (windowID, frame)
        guard !returnPeekRunning else { return }
        returnPeekRunning = true
        Task { [weak self] in
            while let self, let next = self.pendingReturnPeek {
                self.pendingReturnPeek = nil
                guard !self.returningWindows.contains(next.windowID) else { continue }
                let generation = self.nextPlacementGeneration(for: next.windowID)
                _ = await self.enqueuePlacement(windowID: next.windowID, generation: generation) { [weak self] in
                    guard let self else { return }
                    _ = await self.system.place(next.windowID, next.frame, false)
                    // 落位期间可能已经松手归还或取消：那时不归露头管了。
                    guard self.placementGeneration[next.windowID] == generation,
                          self.peekingReturnWindows.insert(next.windowID).inserted else { return }
                    let raise = self.system.raiseWithoutActivating
                    Task.detached(priority: .userInitiated) { _ = raise(next.windowID) }
                }.value
            }
            self?.returnPeekRunning = false
        }
    }

    private func reassertRecentlyReturnedWindow() {
        guard let record = recentlyReturnedWindow else { return }
        guard ContinuousClock.now < record.until, placementGeneration[record.windowID] == record.generation else {
            recentlyReturnedWindow = nil
            return
        }
        Task { [weak self] in
            await self?.raise(record.windowID)
            try? await Task.sleep(for: .milliseconds(60))
            _ = await self?.keepOnTop(record.windowID, generation: record.generation)
        }
    }

    // MARK: - 把本机键鼠借给对端用（源端）

    /// Flow 2 归还提交后（App 经 XPC 或进程内直调）。
    func handleStartReturnRelay(from data: Data) {
        guard let start = try? JSONDecoder().decode(RemoteScreenBridgeReturnRelayStart.self, from: data) else { return }
        requestRelay(peerID: start.peerID, edge: start.edge, seamFrame: start.seamFrame, anchor: start.anchorNear,
                     landing: start.initialCursorOnPeer, byPushing: false)
    }

    /// 问对端能不能接管。它答应之前本机键鼠照常归本机。
    private func requestRelay(peerID: UUID, edge: RemoteScreenEdge, seamFrame: CGRect, anchor: CGPoint, landing: CGPoint,
                              byPushing: Bool, carriesFiles: Bool = false) {
        stopRelay(notifyPeer: true)
        guard !system.isSessionAway(), let connection = activeConnection(for: peerID) else { return }
        guard connection.screenBridgeAcceptsPointer else {
            // 空手推到边上时不吭声（多数人没打算跨过去）；把窗口拖过去了才说一次为什么鼠标没跟过去。
            if !byPushing { relayRefused(.notAllowed, by: connection, seam: seamFrame) }
            return
        }
        magicEdgeGates.removeAll()
        let relay = Relay(session: .random(in: 1...UInt32.max), peerID: peerID, connectionID: connection.id, edge: edge,
                          seamFrame: seamFrame, anchor: anchor, byPushing: byPushing, carriesFiles: carriesFiles)
        self.relay = relay
        watchSession()
        relay.replyDeadline = Task { [weak self, weak connection] in
            guard let self, let server = self.server else { return }
            if !self.canCaptureInput { self.canCaptureInput = await server.desktopEnvironment.canPostEvents() }
            guard self.relay === relay, let connection else { return }
            guard self.canCaptureInput else {
                self.relay = nil
                self.captureUnavailable(peer: connection, seam: seamFrame)
                return
            }
            connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                windowID: 0, phase: .pointerRelayStart, projectedFrame: .zero, sequence: 0, cursorOnPeer: landing,
                relaySession: relay.session, carriesFiles: carriesFiles ? true : nil))
            // 窗口刚交过去，对端正忙着开窗，回话可能慢：多等一会儿。键鼠在答应之前一直归本机，等着不碍事。
            let deadline = self.system.relayReplyDeadline * (byPushing ? 1 : 4)
            guard (try? await Task.sleep(for: deadline)) != nil, self.relay === relay, !relay.isActive else { return }
            self.stopRelay(notifyPeer: true)
            self.relayRefused(.unavailable, by: connection, seam: seamFrame)
        }
    }

    private func acceptRelay(session: UInt32?, on connection: RemoteHostConnection) {
        guard let relay, !relay.isActive, relay.session == session, relay.connectionID == connection.id else { return }
        relay.replyDeadline?.cancel()
        connection.screenBridgeFailedRelay = false
        // 等回话的工夫里锁了屏，或按下了鼠标键（正在点、正在拖本机的东西）：键鼠留在本机。
        // 拖着文件过去的正相反：左键要一直按着，松开了就是已经放在本机了。
        guard !system.isSessionAway(), system.pressedButtons() == (relay.carriesFiles ? 1 : 0) else {
            AppLogger.notice("跨屏键鼠：对端答应了，但本机锁着屏或正按着鼠标键，不接管", category: RemoteLog.category)
            return stopRelay(notifyPeer: true)
        }
        if let pointer = system.pointer(), hasWalkedAway(relay, pointer: pointer) {
            AppLogger.notice("跨屏键鼠：对端答应时指针已经在本机走开了，不接管", category: RemoteLog.category)
            return stopRelay(notifyPeer: true)
        }
        if relay.carriesFiles { return catchFiles(relay, for: connection) }
        if takeOver(relay, for: connection) { hidePointer(of: relay) }
    }

    /// 开始吞本机的键鼠，转给对端。
    private func takeOver(_ relay: Relay, for connection: RemoteHostConnection) -> Bool {
        let link = connection.link
        let session = relay.session, seamFrame = relay.seamFrame
        let releaseNow = RemoteScreenBridgeWeakTap()
        let outbox = RemoteScreenBridgeRelayOutbox(
            session: session, ackDeadline: system.relayAckDeadline, keepaliveInterval: system.relayKeepaliveInterval,
            transmit: { payload, done in
                link.send(RemoteMessage(.screenBridgeDrag, payload: payload)) { _ in done() }
            }, onSilent: { [weak self, weak connection] in
            // 先把键鼠还给用户，再到主线程收尾：主线程忙着也不耽误。
            releaseNow.letGo()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.relay?.session == session else { return }
                    AppLogger.notice("跨屏键鼠：对端没有回音，放开", category: RemoteLog.category)
                    self.stopRelay(notifyPeer: true)
                    if let connection { self.relayRefused(.unavailable, by: connection, seam: seamFrame) }
                }
            }
        })
        // 旧版本不认得手势，收到也不回话，会被当成断了：不发，本机也照样不动。
        let takesGestures = connection.peerTakesGestures
        let tap = system.makeTap({ if takesGestures || $0.kind != .gesture { outbox.send($0) } }, { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.relay?.session == session else { return }
                    self.stopRelay(notifyPeer: true)
                }
            }
        })
        if relay.carriesFiles { tap.holdLeftButton() }
        guard tap.start() else {
            AppLogger.notice("跨屏键鼠：本机的键鼠拦截没装上", category: RemoteLog.category)
            stopRelay(notifyPeer: true)
            canCaptureInput = false
            captureUnavailable(peer: connection, seam: relay.seamFrame)
            return false
        }
        releaseNow.set(tap)
        relay.outbox = outbox
        relay.tap = tap
        relay.activity = WorkActivity("uTerm 跨屏键鼠")
        return true
    }

    private func hidePointer(of relay: Relay) {
        system.cursorHider.setInboundPeekCursorVisible(false)
        system.cursorHider.setPointerRelaying(true)
        system.warpPointer(RemoteScreenBridgeGeometry.ucReadyParkPoint(
            near: relay.anchor, localScreen: relay.seamFrame, edge: relay.edge,
            clearance: RemoteScreenBridgeGeometry.relayParkClearance))
        system.setPointerFollowsMouse(false)
    }

    private static let walkedAwayDistance: CGFloat = 120

    /// 等对端回话的工夫里，人已经用鼠标在本机干别的去了。
    private func hasWalkedAway(_ relay: Relay, pointer: CGPoint) -> Bool {
        guard relay.byPushing else {
            return hypot(pointer.x - relay.anchor.x, pointer.y - relay.anchor.y) > Self.walkedAwayDistance
        }
        return RemoteScreenBridgeGeometry.outwardPush(of: pointer, beyond: relay.seamFrame, edge: relay.edge) < -Self.walkedAwayDistance
    }

    /// 结束这次中继（还在等回话的也算）。`reenterAt`：指针从对端推回来，落在接缝屏的哪里。
    private func stopRelay(notifyPeer: Bool, reenterAt: CGPoint? = nil) {
        guard let relay else { return }
        self.relay = nil
        relay.replyDeadline?.cancel()
        relay.catcher?.cancel()
        if let stats = relay.outbox?.close() {
            let connection = server?.connections[relay.connectionID]
            AppLogger.notice("跨屏键鼠：结束，\(stats.summary)，走 \(connection?.link.interfaceName ?? "?")", category: RemoteLog.category)
        }
        if notifyPeer {
            server?.connections[relay.connectionID]?.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                windowID: 0, phase: .pointerRelayStop, projectedFrame: .zero, sequence: 0, relaySession: relay.session))
        }
        guard let tap = relay.tap else { return }
        tap.stop()
        system.setPointerFollowsMouse(true)
        if let reenterAt { system.warpPointer(onScreen(reenterAt, seam: relay.seamFrame.insetBy(dx: 3, dy: 3))) }
        system.cursorHider.setPointerRelaying(false)
    }

    private func relayRefused(_ refusal: RemoteScreenBridgeRelayRefusal, by connection: RemoteHostConnection, seam: CGRect) {
        guard let peerID = connection.peerID else { return }
        AppLogger.notice("跨屏键鼠：\(connection.peerName) 没接（\(refusal.rawValue)）", category: RemoteLog.category)
        // 那台 Mac 上可能还开着另一个同身份的 uTerm，或是这条连接半死了：有别的连接就马上换一条，先不打扰用户。
        connection.screenBridgeFailedRelay = refusal != .notAllowed
        if connection.screenBridgeFailedRelay, let next = activeConnection(for: peerID), next !== connection, !next.screenBridgeFailedRelay {
            relayRetryAfter[peerID] = nil
            return reconcileMonitoring()
        }
        // 没回话、锁着屏是一时的，用户多半还在推；没授权、关着的要人去改设置，不必老问。
        relayRetryAfter[peerID] = .now + (refusal == .unavailable || refusal == .locked ? .milliseconds(500) : .seconds(5))
        let name = connection.peerName
        let message = switch refusal {
        case .notAllowed:
            String(localized: "「\(name)」没有允许这台 Mac 的键鼠操作它。可在那台 Mac 的「我的 Mac」中打开「允许用它的键鼠操作本机」。")
        case .desktopOff:
            String(localized: "「\(name)」关着远程桌面，键鼠留在这台 Mac。")
        case .locked:
            String(localized: "「\(name)」锁着屏，键鼠留在这台 Mac。")
        case .noAccessibility:
            String(localized: "「\(name)」上的 uTerm 没有「\(SystemControlPermission.current.name)」授权，键鼠留在这台 Mac。")
        case .unavailable:
            String(localized: "「\(name)」没有回应，键鼠留在这台 Mac。")
        }
        // 没允许不是故障：每次运行只说一次。
        notify(message, key: "\(refusal.rawValue) \(peerID)", every: refusal == .notAllowed ? nil : .seconds(60), on: seam)
    }

    private func captureUnavailable(peer: RemoteHostConnection, seam: CGRect) {
        guard let peerID = peer.peerID else { return }
        relayRetryAfter[peerID] = .now + .milliseconds(500)
        notify(String(localized: "uTerm 没有「\(SystemControlPermission.current.name)」授权，不能用这台 Mac 的键鼠操作「\(peer.peerName)」。"),
               key: "capture", every: .seconds(60), on: seam)
    }

    /// `every`：同一句多久内不重复（nil = 这次运行只说一次）。
    private func notify(_ message: String, key: String, every interval: Duration?, on screen: CGRect? = nil) {
        if let last = shownNotices[key], interval.map({ ContinuousClock.now - last < $0 }) ?? true { return }
        shownNotices[key] = .now
        guard let screen = screen ?? system.screens().first?.frame else { return }
        system.notify(message, screen)
    }

    // MARK: - 本机被对端的键鼠操作（目标端，App 经 XPC 或进程内直调）

    /// 对端要接管了。返回不接受的原因，nil = 可以。
    func beginRemoteDrive(_ drive: RemoteScreenBridgeRemoteDrive) -> RemoteScreenBridgeRelayRefusal? {
        guard allowsPointer(drive.peerID) else { return .notAllowed }
        guard server?.isRunning == true else { return .unavailable }
        guard isAvailable else { return .desktopOff }
        guard !system.isSessionAway() else { return .locked }
        guard injector.begin(at: drive.point) else { return .noAccessibility }
        stopRelay(notifyPeer: true)
        remoteDrivenByPeerID = drive.peerID
        driveActivity = WorkActivity("uTerm 跨屏键鼠")
        watchSession()
        localMotion = (0, .now)
        system.cursorHider.setInboundPeekCursorVisible(false)
        reconcileInputMonitors()
        return nil
    }

    private func watchSession() {
        guard sessionWatch == nil else { return }
        sessionWatch = system.watchSession { [weak self] in self?.sessionWentAway() }
    }

    /// 锁屏、睡眠、切走用户：从这一刻起键鼠归系统的登录界面，这里再也收不到事件，不能等「对端没回音」来放开。
    /// 两个方向都停：借出去的键鼠要回来、指针要重新看得见；被对端操作着的松开它按着的键。
    private func sessionWentAway() {
        if relay != nil || remoteDrivenByPeerID != nil {
            AppLogger.notice("跨屏键鼠：锁屏、睡眠或切换了用户，停下", category: RemoteLog.category)
        }
        dropFileReturn(tellsPeer: true)
        // 要在 `abandonDrag` 清掉这次按下之前：对端正拖着文件时先取消再松开，不然就放在指针底下了。
        endRemoteDrive(tellsPeer: true)
        abandonDrag()
        stopRelay(notifyPeer: true)
    }

    /// 本机在隐私幕帘上点击或按键解除幕帘（含对端经跨屏键鼠点过来的）：立即结束跨屏接管并把键鼠还给源端。
    func handleLocalCurtainRelease() {
        dropFileReturn(tellsPeer: true)
        endRemoteDrive(tellsPeer: true)
        abandonDrag()
        stopRelay(notifyPeer: true)
    }

    /// App 走了：转发对端键鼠的就是它，不会再有事件来，替对端松开按着的键。
    func appLeft() { endRemoteDrive(tellsPeer: false) }

    private func endRemoteDrive(tellsPeer: Bool) {
        guard remoteDrivenByPeerID != nil else { return }
        remoteDrivenByPeerID = nil
        driveActivity = nil
        dropFileReturn(tellsPeer: false)
        injector.end(cancelsDrag: isDraggingContent)
        reconcileInputMonitors()
        if tellsPeer { onLocalTakeover?() }
    }

    func handleUpdateCursorState(from data: Data) {
        guard let update = try? JSONDecoder().decode(RemoteScreenBridgeCursorStateUpdate.self, from: data) else { return }
        switch update.action {
        case .endRemoteDriven:
            endRemoteDrive(tellsPeer: false)
        case .inboundPeekCursor:
            if let peerID = update.peerID { showPeekPointer(update.point, from: peerID) }
        case .localHandoffLanded:
            guard let peerID = update.peerID else { return }
            let movesPointer = mayMovePointer(peerID)
            endRemoteDrive(tellsPeer: false)
            if relay?.peerID == peerID { stopRelay(notifyPeer: true) }
            system.cursorHider.setInboundPeekCursorVisible(false)
            if movesPointer, let point = update.point { system.warpPointer(point) }
        }
    }

    /// 坐在本机前的人动了键鼠：按键、点击马上算，鼠标要动出一段距离才算（碰一下桌子不算）。
    func localInput(_ event: NSEvent) {
        guard remoteDrivenByPeerID != nil, !Self.isInjected(event) else { return }
        guard event.type == .mouseMoved else { return endRemoteDrive(tellsPeer: true) }
        let now = ContinuousClock.now
        let previous = now - localMotion.at > .milliseconds(300) ? 0 : localMotion.distance
        localMotion = (previous + hypot(event.deltaX, event.deltaY), now)
        if localMotion.distance >= Self.takeoverDistance { endRemoteDrive(tellsPeer: true) }
    }

    private static let takeoverDistance: CGFloat = 12

    private static func isInjected(_ event: NSEvent) -> Bool {
        guard let tag = event.cgEvent?.getIntegerValueField(.eventSourceUserData) else { return false }
        return RemoteInjectedEvent.isAnyInjected(tag)
    }

    nonisolated static func isDragRetreatEvent(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == RemoteInjectedEvent.screenBridgeDragRetreatTag
    }

    // MARK: - 监视起停

    private func reconcileMonitoring() {
        let screens = system.screens()
        let peers = enabledConnectedPeers()
        RemoteWindowStage.avoidedBridgedEdges = Set(peers.map(\.config.peerEdge))
        seams = peers.compactMap { peer in
            guard let screen = RemoteScreenBridgeGeometry.seamScreen(for: peer.config.peerEdge, in: screens) else { return nil }
            return Seam(peerID: peer.peerID, edge: peer.config.peerEdge, screen: screen, peerBounds: peer.config.effectivePeerBounds,
                        alignmentOffset: peer.config.alignmentOffset, acceptsPointer: peer.connection.screenBridgeAcceptsPointer)
        }
        if seams.isEmpty {
            magicEdgeGates.removeAll()
            abandonDrag()
            uninstallMonitors()
        } else {
            installMonitorsIfNeeded()
        }
        reconcileInputMonitors()
    }

    private func installMonitorsIfNeeded() {
        guard system.watchesInput, pressMonitors.isEmpty else { return }
        pressMonitors = monitor([.leftMouseDown]) { controller, event in
            guard let pointer = controller.system.pointer() else { return }
            controller.pointerPressed(at: pointer, mouseEventNumber: event.cgEvent?.getIntegerValueField(.mouseEventNumber))
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let activatedPID = app?.processIdentifier ?? 0
            MainActor.assumeIsolated {
                // 通用控制切回本机时 `com.apple.universalcontrol.shield` 会短时抢走并把焦点还给旧前台 App：立刻把刚归还窗口拉回最顶层。
                guard let self, let record = self.recentlyReturnedWindow, activatedPID != record.pid else { return }
                self.reassertRecentlyReturnedWindow()
            }
        }
    }

    /// 指针移动的监视：只在有用时装着。
    private func reconcileInputMonitors() {
        guard system.watchesInput else { return }
        let watchesEdge = remoteDrivenByPeerID == nil && seams.contains(where: \.acceptsPointer)
        if watchesEdge, moveMonitors.isEmpty {
            moveMonitors = monitor([.mouseMoved]) { controller, event in
                guard !Self.isInjected(event), let pointer = controller.system.pointer() else { return }
                controller.pointerMoved(to: pointer, delta: CGPoint(x: event.deltaX, y: event.deltaY))
            }
        } else if !watchesEdge {
            remove(&moveMonitors)
        }
        if remoteDrivenByPeerID != nil, takeoverMonitors.isEmpty {
            takeoverMonitors = monitor([.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { $0.localInput($1) }
        } else if remoteDrivenByPeerID == nil {
            remove(&takeoverMonitors)
        }
    }

    /// 停泊的窗口一直保持着「假获焦」；本机有人点击、打字时撤掉，免得按键落进去。
    private func reconcileStagedActivityMonitor() {
        let hasStaged = !lent.isEmpty
        if hasStaged, stagedActivityMonitor == nil, system.watchesInput {
            stagedActivityMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .keyDown, .flagsChanged]
            ) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, self.relay?.isActive != true, !Self.isInjected(event) else { return }
                    for connection in self.server?.connections.values.filter({ !$0.isClosed }) ?? [] {
                        connection.deactivateAllBridgedWindowFocus()
                    }
                }
            }
        } else if !hasStaged, let monitor = stagedActivityMonitor {
            NSEvent.removeMonitor(monitor)
            stagedActivityMonitor = nil
        }
    }

    private func monitor(_ mask: NSEvent.EventTypeMask, _ handle: @escaping @MainActor (RemoteScreenBridgeHostController, NSEvent) -> Void) -> [Any] {
        let global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { if let self { handle(self, event) } }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { if let self { handle(self, event) } }
            return event
        }
        return [global, local].compactMap(\.self)
    }

    private func remove(_ monitors: inout [Any]) {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
    }

    private func uninstallMonitors() {
        remove(&pressMonitors)
        remove(&dragMonitors)
        remove(&moveMonitors)
        remove(&takeoverMonitors)
        if let monitor = stagedActivityMonitor, lent.isEmpty { NSEvent.removeMonitor(monitor); stagedActivityMonitor = nil }
        if let observer = screenObserver { NotificationCenter.default.removeObserver(observer); screenObserver = nil }
        if let observer = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceActivationObserver = nil
        }
    }

    // MARK: - 空手推到边上切到对端

    /// `driver`：本机正被这台对端的键鼠操作着。推回它那边不用它允许。
    private func pushedSeam(at pointer: CGPoint, delta: CGPoint, driver: UUID? = nil,
                            cornerGuard: CGFloat = RemoteScreenBridgeGeometry.seamCornerGuard) -> Seam? {
        seams.first { seam in
            guard seam.acceptsPointer || seam.peerID == driver,
                  RemoteScreenBridgeGeometry.isPinnedAtEdge(mouseCG: pointer, localScreen: seam.screen.frame, edge: seam.edge, tolerance: 1.5),
                  RemoteScreenBridgeGeometry.outwardDelta(deltaCG: delta, edge: seam.edge) > 0 else { return false }
            // 两块屏真正挨着的那一段：本机上下（左右）还有别的屏时，不能从别的屏的边上过去。
            return RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: pointer, localScreen: seam.screen.frame, peerSize: seam.peerBounds.frame.size,
                edge: seam.edge, alignmentOffset: seam.alignmentOffset, cornerGuard: cornerGuard)
        }
    }

    func pointerMoved(to pointer: CGPoint, delta: CGPoint, now: ContinuousClock.Instant = .now) {
        guard relay == nil, remoteDrivenByPeerID == nil, press == nil else { return }
        for seam in seams where seam.acceptsPointer {
            var gate = magicEdgeGates[seam.peerID] ?? .init()
            let activated = gate.step(
                mouseCG: pointer, deltaCG: delta, localScreen: seam.screen.frame,
                peerSize: seam.peerBounds.frame.size, edge: seam.edge,
                alignmentOffset: seam.alignmentOffset, now: now)
            magicEdgeGates[seam.peerID] = gate.phase == .idle ? nil : gate
            guard activated, relayRetryAfter[seam.peerID].map({ now >= $0 }) ?? true else { continue }
            magicEdgeGates.removeAll()
            let peer = CGRect(origin: .zero, size: seam.peerBounds.frame.size)
            let projected = RemoteScreenBridgeGeometry.projectToPeer(
                windowFrame: CGRect(x: pointer.x + delta.x, y: pointer.y + delta.y, width: 1, height: 1),
                localScreen: seam.screen.frame, peerScreen: peer, edge: seam.edge, alignmentOffset: seam.alignmentOffset).origin
            requestRelay(peerID: seam.peerID, edge: seam.edge, seamFrame: seam.screen.frame, anchor: pointer,
                         landing: RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(
                             projected, in: peer, seamEdge: seam.edge.opposite, minSeamInset: 3),
                         byPushing: true)
            return
        }
    }

    // MARK: - 原生窗口拖向接缝状态机（Flow 1）

    /// 按下时只记位置：多数点击不是在拖窗口，查一遍窗口表要 2 毫秒多。
    func pointerPressed(at pointer: CGPoint, mouseEventNumber: Int64? = nil) {
        magicEdgeGates.removeAll()
        abandonDrag()
        if let record = recentlyReturnedWindow {
            // 用户自己点击了其它窗口时立即解除归还置顶守护，绝不和用户抢焦点。
            if ContinuousClock.now >= record.until || system.window(record.windowID).map({ !$0.bounds.contains(pointer) }) ?? true {
                recentlyReturnedWindow = nil
            }
        }
        guard !seams.isEmpty else { return }
        press = Press(at: pointer, dragChange: system.dragChange(), mouseEventNumber: mouseEventNumber)
        guard system.watchesInput, dragMonitors.isEmpty else { return }
        dragMonitors = monitor([.leftMouseDragged, .leftMouseUp]) { controller, event in
            guard !Self.isDragRetreatEvent(event) else { return }
            if event.type == .leftMouseUp {
                controller.pointerReleased()
            } else if let pointer = controller.system.pointer() {
                if controller.press?.mouseEventNumber == nil,
                   let number = event.cgEvent?.getIntegerValueField(.mouseEventNumber) {
                    controller.press?.mouseEventNumber = number
                }
                controller.pointerDragged(to: pointer, delta: CGPoint(x: event.deltaX, y: event.deltaY))
            }
        }
    }

    func pointerDragged(to pointer: CGPoint, delta: CGPoint) {
        guard let press, !carryFiles(at: pointer, delta: delta) else { return }
        if !press.isResolved {
            guard hypot(pointer.x - press.at.x, pointer.y - press.at.y) >= Self.dragSlop else { return }
            self.press?.isResolved = true
            activeDrag = dragCandidate(at: pointer, pressedAt: press.at)
        }
        guard activeDrag != nil else { return }
        advanceDrag(to: pointer, delta: delta)
    }

    private static let dragSlop: CGFloat = 4

    private func dragCandidate(at pointer: CGPoint, pressedAt start: CGPoint) -> ActiveDrag? {
        let screens = system.screens()
        guard let hit = system.onScreenWindows().first(where: { entry in
            entry.layer == 0 && entry.alpha > 0.01
                && entry.bounds.width >= RemoteDesktopWindows.minimumSize.width
                && entry.bounds.height >= RemoteDesktopWindows.minimumSize.height
                // 窗口要是已经跟着指针动了，按下的那一点可能落在它外面。
                && (entry.bounds.contains(pointer) || entry.bounds.contains(start))
        }) else { return nil }
        // 排除全屏窗口、已借出的窗口以及 `uTermWindowProxy` 代理窗口（代理窗由自身 Flow 2 归还拖拽逻辑接管）。
        guard !returningWindows.contains(hit.id), !allStagedWindowIDs.contains(hit.id),
              !screens.contains(where: { RemoteDesktopWindows.fillsScreen(hit.bounds, screen: $0.frame) }) else { return nil }
        let app = NSRunningApplication(processIdentifier: hit.pid)
        guard !RemoteDesktopWindows.isWindowProxyBundle(
            bundleID: app?.bundleIdentifier, executableName: app?.executableURL?.lastPathComponent, bundlePath: app?.bundleURL?.path)
        else { return nil }
        return ActiveDrag(
            window: hit, bundleID: app?.bundleIdentifier, home: cleanHome(hit.bounds),
            travelled: CGPoint(x: pointer.x - start.x, y: pointer.y - start.y),
            grabOffset: CGPoint(x: min(max(pointer.x - hit.bounds.minX, 0), hit.bounds.width),
                                y: min(max(pointer.y - hit.bounds.minY, 0), hit.bounds.height)),
            lastBounds: hit.bounds)
    }

    /// 开始拖之前的干净本屏坐标（拖之前就伸出屏幕的收进来），供断连 / 收回时复原。
    private func cleanHome(_ bounds: CGRect) -> CGRect {
        let screens = system.screens()
        guard let screen = screens.first(where: { $0.frame.contains(CGPoint(x: bounds.midX, y: bounds.midY)) }) ?? screens.first,
              !screen.visibleFrame.contains(bounds) else { return bounds }
        return RemoteScreenBridgeGeometry.settledLandingFrame(projected: bounds, enteringFrom: .left, targetVisible: screen.visibleFrame)
    }

    /// 认出窗口时它可能已经跟着指针动了一点。窗口跟指针 1:1，所以减掉指针从按下到现在走的，就是原来的位置；
    /// 系统报的位置会晚一拍，结果夹在「一点没动」和「全跟上了」之间。
    private func originalBounds(of drag: ActiveDrag, live: CGRect, pointer: CGPoint, pressedAt start: CGPoint) -> CGRect {
        func original(_ now: CGFloat, _ moved: CGFloat, _ found: CGFloat, _ travelled: CGFloat) -> CGFloat {
            min(max(now - moved, min(found, found - travelled)), max(found, found - travelled))
        }
        return CGRect(origin: CGPoint(
            x: original(live.minX, pointer.x - start.x, drag.window.bounds.minX, drag.travelled.x),
            y: original(live.minY, pointer.y - start.y, drag.window.bounds.minY, drag.travelled.y)), size: live.size)
    }

    /// 窗口此刻在哪儿。返回 nil：这一步不用管（离接缝还远、还没动、刚看过）。
    private func liveBounds(of drag: inout ActiveDrag, pointer: CGPoint) -> CGRect? {
        // 虚拟指针已在对端屏内：窗口在本机停着不动，位置由指针增量推出来。
        if drag.virtualCursor.isOnPeer { return drag.lastBounds }
        // 窗口跟着指针走，位置算得出来：离每条接缝都还远时不查窗口表（查一次约 1 毫秒，拖动时每秒上百次）。
        let predicted = CGRect(origin: CGPoint(x: pointer.x - drag.grabOffset.x, y: pointer.y - drag.grabOffset.y), size: drag.lastBounds.size)
        let isNear = seams.contains {
            RemoteScreenBridgeGeometry.distanceToEdge(of: predicted, in: $0.screen.frame, edge: $0.edge) <= Self.probeMargin
        }
        guard isNear || drag.target != nil else { return nil }
        // 还没看出窗口在动（多半是在选文字、画图）：隔一会儿再看。
        let now = ContinuousClock.now
        if !drag.confirmedMove, let last = drag.lastProbe, now - last < .milliseconds(16) { return nil }
        drag.lastProbe = now
        guard let live = system.window(drag.window.id)?.bounds else { return .null }
        if !drag.confirmedMove {
            let initial = drag.window.bounds
            // 尚未确认位移前尺寸变化 = 用户在拉窗边调尺寸；确认位移后忽略系统靠边微调高度，避免误取消拖拽。
            if abs(live.width - initial.width) > 1.5 || abs(live.height - initial.height) > 1.5 { return .null }
            guard abs(live.minX - initial.minX) > 2 || abs(live.minY - initial.minY) > 2 else { return nil }
            drag.confirmedMove = true
            if let press { drag.home = cleanHome(originalBounds(of: drag, live: live, pointer: pointer, pressedAt: press.at)) }
        }
        drag.lastBounds = live
        return live
    }

    private static let probeMargin = RemoteScreenBridgeGeometry.approachMargin + 48

    private func matchedSeam(for bounds: CGRect, drag: ActiveDrag) -> Seam? {
        // 虚拟指针已越界进入对端屏：锁定当前对端，避免本机窗口坐标短暂回缩误取消。
        if drag.virtualCursor.isOnPeer, let target = drag.target { return seams.first { $0.peerID == target.peerID } }
        return seams.first { seam in
            RemoteScreenBridgeGeometry.distanceToEdge(of: bounds, in: seam.screen.frame, edge: seam.edge) <= RemoteScreenBridgeGeometry.approachMargin
                && RemoteScreenBridgeGeometry.overlapsSeamSpan(
                    windowFrame: bounds, localScreen: seam.screen.frame, peerSize: seam.peerBounds.frame.size,
                    edge: seam.edge, alignmentOffset: seam.alignmentOffset)
        }
    }

    private func advanceDrag(to pointer: CGPoint, delta: CGPoint) {
        guard var drag = activeDrag else { return }
        let live = liveBounds(of: &drag, pointer: pointer)
        activeDrag = drag
        guard let bounds = live else { return }
        guard !bounds.isNull else { return abandonDrag() }
        guard let seam = matchedSeam(for: bounds, drag: drag), let connection = activeConnection(for: seam.peerID) else {
            return leaveSeam()
        }

        // 光标顶住接缝边缘继续向对端推动时，用纯硬件增量把虚拟指针无缝推入对端整屏并同步渲染目标屏光标。
        let wasOnPeer = drag.virtualCursor.isOnPeer
        let step = RemoteScreenBridgeGeometry.stepVirtualCursor(
            state: &drag.virtualCursor, mouseCG: pointer, deltaCG: delta, localScreen: seam.screen.frame,
            peerSize: seam.peerBounds.frame.size, edge: seam.edge, alignmentOffset: seam.alignmentOffset)
        if !wasOnPeer, drag.virtualCursor.isOnPeer {
            holdPointerOffEdge(seam, from: pointer)
            watchSession()
            watchForRelease()
        }
        system.cursorHider.setDraggingOnPeer(drag.virtualCursor.isOnPeer)
        if let reentry = step.reenteredLocalAt {
            letPointerGo()
            system.warpPointer(reentry)
        }
        drag.target = seam

        let effective = effectiveBounds(drag, size: bounds.size)
        let overhang = RemoteScreenBridgeGeometry.overhang(of: effective, beyond: seam.screen.frame, edge: seam.edge)
        let projected = projectedOnPeer(effective, seam: seam)
        if let glow = RemoteScreenBridgeGeometry.seamGlowRect(
            localScreen: seam.screen.frame, peerSize: seam.peerBounds.frame.size, edge: seam.edge, alignmentOffset: seam.alignmentOffset) {
            showGlow(cgRect: glow, active: overhang > RemoteScreenBridgeGeometry.peekThreshold)
        }

        if !drag.sentApproach {
            drag.sentApproach = true
            drag.sequence &+= 1
            system.prewarmWindow(drag.window.id)
            connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                windowID: drag.window.id, phase: .approach, projectedFrame: projected,
                windowSummary: summary(of: drag, size: bounds.size), sequence: drag.sequence))
        }
        if overhang > RemoteScreenBridgeGeometry.peekThreshold {
            let now = ContinuousClock.now
            if !drag.isPeeking || drag.lastPeekSentAt.map({ now - $0 >= .milliseconds(4) }) ?? true {
                drag.sequence &+= 1
                connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                    windowID: drag.window.id, phase: .peek, projectedFrame: projected,
                    // 摘要只在刚露头那次带：对端据此开窗，之后每帧只要坐标。
                    windowSummary: drag.isPeeking ? nil : summary(of: drag, size: bounds.size), sequence: drag.sequence,
                    cursorOnPeer: drag.virtualCursor.isOnPeer
                        ? CGPoint(x: projected.minX + drag.grabOffset.x, y: projected.minY + drag.grabOffset.y) : nil))
                drag.isPeeking = true
                drag.lastPeekSentAt = now
            }
        } else if drag.isPeeking {
            drag.isPeeking = false
            sendCancel(&drag, on: connection)
        }
        activeDrag = drag
    }

    /// 虚拟指针到了对端，真指针还按着窗口留在本机：退到离边 `64 pt`（`dragHoldClearance`）停住。
    /// 顶在边上或退得不够远会踩进系统边缘热区（Dock 换桌面 `0.75 s` / `1 pt`、Stage Manager `16 pt`、
    /// WindowManager `20 pt` 软热区 @ `200 ms` 与 `60 pt` 快速甩窗分屏区），导致切走桌面或误弹贴边分屏
    /// （2026-12-23 用户录像，两次都是）。
    private func holdPointerOffEdge(_ seam: Seam, from pointer: CGPoint) {
        let screen = seam.screen.frame
        // 对端的鼠标在拖：注入的事件自己带着位置，光挪指针没用。
        injector.confine(to: RemoteScreenBridgeGeometry.awayFromEdge(
            screen, edge: seam.edge, clearance: RemoteScreenBridgeGeometry.dragHoldClearance))
        let held = RemoteScreenBridgeGeometry.ucReadyParkPoint(
            near: pointer, localScreen: screen, edge: seam.edge, clearance: RemoteScreenBridgeGeometry.dragHoldClearance)
        // 远控进程在后台，`CGAssociateMouseAndMouseCursorPosition(0)` 停不住指针：2026-12-23 录屏里它又被推回了边上，
        // 系统还弹出了贴边分屏。只有截住移动，指针和被它拖着的窗口才真的不动。对端注入的不截，仍由下面的监视送来。
        if heldDrag == nil {
            heldDrag = system.holdDrag(held) { [weak self] delta in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.activeDrag?.virtualCursor.isOnPeer == true else { return }
                        self.pointerDragged(to: held, delta: delta)
                    }
                }
            }
            if heldDrag == nil { AppLogger.notice("跨屏拖窗口：没截住鼠标移动，指针可能停在屏幕边上", category: RemoteLog.category) }
        }
        // 先挪指针，再向 WindowServer / WindowManager 补发两步带同组 mouseEventNumber 的内缩回撤拖拽帧，
        // 立即退出 20 pt / 60 pt 分屏热区与 0.75 s 换桌面驻留框，最后停住指针联动。
        system.warpPointer(held)
        system.retreatWindowDrag(pointer, held, press?.mouseEventNumber)
        system.setPointerFollowsMouse(false)
    }

    private func letPointerGo() {
        heldDrag?.stop()
        heldDrag = nil
        injector.confine(to: nil)
        system.setPointerFollowsMouse(true)
    }

    /// 窗口又离开了接缝：对端撤下预热 / 露头的窗口，这次拖动还没完，可以再靠过来。
    private func leaveSeam() {
        guard var drag = activeDrag else { return }
        if drag.sentApproach, let target = drag.target, let connection = activeConnection(for: target.peerID) {
            sendCancel(&drag, on: connection)
        }
        if drag.virtualCursor.isOnPeer { letPointerGo() }
        drag.sentApproach = false
        drag.isPeeking = false
        drag.target = nil
        drag.virtualCursor = .init()
        system.cursorHider.setDraggingOnPeer(false)
        hideGlow()
        activeDrag = drag
    }

    private func abandonDrag() {
        if activeDrag != nil { leaveSeam() }
        endPress()
    }

    private func endPress() {
        press = nil
        activeDrag = nil
        releaseWatch?.cancel()
        releaseWatch = nil
        remove(&dragMonitors)
        hideGlow()
    }

    private func sendCancel(_ drag: inout ActiveDrag, on connection: RemoteHostConnection) {
        drag.sequence &+= 1
        connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: drag.window.id, phase: .cancelOutbound, projectedFrame: .zero, sequence: drag.sequence))
    }

    /// 指针在对端屏上时本机看不见它，松手的事件万一没收到，指针就一直藏着、也不跟鼠标：隔一会儿看一眼左键。
    private func watchForRelease() {
        releaseWatch?.cancel()
        // 对端的鼠标在拖：左键是注入的，系统报的按键状态不作数；它断开时注入器会替它松开。
        guard remoteDrivenByPeerID == nil else { return }
        releaseWatch = Task { [weak self] in
            while (try? await Task.sleep(for: .milliseconds(100))) != nil {
                guard let self, self.activeDrag?.virtualCursor.isOnPeer == true else { return }
                if self.system.pressedButtons() & 1 == 0 { return self.pointerReleased() }
            }
        }
    }

    private func effectiveBounds(_ drag: ActiveDrag, size: CGSize) -> CGRect {
        guard drag.virtualCursor.isOnPeer else { return CGRect(origin: drag.lastBounds.origin, size: size) }
        return CGRect(origin: CGPoint(x: drag.virtualCursor.localVirtualCG.x - drag.grabOffset.x,
                                      y: drag.virtualCursor.localVirtualCG.y - drag.grabOffset.y), size: size)
    }

    /// 投影到对方接缝屏以 (0, 0) 为原点的相对 CG 坐标（目标端会再加上目标端接缝屏的实际 origin）。
    private func projectedOnPeer(_ frame: CGRect, seam: Seam) -> CGRect {
        RemoteScreenBridgeGeometry.projectToPeer(
            windowFrame: frame, localScreen: seam.screen.frame, peerScreen: CGRect(origin: .zero, size: seam.peerBounds.frame.size),
            edge: seam.edge, alignmentOffset: seam.alignmentOffset)
    }

    private func summary(of drag: ActiveDrag, size: CGSize) -> RemoteDesktopWindowSummary {
        RemoteDesktopWindowSummary(
            id: drag.window.id, app: drag.window.app, title: drag.window.title, width: size.width, height: size.height,
            pid: drag.window.pid > 0 ? drag.window.pid : nil, bundleID: drag.bundleID, minimized: false)
    }

    func pointerReleased() {
        defer { endPress() }
        // 对端还没接过去就松手了：东西按本机的规矩放下，不过去了。
        if let relay, relay.carriesFiles, !relay.isActive { stopRelay(notifyPeer: true) }
        if let fileReturn, !fileReturn.isArmed { dropFileReturn(tellsPeer: true) }
        guard var drag = activeDrag, drag.sentApproach, let seam = drag.target, let connection = activeConnection(for: seam.peerID) else {
            if activeDrag?.virtualCursor.isOnPeer == true { leaveSeam() }
            return
        }
        letPointerGo()
        system.cursorHider.setDraggingOnPeer(false)
        if !drag.virtualCursor.isOnPeer { drag.lastBounds = system.window(drag.window.id)?.bounds ?? drag.lastBounds }
        let effective = effectiveBounds(drag, size: drag.lastBounds.size)
        let push = drag.virtualCursor.isOnPeer
            ? max(0, RemoteScreenBridgeGeometry.outwardPush(of: drag.virtualCursor.localVirtualCG, beyond: seam.screen.frame, edge: seam.edge)) : 0
        let overhang = RemoteScreenBridgeGeometry.overhang(of: effective, beyond: seam.screen.frame, edge: seam.edge)
        guard RemoteScreenBridgeGeometry.shouldCommitHandoff(windowSize: drag.lastBounds.size, edge: seam.edge, overhang: overhang, edgePush: push) else {
            return cancelHandoff(&drag, seam: seam, connection: connection, wasPushed: push > 0)
        }
        commitHandoff(drag, effective: effective, seam: seam, connection: connection)
    }

    private func cancelHandoff(_ drag: inout ActiveDrag, seam: Seam, connection: RemoteHostConnection, wasPushed: Bool) {
        sendCancel(&drag, on: connection)
        if wasPushed {
            let snapped = RemoteScreenBridgeGeometry.settledLandingFrame(
                projected: drag.lastBounds, enteringFrom: seam.edge, targetVisible: seam.screen.visibleFrame)
            let id = drag.window.id
            let generation = nextPlacementGeneration(for: id)
            enqueuePlacement(windowID: id, generation: generation) { [weak self] in _ = await self?.system.place(id, snapped, true) }
        }
        escapeHotZone(seam)
    }

    /// 松手时指针还卡在 1 pt 边缘热区：挪开几点，免得通用控制把它来回弹。
    private func escapeHotZone(_ seam: Seam) {
        guard let pointer = system.pointer(), let escape = RemoteScreenBridgeGeometry.hotZoneEscapePoint(
            mouseCG: pointer, localScreen: seam.screen.frame, edge: seam.edge) else { return }
        system.warpPointer(escape)
    }

    private func commitHandoff(_ drag: ActiveDrag, effective: CGRect, seam: Seam, connection: RemoteHostConnection) {
        let landing = RemoteScreenBridgeGeometry.settledLandingFrame(
            projected: projectedOnPeer(effective, seam: seam), enteringFrom: seam.edge.opposite, targetVisible: seam.peerBounds.visibleFrame)
        let pointerOnPeer = RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(
            drag.virtualCursor.isOnPeer
                ? CGPoint(x: landing.minX + drag.grabOffset.x, y: landing.minY + drag.grabOffset.y)
                : CGPoint(x: landing.midX, y: landing.minY + min(22, landing.height * 0.5)),
            in: CGRect(origin: .zero, size: seam.peerBounds.frame.size), seamEdge: seam.edge.opposite, minSeamInset: 4)
        lend(drag.window, home: drag.home, to: seam.peerID)
        connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: drag.window.id, phase: .handoffCommit, projectedFrame: landing,
            windowSummary: summary(of: drag, size: drag.lastBounds.size), sequence: drag.sequence &+ 1, cursorOnPeer: pointerOnPeer))
        let pointer = system.pointer() ?? CGPoint(x: seam.screen.frame.midX, y: seam.screen.frame.midY)
        escapeHotZone(seam)
        if remoteDrivenByPeerID == seam.peerID {
            // 本机正被那台对端的鼠标操作着，窗口拖回它自己屏上：它收到提交就停掉中继，键鼠随窗口回到它那边。
            endRemoteDrive(tellsPeer: false)
        } else {
            requestRelay(peerID: seam.peerID, edge: seam.edge, seamFrame: seam.screen.frame, anchor: pointer, landing: pointerOnPeer,
                         byPushing: false)
        }
        park(drag.window.id, peerID: seam.peerID, edge: seam.edge)
    }

    // MARK: - 拖着文件推过边上

    /// 顶着接缝推出这么远才算要过去：在屏幕边上放东西时蹭到边不算。
    private static let carryPush: CGFloat = 12

    /// 从按下到现在，系统起了一次拖放（文件、图、选中的文字……）。拖窗口、框选都不会换拖放剪贴板。
    private var isDraggingContent: Bool { press.map { system.dragChange() != $0.dragChange } ?? false }

    /// 这一步归「拖着文件」管就回 true，拖窗口那条路不用再看。
    private func carryFiles(at pointer: CGPoint, delta: CGPoint) -> Bool {
        if relay?.carriesFiles == true || fileReturn != nil { return true }
        guard relay == nil, var press, press.carriesFiles != false, activeDrag?.confirmedMove != true,
              let seam = pushedSeam(at: pointer, delta: delta, driver: remoteDrivenByPeerID, cornerGuard: 0) else {
            press?.push = 0
            return press?.carriesFiles == true
        }
        if press.carriesFiles == nil, isDraggingContent {
            press.carriesFiles = RemoteBridgedDrag.accepts(system.dragTypes())
            // 不是窗口。
            if press.carriesFiles == true { activeDrag = nil }
        }
        press.push += RemoteScreenBridgeGeometry.outwardDelta(deltaCG: delta, edge: seam.edge)
        self.press = press
        guard press.carriesFiles == true else { return false }
        guard press.push >= Self.carryPush, relayRetryAfter[seam.peerID].map({ ContinuousClock.now >= $0 }) ?? true,
              remoteDrivenByPeerID == nil || remoteDrivenByPeerID == seam.peerID,
              let connection = activeConnection(for: seam.peerID), connection.takesDraggedFiles else { return true }
        if let refusal = connection.draggedFilesRefusal(isData: !RemoteBridgedDrag.hasFiles(system.dragTypes())) {
            relayRetryAfter[seam.peerID] = .now + .seconds(5)
            notify(refusal.message, key: "files", every: .seconds(60), on: seam.screen.frame)
            return true
        }
        let peer = CGRect(origin: .zero, size: seam.peerBounds.frame.size)
        let landing = RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(
            projectedOnPeer(CGRect(origin: pointer, size: CGSize(width: 1, height: 1)), seam: seam).origin,
            in: peer, seamEdge: seam.edge.opposite, minSeamInset: 6)
        if remoteDrivenByPeerID == nil {
            requestRelay(peerID: seam.peerID, edge: seam.edge, seamFrame: seam.screen.frame, anchor: pointer, landing: landing,
                         byPushing: true, carriesFiles: true)
        } else {
            requestFileReturn(landing: landing, on: connection)
        }
        return true
    }

    /// 对端答应了：把这次拖放接到面板上。系统认了面板才接管键鼠、补那一下松手，不然东西会落在边上随便什么地方。
    private func catchFiles(_ relay: Relay, for connection: RemoteHostConnection) {
        guard let pointer = system.pointer() else { return stopRelay(notifyPeer: true) }
        watchDrop(relay)
        relay.catcher = system.makeDropCatcher(pointer) { [weak self, weak connection] event in
            guard let self, let connection else { return }
            switch event {
            case .entered:
                guard self.relay === relay, !relay.isActive, self.system.pressedButtons() == 1,
                      self.takeOver(relay, for: connection) else { return }
                // 系统还要在这儿收下那一下松手，指针先停住，收下了再藏。
                self.system.setPointerFollowsMouse(false)
                relay.outbox?.send(RemoteScreenBridgePointerEvent(kind: .button, button: 0, down: true))
                relay.catcher?.arm()
                self.watchDrop(relay)
                self.injector.postLeftButton(down: false, at: self.system.pointer() ?? pointer)
            case .taken:
                guard self.relay === relay else { return }
                relay.replyDeadline?.cancel()
                self.hidePointer(of: relay)
            case .content(let content):
                self.offerFiles(content, session: relay.session, on: connection, seam: relay.seamFrame) { [weak self] in
                    if self?.relay === relay { self?.stopRelay(notifyPeer: true) }
                }
            }
        }
        if relay.catcher == nil { stopRelay(notifyPeer: true) }
    }

    private func watchDrop(_ relay: Relay) {
        relay.replyDeadline?.cancel()
        relay.replyDeadline = Task { [weak self, limit = system.dropDeadline] in
            guard (try? await Task.sleep(for: limit)) != nil, let self, self.relay === relay else { return }
            AppLogger.notice("跨屏拖文件：没能接下本机的拖放，键鼠留在本机", category: RemoteLog.category)
            self.stopRelay(notifyPeer: true)
        }
    }

    /// 接下来的内容报给对端。它那边接着拖，放下时才来取。
    private func offerFiles(_ content: RemoteBridgedDrag?, session: UInt32, on connection: RemoteHostConnection, seam: CGRect,
                            failed: @escaping @MainActor () -> Void) {
        guard let content else {
            notify(String(localized: "拖着的内容没有取到，请再拖一次"), key: "drag", every: .zero, on: seam)
            return failed()
        }
        Task { [weak self] in
            do {
                let skipped = try await connection.offerDraggedFiles(content, session: session)
                if skipped > 0 {
                    self?.notify(String(localized: "拖来的内容里有 \(skipped) 个项目没有取到，其余的照常送过去"), key: "drag", every: .zero, on: seam)
                }
            } catch {
                self?.notify(RemoteShareFailure.message(error), key: "drag", every: .zero, on: seam)
                failed()
            }
        }
    }

    // 反过来：对端的键鼠拖着本机的文件，推回它自己的屏幕。

    private func requestFileReturn(landing: CGPoint, on connection: RemoteHostConnection) {
        let next = FileReturn(connection)
        fileReturn = next
        connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: 0, phase: .fileReturnStart, projectedFrame: .zero, sequence: 0, cursorOnPeer: landing, relaySession: next.session))
        watch(next)
    }

    private func watch(_ held: FileReturn) {
        held.deadline?.cancel()
        held.deadline = Task { [weak self, limit = system.dropDeadline] in
            guard (try? await Task.sleep(for: limit)) != nil, let self, self.fileReturn === held else { return }
            self.dropFileReturn(tellsPeer: true)
        }
    }

    private func catchReturningFiles(_ held: FileReturn) {
        guard held.catcher == nil, let pointer = system.pointer(), let peerID = held.connection.peerID, remoteDrivenByPeerID == peerID else {
            return dropFileReturn(tellsPeer: true)
        }
        watch(held)
        let connection = held.connection
        held.catcher = system.makeDropCatcher(pointer) { [weak self] event in
            guard let self else { return }
            switch event {
            case .entered:
                guard self.fileReturn === held, self.remoteDrivenByPeerID == peerID else { return }
                held.isArmed = true
                held.catcher?.arm()
                self.watch(held)
                self.injector.releaseLeftButton()
            case .taken:
                guard self.fileReturn === held else { return }
                // 已经在手里了：对端收回键鼠，接着按住。
                self.fileReturn = nil
                held.deadline?.cancel()
                connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                    windowID: 0, phase: .fileReturnGo, projectedFrame: .zero, sequence: 0, relaySession: held.session))
            case .content(let content):
                self.offerFiles(content, session: held.session, on: connection, seam: self.seamScreen(for: peerID)?.frame ?? .zero) {
                    connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
                        windowID: 0, phase: .fileReturnStop, projectedFrame: .zero, sequence: 0, relaySession: held.session))
                }
            }
        }
        if held.catcher == nil { dropFileReturn(tellsPeer: true) }
    }

    private func dropFileReturn(tellsPeer: Bool) {
        guard let held = fileReturn else { return }
        fileReturn = nil
        held.deadline?.cancel()
        held.catcher?.cancel()
        if let peerID = held.connection.peerID { relayRetryAfter[peerID] = .now + .milliseconds(500) }
        guard tellsPeer else { return }
        held.connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: 0, phase: .fileReturnStop, projectedFrame: .zero, sequence: 0, relaySession: held.session))
    }

    /// 键鼠正借给那台对端，它把文件送回来了：键鼠收回本机，在 `point` 接着按住左键（用户的手一直没松）。
    func takeBackWithFiles(_ request: RemoteScreenBridgeFileReturn) -> Bool {
        guard let relay, relay.isActive, relay.peerID == request.peerID, system.isLeftButtonHeld() else { return false }
        guard request.takesBack else { return true }
        let inner = relay.seamFrame.insetBy(dx: 3, dy: 3)
        let local = CGPoint(x: request.point.x - inner.minX, y: request.point.y - inner.minY)
        stopRelay(notifyPeer: true, reenterAt: local)
        injector.postLeftButton(down: true, at: onScreen(local, seam: inner))
        return true
    }

    // MARK: - 接缝光带指示条

    private func showGlow(cgRect: CGRect, active: Bool) {
        guard system.watchesInput, let primaryHeight = NSScreen.screens.first?.frame.height, primaryHeight > 0 else { return }
        let appKitRect = NSRect(x: cgRect.minX, y: primaryHeight - cgRect.maxY, width: cgRect.width, height: cgRect.height)
        let panel = glowPanel ?? {
            let created = RemoteScreenBridgeGlowPanel()
            glowPanel = created
            return created
        }()
        panel.show(frame: appKitRect, active: active)
    }

    private func hideGlow() {
        glowPanel?.orderOut(nil)
    }
}

/// 对端没有回音时，不等主线程就能把键鼠放开的那只手（tap 在出口之后才建好，所以隔着它）。
nonisolated private final class RemoteScreenBridgeWeakTap: @unchecked Sendable {
    private let lock = NSLock()
    private weak var tap: (any RemoteScreenBridgeRelayTapping)?

    func set(_ tap: any RemoteScreenBridgeRelayTapping) { lock.withLock { self.tap = tap } }
    func letGo() { lock.withLock { tap }?.letGo() }
}

/// 跨屏拖拽接缝处的极简 3pt 半透明强调色指示条（不抢焦点、穿透一切键鼠事件）。
@MainActor
private final class RemoteScreenBridgeGlowPanel: NSPanel {
    private let barView = NSView()
    private var lastShownFrame: NSRect = .zero
    private var lastActive: Bool?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        barView.wantsLayer = true
        barView.layer?.cornerRadius = 1.5
        contentView = barView
    }

    func show(frame: NSRect, active: Bool) {
        if frame != lastShownFrame {
            lastShownFrame = frame
            setFrame(frame, display: false)
            barView.frame = NSRect(origin: .zero, size: frame.size)
        }
        if active != lastActive {
            lastActive = active
            barView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(active ? 0.92 : 0.48).cgColor
        }
        if !isVisible {
            orderFrontRegardless()
        }
    }
}
#endif
