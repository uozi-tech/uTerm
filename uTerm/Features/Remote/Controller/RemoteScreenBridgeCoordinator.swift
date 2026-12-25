#if os(macOS)
import AppKit
import Foundation
import Observation

/// 主控端（uTerm 主进程）的跨屏拖拽窗口总协调器：
/// - 监听 `RemoteScreenBridgeStore.shared` 与 `RemoteMacDirectory`：凡是勾选了「跨屏拖拽窗口」的已配对 Mac，
///   在后台静默保持 `RemoteMacClient` 长连（复用连接与全双工 3-QP RDMA 会话），随时接收对端 95 号拖入事件；
/// - 同步本地 `RemoteScreenBridgeStore` 变更至真正提供被控服务的 `RemoteHostServer`（经 XPC 推给 `uTermRemoteHost`
///   或进程内回退），并向对端推送 94 号镜像布局配置；
/// - 监听本机显示器热插拔 / 分辨率变化，即时同步最新接缝屏尺寸给对端与本地已打开的 `uTermWindowProxy` 代理进程。
@MainActor
final class RemoteScreenBridgeCoordinator {
    static let shared = RemoteScreenBridgeCoordinator()

    private final class PeerLink {
        let macID: String
        let peerID: UUID
        let client: RemoteMacClient
        var task: Task<Void, Never>?
        /// 连接断一次来一声；连着的时候只等它，不轮询。
        let closings = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

        init(macID: String, peerID: UUID, client: RemoteMacClient) {
            self.macID = macID
            self.peerID = peerID
            self.client = client
        }
    }

    private weak var directory: RemoteMacDirectory?
    private(set) weak var server: RemoteHostServer?
    private var started = false
    private var activeLinks: [String: PeerLink] = [:]
    private var screenObserver: NSObjectProtocol?

    private let store: RemoteScreenBridgeStore
    private let hub: RemoteWindowProxyHub
    private let screens: @MainActor () -> [RemoteScreenBounds]
    /// 本机拷贝的东西随手推给跨屏连着的 Mac。
    private lazy var clipboard = RemoteClipboardSync(pasteboard: pasteboard) { [weak self] in self?.server?.updateClipboardSync($0) }
    private let pasteboard: NSPasteboard

    init(store: RemoteScreenBridgeStore = .shared, hub: RemoteWindowProxyHub = .shared,
         screens: @escaping @MainActor () -> [RemoteScreenBounds] = { RemoteScreenBridgeGeometry.physicalScreens() },
         pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        self.store = store
        self.hub = hub
        self.screens = screens
    }

    func start(directory: RemoteMacDirectory, server: RemoteHostServer) {
        self.directory = directory
        self.server = server
        server.onScreenBridgeTakeover = { [hub] in hub.endPointerDrive() }
        guard !started else {
            reconcile(pushToHost: true)
            return
        }
        started = true
        store.onChange = { [weak self] peerIDStr, config, broadcast in
            self?.handleStoreChange(peerIDStr: peerIDStr, config: config, broadcast: broadcast)
        }
        store.onSnapshotReplaced = { [weak self] in
            self?.reconcile(pushToHost: false)
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleScreenParametersChanged() }
        }
        observeDirectory()
        // 曾经激活过本地网络浏览且已有已配对 Mac 时，启动即在后台开启 Bonjour 发现，
        // 无需先点开「我的 Mac」窗口即可在局域网 / 雷电直连上自动就绪跨屏拖拽。
        if directory.isActivated && !directory.macs.isEmpty {
            directory.startBrowsing()
        }
        reconcile(pushToHost: true)
    }

    func stop() {
        started = false
        server?.onScreenBridgeTakeover = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        store.onChange = nil
        store.onSnapshotReplaced = nil
        for macID in Array(activeLinks.keys) {
            teardownLink(macID: macID)
        }
        clipboard.setPeers([:])
    }

    /// 用户忘记某台 Mac 时清理配置、断开持久连接并通知被控端。
    func forget(macID: String, peerID: UUID?) {
        hub.handleBridgeLinkClosed(macID: macID)
        teardownLink(macID: macID)
        refreshClipboardPeers()
        if let peerID = peerID ?? UUID(uuidString: macID) {
            store.remove(for: peerID.uuidString)
            server?.recallBridgedWindows(for: peerID)
        }
        pushToHost()
    }

    /// 用户开关「跨屏拖拽窗口」。关掉后两个方向都停，借出的窗口各自收回；摆放位置留着。
    func setEnabled(_ enabled: Bool, for mac: RemoteMacDirectory.Mac) {
        guard let peerID = mac.deviceID ?? UUID(uuidString: mac.id) else { return }
        var config = store.config(for: peerID.uuidString)
        config.enabled = enabled
        store.setConfig(config, for: peerID.uuidString)
    }

    /// 用户允许 / 不再允许这台 Mac 用它的键鼠操作本机。只存在本机；对端只被告知结果。
    func setPointerControlAllowed(_ allowed: Bool, for mac: RemoteMacDirectory.Mac) {
        guard let peerID = mac.deviceID ?? UUID(uuidString: mac.id) else { return }
        store.setPointerControlAllowed(allowed, for: peerID.uuidString)
        // 收回时远控进程当场停下，再经 `onScreenBridgeTakeover` 告诉对端。
        server?.updateScreenBridgePointerBlocked(store.pointerBlockedIDs)
        if let client = connectedClient(macID: mac.id) {
            sendSync(to: client, peerID: peerID, isGeometryReply: true)
        }
    }

    /// 用户在「我的 Mac」详情中修改位置 / 对齐偏移。
    func setConfig(_ config: RemoteScreenBridgeConfig, for mac: RemoteMacDirectory.Mac) {
        guard let peerID = mac.deviceID ?? UUID(uuidString: mac.id) else { return }
        var stamped = config
        stamped.updatedAtMillis = Int64(Date().timeIntervalSince1970 * 1000)
        store.setConfig(stamped, for: peerID.uuidString, broadcast: true)
    }

    /// 一键收回双方向借出的全部跨屏窗口（既收回从对端借到本机的，也收回本机拖到对端的）。
    func recallAll(for mac: RemoteMacDirectory.Mac) {
        let peerID = mac.deviceID ?? UUID(uuidString: mac.id)
        hub.recallLocalBridgedWindows(for: mac.id)
        connectedClient(macID: mac.id)?.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: 0, phase: .recallAll, projectedFrame: .zero, sequence: 0))
        if let peerID {
            server?.recallBridgedWindows(for: peerID)
        }
    }

    private func connectedClient(macID: String) -> RemoteMacClient? {
        let client = activeLinks[macID]?.client ?? directory?.existingClient(macID: macID)
        return client.flatMap { $0.state == .connected && $0.supportsScreenBridge ? $0 : nil }
    }

    private func pushToHost() {
        server?.updateScreenBridgeConfigs(store.encodedSnapshot())
        server?.updateScreenBridgePointerBlocked(store.pointerBlockedIDs)
    }

    // MARK: - 观察与对账

    private func observeDirectory() {
        guard started, let directory else { return }
        withObservationTracking {
            _ = directory.macs
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.started else { return }
                    self.reconcile(pushToHost: false)
                    self.observeDirectory()
                }
            }
        }
    }

    private func handleStoreChange(peerIDStr: String, config: RemoteScreenBridgeConfig, broadcast: Bool) {
        server?.updateScreenBridgeConfigs(store.encodedSnapshot())
        if let peerID = UUID(uuidString: peerIDStr),
           let mac = directory?.macs.first(where: { ($0.deviceID ?? UUID(uuidString: $0.id)) == peerID }) {
            hub.updateSeamConfig(for: mac.id, peerID: peerID)
            if !config.isActive {
                hub.handleBridgeLinkClosed(macID: mac.id)
                hub.recallLocalBridgedWindows(for: mac.id)
            }
            if broadcast, let client = connectedClient(macID: mac.id) {
                sendSync(to: client, peerID: peerID, isGeometryReply: false)
            }
        }
        reconcile(pushToHost: false)
    }

    private func handleScreenParametersChanged() {
        for link in activeLinks.values {
            if link.client.state == .connected, link.client.supportsScreenBridge {
                sendSync(to: link.client, peerID: link.peerID, isGeometryReply: true)
            }
            hub.updateSeamConfig(for: link.macID, peerID: link.peerID)
        }
    }

    private func reconcile(pushToHost pushes: Bool) {
        if pushes { pushToHost() }
        guard let directory else { return }

        // 仅对在雷电 / 局域网（以太网或 Wi-Fi）上直接发现的已配对 Mac 自动保持后台长连（默认启用跨屏拖拽）；
        // 仅在公网中继、STUN 或自定义地址上可见的异地 Mac 不参与跨屏、不在后台主动拨号。
        var desiredMacIDs: Set<String> = []
        for mac in directory.macs where mac.source == .paired && mac.endpoint != nil {
            guard let peerID = mac.deviceID ?? UUID(uuidString: mac.id) else { continue }
            desiredMacIDs.insert(mac.id)
            if activeLinks[mac.id] == nil {
                startLink(for: mac, peerID: peerID, directory: directory)
            } else {
                hub.updateSeamConfig(for: mac.id, peerID: peerID)
            }
        }

        // 离开局域网或已移除的 Mac 释放后台长连（如有其它窗口正在用连接，引用计数自然保留连接）。
        for macID in Array(activeLinks.keys) where !desiredMacIDs.contains(macID) {
            if let old = activeLinks[macID] {
                hub.updateSeamConfig(for: macID, peerID: old.peerID)
            }
            teardownLink(macID: macID)
        }
        refreshClipboardPeers()
    }

    /// 剪贴板自动同步给谁：跨屏两边都开着、连着、走雷电 / RDMA 或局域网直连（不经公网或自定义地址）、认得它的。
    private func refreshClipboardPeers() {
        var peers: [UUID: RemoteMacClient] = [:]
        for link in activeLinks.values where store.config(for: link.peerID.uuidString).isActive {
            let client = link.client
            guard client.state == .connected, client.supportsScreenBridge, client.macFeatures.contains(RemoteFeature.clipboardSync),
                  client.path == .localNetwork else { continue }
            peers[link.peerID] = client
        }
        clipboard.setPeers(peers)
    }

    private func startLink(for mac: RemoteMacDirectory.Mac, peerID: UUID, directory: RemoteMacDirectory) {
        let client = directory.acquireClient(for: mac)
        let peerLink = PeerLink(macID: mac.id, peerID: peerID, client: client)
        activeLinks[mac.id] = peerLink

        client.onScreenBridgeSync = { [weak self] sync in
            self?.handleIncomingSync(sync, from: peerLink)
        }
        client.onScreenBridgeDrag = { [weak self, weak directory] event in
            guard let self, let directory, self.activeLinks[peerLink.macID] === peerLink,
                  peerLink.client.supportsScreenBridge else { return }
            hub.handleIncomingBridgeDrag(
                macID: peerLink.macID, peerID: peerLink.peerID, client: peerLink.client, directory: directory, event: event
            )
        }
        client.holdsRoute = { [hub] in hub.usesLink(macID: peerLink.macID) }
        client.onScreenBridgeLinkClosed = { [hub] in
            hub.handleBridgeLinkClosed(macID: peerLink.macID)
            peerLink.closings.continuation.yield()
        }

        peerLink.task = Task { [weak self, weak peerLink] in
            var failures = 0
            while !Task.isCancelled {
                guard let self, let peerLink, self.activeLinks[peerLink.macID] === peerLink else { return }
                let client = peerLink.client
                self.refreshClipboardPeers()
                if client.state != .connected, client.canAutoReconnect {
                    await client.connect(quietly: true)
                }
                guard !Task.isCancelled else { return }
                switch client.state {
                case .connected:
                    failures = 0
                    if client.supportsScreenBridge { self.sendSync(to: client, peerID: peerLink.peerID, isGeometryReply: false) }
                    hub.updateSeamConfig(for: peerLink.macID, peerID: peerLink.peerID)
                    self.refreshClipboardPeers()
                    // 等这条连接断开。取消（移除这台 Mac）时也会回来。
                    var closed = peerLink.closings.stream.makeAsyncIterator()
                    while client.state == .connected, await closed.next() != nil {}
                    continue
                case .failed:
                    failures += 1
                case .idle, .connecting, .awaitingApproval:
                    break
                }
                let waitDelay: Duration = failures == 0
                    ? .seconds(2)
                    : RemoteReconnectPolicy.delay(failures: failures, outage: .zero, watched: false)
                _ = await client.retryGate.wait(waitDelay)
            }
        }
    }

    private func teardownLink(macID: String) {
        guard let link = activeLinks.removeValue(forKey: macID) else { return }
        link.task?.cancel()
        link.task = nil
        link.client.onScreenBridgeSync = nil
        link.client.onScreenBridgeDrag = nil
        link.client.onScreenBridgeLinkClosed = nil
        link.client.holdsRoute = nil
        link.closings.continuation.finish()
        directory?.releaseClient(macID: macID)
    }

    private func handleIncomingSync(_ sync: RemoteScreenBridgeSync, from peerLink: PeerLink) {
        guard peerLink.client.supportsScreenBridge else { return }
        store.applyIncomingSync(sync, from: peerLink.peerID.uuidString)
        hub.updateSeamConfig(for: peerLink.macID, peerID: peerLink.peerID)
        refreshClipboardPeers()
        if !sync.isGeometryReply, peerLink.client.state == .connected, peerLink.client.supportsScreenBridge {
            sendSync(to: peerLink.client, peerID: peerLink.peerID, isGeometryReply: true)
        }
    }

    private func sendSync(to client: RemoteMacClient, peerID: UUID, isGeometryReply: Bool) {
        let config = store.config(for: peerID.uuidString)
        let screens = screens()
        let seam = RemoteScreenBridgeGeometry.seamScreen(for: config.peerEdge, in: screens)
            ?? screens.first
            ?? RemoteScreenBounds.normalized(width: 1512, height: 982, visibleRect: CGRect(x: 0, y: 32, width: 1512, height: 950))
        let sync = RemoteScreenBridgeSync(
            enabled: config.enabled,
            peerEdge: config.peerEdge,
            alignmentOffset: config.alignmentOffset,
            seamScreenWidth: seam.frame.width,
            seamScreenHeight: seam.frame.height,
            seamVisibleRect: seam.normalizedVisibleRect,
            updatedAtMillis: config.updatedAtMillis,
            isGeometryReply: isGeometryReply,
            acceptsPointer: store.isPointerControlAllowed(peerID.uuidString)
        )
        client.sendScreenBridgeSync(sync)
    }
}
#endif
