import CryptoKit
import Foundation
import ServiceManagement

/// App 侧到远控进程的桥：注册 LaunchAgent、连 XPC、把身份 / 设置 / 会话交过去，接远控进程转来的终端接入与请求，
/// 把它报来的状态照进 App 里的 `RemoteHostServer`（设置页、横幅、命令行照旧读那个对象）。
///
/// 什么时候不用远控进程（远控服务留在 App 里，行为与以前相同）：测试宿主、没装在 `/Applications` 或 `~/Applications` 的构建
///（开发构建与正式版同 bundle id，注册同一个 launchd 任务会顶掉正式版的）、包里没有远控进程、用户在系统设置里关了它的
/// 后台运行、或排查问题时设了 `DefaultsKey.remoteHostAgentDisabled`。
@MainActor
final class RemoteHostAgentBridge: NSObject, RemoteHostAgentLink {
    /// 怎么连到远控进程。正式版连 launchd 的 mach 服务；测试里连同一进程里的匿名监听器。
    struct Transport {
        var makeConnection: @MainActor () -> NSXPCConnection
        /// 只认同团队签名的远控进程（测试里不设）。
        var serverRequirement: String?
        /// 断开时查一下 launchd 任务还在不在（用户可能在系统设置里关了它的后台运行）。测试里不查。
        var checksRegistration = false
        /// 换掉一个怎么连都不回话的远控进程（正式版注销再注册 launchd 任务）。测试里记一笔。
        var restartAgent: (@MainActor () -> Void)?
        /// 发出握手后等多久没回话就当这次没连上（测试里调短）。
        var helloTimeout: Duration = RemoteHostAgent.helloTimeout
    }

    private let server: RemoteHostServer
    private let sessions: RemoteRegistrySessions
    private let settings: RemoteControlSettings
    private let transport: Transport
    private let appBuild: String
    private var connection: NSXPCConnection?
    private var agent: (any RemoteHostAgentXPC)?
    private var attachments: [String: AppSideAttachment] = [:]
    private var restored = false
    private var restoration: Task<Void, Never>?
    /// 一启动就接回终端（正常打开的 App 本来就在接回）。后台唤起的 App 等远控进程来要（`restoreSessions`）：
    /// 接回要开窗口，没有设备要用终端时不该把窗口弹出来。
    private let restoresEagerly: Bool
    private var sessionsPushScheduled = false
    private var reconnect: Task<Void, Never>?
    private var helloDeadline: Task<Void, Never>?
    private var reconnectDelay: Duration = .milliseconds(250)
    /// 远控进程版本和 App 不同，等它空下来（没有设备连着）就换掉。
    private var pendingUpgrade = false
    private var upgradeCheck: Task<Void, Never>?
    /// 连续几次连上了却没等到握手回话。
    private var unansweredHellos = 0
    /// 这次启动里已经换过一次远控进程（换了还不回话就别再换，免得反复弹「添加了后台项目」）。
    private var restartedAgent = false
    private(set) var isConnected = false
    private var isStopped = false
    private var isRegistered = false
    /// 正在用的桥（App 进程里至多一个；没用远控进程时为 nil）。
    static var current: RemoteHostAgentBridge?
    /// 连着的远控进程（远控关着、还没连上时为 nil）。授权引导据此决定「辅助功能」问谁。
    static var connectedLink: (any RemoteHostAgentLink)? {
        guard let current, current.isConnected else { return nil }
        return current
    }
    /// 握手成功的次数：重启远控进程后据此认出「新的那个连上了」。
    private var helloCount = 0
    private var lastPermissionRestart: ContinuousClock.Instant?
    /// 两次为重读授权而重启至少隔这么久：launchd 对刚起来就退出的任务要压 10 秒才再拉起。
    static let permissionRestartInterval: Duration = .seconds(15)

    enum PermissionRestart: Equatable {
        case restarted
        /// 有设备连着，不打断它。
        case busy
        /// 刚重启过，这次不动。
        case tooSoon
        /// 没有远控进程（远控在 App 里跑），或重启后没连上。
        case unavailable
    }

    /// 远控进程用不了了（后台运行被关掉）：远控服务改回在 App 里跑。App 接线时设。
    var onFallback: (@MainActor () -> Void)?
    /// 退回 App 内服务之后 App 显示的配对审批框与被控指示条。
    static var fallbackPanels: [AnyObject] = []
    /// 连上远控进程并握过手（测试用）。
    var onConnected: (@MainActor (RemoteHostAgentInfo) -> Void)?

    init(server: RemoteHostServer, registry: TerminalSessionRegistry, settings: RemoteControlSettings,
         restoration: (@MainActor () async -> Void)?, transport: Transport,
         restoresEagerly: Bool = !BackgroundLaunchMode.shouldStartHidden,
         appBuild: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") {
        self.restoresEagerly = restoresEagerly
        self.server = server
        sessions = RemoteRegistrySessions(registry: registry, restoration: restoration)
        self.settings = settings
        self.transport = transport
        self.appBuild = appBuild
        super.init()
    }

    // MARK: - 何时启用

    /// 这个构建要不要用远控进程。
    static func isEligible(bundle: Bundle = .main, defaults: UserDefaults = RemoteLocalState.defaults) -> Bool {
        guard !BackgroundLaunchMode.isRunningInTestHost, AppInstallLocation.isCurrentInstalled,
              !defaults.bool(forKey: DefaultsKey.remoteHostAgentDisabled) else { return false }
        return FileManager.default.fileExists(atPath: plistURL(bundle: bundle).path)
    }

    static func plistURL(bundle: Bundle) -> URL {
        bundle.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(RemoteHostAgent.plistName)")
    }

    /// 注册 LaunchAgent。plist 和上次注册时不同就先注销再注册（launchd 在注册时缓存任务定义，不注销的话新包里改的
    /// 设置不生效）。用户在系统设置里关掉了后台运行时回 false，远控服务留在 App 里。
    static func register(bundle: Bundle = .main, defaults: UserDefaults = RemoteLocalState.defaults) -> Bool {
        let service = SMAppService.agent(plistName: RemoteHostAgent.plistName)
        let digest = (try? Data(contentsOf: plistURL(bundle: bundle))).map {
            SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined()
        }
        if service.status == .enabled, let digest, defaults.string(forKey: DefaultsKey.remoteHostAgentPlistDigest) != digest {
            try? service.unregister()
        }
        if service.status != .enabled {
            do {
                try service.register()
            } catch {
                AppLogger.info("远控进程注册失败（\(service.status.rawValue)）：\(error.localizedDescription)",
                               category: RemoteLog.category)
            }
        }
        guard service.status == .enabled else {
            AppLogger.notice("远控进程不可用（状态 \(service.status.rawValue)），远控服务留在 App 里", category: RemoteLog.category)
            return false
        }
        defaults.set(digest, forKey: DefaultsKey.remoteHostAgentPlistDigest)
        return true
    }

    static let production = Transport(makeConnection: {
        NSXPCConnection(machServiceName: RemoteHostAgent.machServiceName, options: [])
    }, serverRequirement: RemoteHostAgent.agentRequirement, checksRegistration: true,
       restartAgent: { RemoteHostAgentBridge.restartRegistration() })

    /// 注销再注册：launchd 结束正在跑的远控进程，下次连接时按包里的二进制拉起。
    static func restartRegistration() {
        do {
            try SMAppService.agent(plistName: RemoteHostAgent.plistName).unregister()
        } catch {
            AppLogger.info("注销远控进程失败：\(error.localizedDescription)", category: RemoteLog.category)
        }
        _ = register()
    }

    // MARK: - 起停

    func start() {
        isStopped = false
        server.agent = self
        sessions.observe(RemoteHostSessionObserver(
            sessionsChanged: { [weak self] _ in self?.scheduleSessionsPush() },
            titlesChanged: { [weak self] in self?.scheduleSessionsPush(delay: RemoteConstants.tabTitlePushInterval) },
            programStatusChanged: { [weak self] in self?.scheduleSessionsPush() },
            orderChanged: { [weak self] in self?.scheduleSessionsPush() },
            // 标题的节流在远控进程里做（同 63 的其余推送规则），这里只管尽快交过去。
            codeTabsChanged: { [weak self] in self?.scheduleSessionsPush() },
            consolesChanged: { [weak self] in self?.scheduleSessionsPush() }))
        // 远控关着时不拉起远控进程：没必要让一个空闲的进程常驻。
        if settings.isEnabled { connect() }
        if restoresEagerly { beginRestoration() }
    }

    /// 接回上次留下的终端，接完报 `restored`。只做一次。
    private func beginRestoration() {
        guard restoration == nil else { return }
        restoration = Task { [weak self] in
            await self?.sessions.waitUntilRestored()
            guard let self else { return }
            self.restored = true
            self.pushSessions()
        }
    }

    /// 远控设置变了（App 里 `RemoteControlSettings.observe` 的回调转到这里）。
    func settingsChanged() {
        guard !isStopped else { return }
        if settings.isEnabled {
            if connection == nil {
                reconnectDelay = .milliseconds(250)
                connect()
            } else {
                agent?.configure(RemoteHostAgentJSON.encode(settings.agentSnapshot))
            }
        } else if connection != nil {
            // 关掉远控：远控进程停服务、退出（`connectionLost` 看到远控关着就不重连）。
            agent?.configure(RemoteHostAgentJSON.encode(settings.agentSnapshot))
            post(.shutdown)
        }
    }

    /// 测试用：像 App 被结束那样断开（不告诉远控进程原因、不再重连）。
    func simulateAppTermination() {
        isStopped = true
        reconnect?.cancel()
        connection?.invalidate()
    }

    /// App 要退出了：告诉远控进程原因（更新时宽限期取长的、用户退出时远控随之结束），等它回话再走。
    func depart(_ reason: RemoteHostAgentDeparture) {
        isStopped = true
        reconnect?.cancel()
        guard let connection else { return }
        // 异步代理 + 信号量：回复在 XPC 的队列上到，主线程等它最多一秒（同步代理在同一进程里会和对端抢主线程）。
        let done = DispatchSemaphore(value: 0)
        let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable _ in done.signal() } as? any RemoteHostAgentXPC
        proxy?.depart(reason.rawValue) { done.signal() }
        _ = done.wait(timeout: .now() + 1)
    }

    // MARK: - 连接

    private func connect() {
        guard !isStopped else { return }
        // 第一次要用时才注册（系统会提示「添加了后台项目」，没开远控的人不该看到）。注册不上就改回在 App 里服务。
        if transport.checksRegistration, !isRegistered {
            guard Self.register() else { return fallBack() }
            isRegistered = true
        }
        let connection = transport.makeConnection()
        if let requirement = transport.serverRequirement { connection.setCodeSigningRequirement(requirement) }
        connection.remoteObjectInterface = NSXPCInterface(with: RemoteHostAgentXPC.self)
        connection.exportedInterface = NSXPCInterface(with: RemoteHostAppXPC.self)
        connection.exportedObject = RemoteHostAppEndpoint(bridge: self)
        // 交给 XPC 的闭包都要标 @Sendable：XPC 在自己的队列上调它们，默认继承主线程隔离的话运行时会直接中断。
        let token = ObjectIdentifier(connection)
        connection.invalidationHandler = { @Sendable [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectionLost(token) } }
        }
        connection.interruptionHandler = connection.invalidationHandler
        connection.resume()
        self.connection = connection
        let agent = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
            AppLogger.info("调远控进程失败：\(error.localizedDescription)", category: RemoteLog.category)
        } as? any RemoteHostAgentXPC
        self.agent = agent
        agent?.hello(RemoteHostAgentJSON.encode(makeHello())) { [weak self] data in
            let info = RemoteHostAgentJSON.decode(RemoteHostAgentInfo.self, from: data)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.helloReplied(info, on: token) } }
        }
        armHelloDeadline(for: token)
    }

    /// launchd 拉不起远控进程时（任务挂在已经不在的包上、启动约束对不上签名），连接既不断开也不回话，
    /// 只是一直排着等 launchd 重试。到点还没握上手就主动断开：算一次不回话，攒够了走注销再注册。
    private func armHelloDeadline(for token: ObjectIdentifier) {
        helloDeadline?.cancel()
        let timeout = transport.helloTimeout
        helloDeadline = Task { [weak self] in
            guard (try? await Task.sleep(for: timeout)) != nil, let self, !self.isConnected,
                  let connection = self.connection, ObjectIdentifier(connection) == token else { return }
            AppLogger.notice("远控进程 \(timeout) 内没回握手，断开重连", category: RemoteLog.category)
            connection.invalidate()
        }
    }

    private func helloReplied(_ info: RemoteHostAgentInfo?, on replied: ObjectIdentifier) {
        guard connection.map(ObjectIdentifier.init) == replied, let info else { return }
        helloDeadline?.cancel()
        isConnected = true
        helloCount += 1
        unansweredHellos = 0
        reconnectDelay = .milliseconds(250)
        AppLogger.notice("远控进程已连上（build \(info.build)，pid \(info.pid)，\(info.authorizedConnections) 台设备连着）",
                         category: RemoteLog.category)
        pendingUpgrade = info.build != appBuild
        if pendingUpgrade { scheduleUpgradeCheck(immediate: info.authorizedConnections == 0) }
        if !BackgroundLaunchMode.isRunningInTestHost {
            post(.updateScreenBridge(RemoteScreenBridgeStore.shared.encodedSnapshot()))
            post(.updateScreenBridgePointerBlocked(Array(RemoteScreenBridgeStore.shared.pointerBlockedIDs)))
            shareRDMASessionPool()
        }
        if let note = server.clipboardSyncNote { post(.updateClipboardSync(note)) }
        onConnected?(info)
    }

    /// 把本 App 辅助进程的匿名端点交给远控进程，两边的 RDMA 共用一个会话池。辅助进程重启后端点作废，要重新交。
    private func shareRDMASessionPool() {
        guard let agent, isConnected else { return }
        let client = LocalShellService.shared.client
        client.agentConnection.setServiceLostHandler { [weak self] in
            Task { @MainActor in
                // 隔一会儿：辅助进程反复起不来时别跟着空转。
                try? await Task.sleep(for: .seconds(1))
                self?.shareRDMASessionPool()
            }
        }
        Task {
            if let endpoint = await client.sharedListenerEndpoint() { agent.shareShellAgentEndpoint(endpoint) }
        }
    }

    private func connectionLost(_ lost: ObjectIdentifier) {
        guard connection.map(ObjectIdentifier.init) == lost else { return }
        let answered = isConnected
        connection = nil
        agent = nil
        isConnected = false
        for attachment in attachments.values { attachment.detach() }
        attachments.removeAll()
        server.agentDisconnected()
        guard !isStopped else { return }
        if transport.checksRegistration, SMAppService.agent(plistName: RemoteHostAgent.plistName).status != .enabled {
            AppLogger.notice("远控进程的后台运行被关掉了，远控服务改回在 App 里跑", category: RemoteLog.category)
            return fallBack()
        }
        // 远控进程没了（被换新版本、崩溃）：launchd 在下一次连接时按需拉起。远控关着就不连。
        guard settings.isEnabled else { return }
        unansweredHellos = answered ? 0 : unansweredHellos + 1
        if unansweredHellos >= RemoteHostAgent.unansweredHelloLimit { restartUnresponsiveAgent() }
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, .seconds(5))
        reconnect?.cancel()
        reconnect = Task { [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            self?.connect()
        }
    }

    /// 连得上却总不回话：多半是更新前起来的旧远控进程（2.1.5 及以前不会自己退出），它的可执行文件已被新包替换，
    /// App 按签名核对它失败、回话全被拒收。App 是沙盒进程，结束不了它，只能经 launchd 注销再注册。
    private func restartUnresponsiveAgent() {
        guard !restartedAgent, let restart = transport.restartAgent else { return }
        restartedAgent = true
        let attempts = unansweredHellos
        AppLogger.notice("远控进程连上 \(attempts) 次都不回话，注销再注册，换成包里的版本", category: RemoteLog.category)
        restart()
    }

    private func fallBack() {
        isStopped = true
        reconnect?.cancel()
        sessions.stopObserving()
        server.agent = nil
        onFallback?()
    }

    private func makeHello() -> RemoteHostAgentHello {
        let identity = server.identity
        // 先在 App 这头备好长期密钥：两个进程各自生成就成了两把。
        _ = try? identity.localIdentity()
        _ = try? identity.relayHostKey()
        var secrets: [String: Data] = [:]
        for account in RemoteHostAgentBridge.secretAccounts {
            if let data = identity.rawValue(account: account) { secrets[account] = data }
        }
        let revocations = server.relayRevocations.defaults.dictionary(forKey: DefaultsKey.remoteRelayPendingRevocations)
            .flatMap { try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0) }
        return RemoteHostAgentHello(appBuild: appBuild, localName: server.localName, localID: server.localID,
                                    secrets: secrets, relayConfig: server.loadRelayConfig().map(RemoteHostAgentJSON.encode),
                                    revocations: revocations, relayRegistrationBlock: server.relayRegistrationBlock?.rawValue,
                                    settings: settings.agentSnapshot, sessions: currentSessions())
    }

    /// 被控端用得到的身份存储账号（`RemoteIdentityStore` 的 `.controllers` 方向）。
    static let secretAccounts = ["identity", "relayHostKey", "trustedPeers", "blockedPeers", RemoteIdentityStore.vouchAccount]

    // MARK: - 版本替换

    /// 远控进程是旧版本：没有设备连着时请它退出，launchd 随后按包里的新二进制拉起。有设备连着就等它们断开。
    private func scheduleUpgradeCheck(immediate: Bool = false) {
        guard pendingUpgrade, upgradeCheck == nil else { return }
        upgradeCheck = Task { [weak self] in
            if !immediate { try? await Task.sleep(for: .seconds(30)) }
            guard let self else { return }
            self.upgradeCheck = nil
            guard self.pendingUpgrade, self.isConnected else { return }
            guard self.server.connectedPeerIDs.isEmpty else {
                self.scheduleUpgradeCheck()
                return
            }
            AppLogger.notice("远控进程不是这一版，换成包里的新版本", category: RemoteLog.category)
            self.pendingUpgrade = false
            self.post(.shutdown)
        }
    }

    // MARK: - 授权

    /// 等远控进程连上（刚打开远控时要等它起来）。没有远控进程、或等不到时返回 nil。
    static func waitForLink(timeout: Duration = .seconds(10)) async -> (any RemoteHostAgentLink)? {
        let deadline = ContinuousClock.now + timeout
        while let current, !current.isStopped {
            if current.isConnected { return current }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    /// 重启远控进程，让它重新读系统授权（授权查询缓存在进程里）。uTerm 本身和终端不受影响。
    func restartForPermissions(timeout: Duration = .seconds(12)) async -> PermissionRestart {
        guard isConnected, !isStopped else { return .unavailable }
        guard server.connectedPeerIDs.isEmpty else { return .busy }
        if let last = lastPermissionRestart, ContinuousClock.now - last < Self.permissionRestartInterval { return .tooSoon }
        lastPermissionRestart = .now
        let previous = helloCount
        AppLogger.notice("重启远控进程，重新读取系统授权", category: RemoteLog.category)
        post(.shutdown)
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline, !isStopped {
            if helloCount > previous { return .restarted }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return .unavailable
    }

    // MARK: - RemoteHostAgentLink

    func post(_ command: RemoteHostAgentCommand) {
        agent?.command(RemoteHostAgentJSON.encode(command)) { _ in }
    }

    func send(_ command: RemoteHostAgentCommand) async -> RemoteHostAgentCommandReply? {
        guard let agent else { return nil }
        let payload = RemoteHostAgentJSON.encode(command)
        return await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            agent.command(payload) { once.resume(RemoteHostAgentJSON.decode(RemoteHostAgentCommandReply.self, from: $0)) }
            // 连接断了 XPC 不会回：断开时 `connectionLost` 之后这里靠超时收尾。
            Task {
                try? await Task.sleep(for: .seconds(130))
                once.resume(nil)
            }
        }
    }

    func screenBridgeRelaySink() -> (any RemoteScreenBridgeRelaySink)? {
        isConnected ? agent.map(AgentRelaySink.init) : nil
    }

    func screenBridgeCursorSink() -> (@Sendable (RemoteScreenBridgeCursorStateUpdate) -> Void)? {
        guard isConnected, let agent else { return nil }
        let xpc = UncheckedAgent(agent: agent)
        return { update in
            guard let data = try? JSONEncoder().encode(update) else { return }
            xpc.agent.command(RemoteHostAgentJSON.encode(RemoteHostAgentCommand.updateScreenBridgeCursorState(data))) { _ in }
        }
    }

    nonisolated private struct UncheckedAgent: @unchecked Sendable { let agent: any RemoteHostAgentXPC }

    /// XPC 代理本来就能在任何线程上调；同一条连接上先发的先到。
    nonisolated private struct AgentRelaySink: RemoteScreenBridgeRelaySink, @unchecked Sendable {
        let agent: any RemoteHostAgentXPC

        func deliver(_ injection: Data) { agent.screenBridgeInject(injection) }
        func deliver(_ injection: Data, reply: @escaping @Sendable (Bool) -> Void) {
            agent.screenBridgeInjectConfirmed(injection, reply: reply)
        }
    }

    // MARK: - 会话目录

    private func currentSessions() -> RemoteHostAgentSessions {
        RemoteHostAgentSessions(entries: sessions.orderedSessions(), terminalEngine: sessions.terminalEngine,
                                restored: restored, workspaces: server.localShellOpener.workspaces(),
                                codeTabs: sessions.codeTabs(), consoles: sessions.consoles(), chats: sessions.chatAttentions())
    }

    private func scheduleSessionsPush(delay: Duration = .zero) {
        guard !sessionsPushScheduled else { return }
        sessionsPushScheduled = true
        Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let self else { return }
            self.sessionsPushScheduled = false
            self.pushSessions()
        }
    }

    private func pushSessions() {
        agent?.updateSessions(RemoteHostAgentJSON.encode(currentSessions()))
    }

    // MARK: - 远控进程转来的

    func applyState(_ state: RemoteHostAgentState) {
        server.applyAgentState(state)
        if pendingUpgrade, state.connectedPeerIDs.isEmpty { scheduleUpgradeCheck() }
    }

    func attach(_ id: String, _ request: RemoteHostAgentAttach) {
        guard let agent, attachments[id] == nil else { return }
        let pump = AppSidePump(id: id, agent: agent)
        let sessions = sessions
        Task { [weak self] in
            let result = await sessions.attach(RemoteHostAttachRequest(
                sessionID: request.sessionID, cols: request.cols, rows: request.rows, controller: request.controller,
                controllerPlatform: request.controllerPlatform, controllerModel: request.controllerModel,
                settleTimeout: request.settleTimeout,
                snapshotFormat: request.snapshotFormat.flatMap(RemoteTerminalSnapshotFormat.init(rawValue:)) ?? .binary,
                onReadable: { pump.drain() }))
            switch result {
            case .failure(let error):
                agent.terminalAttached(id, error: error.message)
            case .success(let handle):
                guard let self, let current = self.agent, current === agent else {
                    handle.detach()
                    return
                }
                let attachment = AppSideAttachment(handle: handle, pump: pump)
                handle.onRemoteDisconnect = { [weak self] in
                    self?.attachments.removeValue(forKey: id)?.detach()
                    agent.terminalEnded(id, reason: String(localized: "已在 Mac 上断开"))
                }
                attachments[id] = attachment
                agent.terminalAttached(id, error: nil)
                pump.start(feed: handle.feed)
            }
        }
    }

    func credit(_ id: String, bytes: Int) {
        attachments[id]?.pump.grant(bytes)
    }

    func input(_ id: String, data: Data) {
        attachments[id]?.handle.write(data)
    }

    func resize(_ id: String, cols: Int, rows: Int, controller: String) {
        attachments[id]?.handle.resize(cols: cols, rows: rows, controller: controller)
    }

    func detach(_ id: String) {
        attachments.removeValue(forKey: id)?.detach()
    }

    func handle(_ request: RemoteHostAppRequest) async -> RemoteHostAppReply {
        switch request {
        case .openLocalShell(let directory):
            switch await server.localShellOpener.open(directory) {
            case .success(let id): return RemoteHostAppReply(sessionID: id)
            case .failure(let failure): return RemoteHostAppReply(error: failure.message)
            }
        case .localWorkspaces:
            return RemoteHostAppReply(directories: server.localShellOpener.workspaces())
        case .closeSession(let id):
            return await sessions.requestClose(sessionID: id) ? RemoteHostAppReply() : RemoteHostAppReply(error: "没找到")
        case .deliverImage(let id, let data, let format):
            guard let handle = attachments[id]?.handle, let format = TerminalImage.Format(rawValue: format) else {
                return RemoteHostAppReply(error: String(localized: "这个终端不能接收图片"))
            }
            switch await handle.deliverImage(TerminalImage(format: format, data: data)) {
            case .success(let path): return RemoteHostAppReply(path: path)
            case .failure(let error): return RemoteHostAppReply(error: error.message)
            }
        case .persistSecret(let account, let data):
            do {
                try server.identity.saveRaw(data, account: account)
            } catch {
                AppLogger.info("保存远控进程写回的身份失败：\(error.localizedDescription)", category: RemoteLog.category)
                return RemoteHostAppReply(error: error.localizedDescription)
            }
            server.agentPersistedIdentity()
            return RemoteHostAppReply()
        case .persistRelayConfig(let data):
            server.persistRelayConfigFromAgent(data)
            return RemoteHostAppReply()
        case .customPortSelected(let previous, let selected):
            // 远控进程选端口期间用户可能又手动改过，不能用迟到的回执覆盖新设置。
            if settings.customPort == previous { settings.setCustomPort(selected) }
            return RemoteHostAppReply()
        case .grantInternetAccess(let id):
            server.grantInternetAccess(id)
            return RemoteHostAppReply()
        case .restoreSessions:
            beginRestoration()
            return RemoteHostAppReply()
        case .arrangeSessions(let order):
            await sessions.requestArrange(order: order)
            return RemoteHostAppReply()
        case .codeTabAction(let action):
            let result = await server.codeTabActions.perform(action)
            if let session = result.session { return RemoteHostAppReply(sessionID: session) }
            return RemoteHostAppReply(error: result.error ?? String(localized: "Mac 上的 Code 没能完成这个操作"))
        case .consoleRequest(let request):
            return RemoteHostAppReply(console: await server.consoleActions.perform(request))
        case .agentRequest(let request):
            return RemoteHostAppReply(agent: await server.agentActions.perform(request))
        case .persistScreenBridge(let data):
            RemoteScreenBridgeStore.shared.mergeSnapshot(from: data)
            return RemoteHostAppReply()
        case .screenBridgeTakeover:
            server.onScreenBridgeTakeover?()
            return RemoteHostAppReply()
        }
    }
}

/// App 侧的一个接入：会话的接管句柄 + 按信用往远控进程送数据的泵。
@MainActor
private final class AppSideAttachment {
    let handle: any RemoteHostTerminalAttachment
    let pump: AppSidePump

    init(handle: any RemoteHostTerminalAttachment, pump: AppSidePump) {
        self.handle = handle
        self.pump = pump
    }

    func detach() {
        pump.stop()
        handle.detach()
    }
}

/// 有信用就取、取了就送；没信用就停，积压留在订阅者那里（超过上限它自己改发快照）。
nonisolated private final class AppSidePump: @unchecked Sendable {
    private let id: String
    private let agent: any RemoteHostAgentXPC
    private let queue = DispatchQueue(label: "com.uozi.uTerm.remote.agent-pump")
    /// 以下只在 `queue` 上读写。
    private var feed: (any RemoteTerminalFeed)?
    private var credit = RemoteHostAgent.terminalCreditWindow
    private var stopped = false

    init(id: String, agent: any RemoteHostAgentXPC) {
        self.id = id
        self.agent = agent
    }

    func start(feed: any RemoteTerminalFeed) {
        queue.async {
            self.feed = feed
            self.drainOnQueue()
        }
    }

    func drain() {
        queue.async { self.drainOnQueue() }
    }

    func grant(_ bytes: Int) {
        queue.async {
            self.credit += bytes
            self.drainOnQueue()
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.feed = nil
        }
    }

    private func drainOnQueue() {
        guard !stopped, let feed else { return }
        while credit > 0, let chunk = feed.take(maxBytes: min(credit, RemoteConstants.maxOutputChunkBytes)) {
            credit -= chunk.byteCount
            let data: Data
            switch chunk {
            case .output(let bytes), .snapshot(let bytes, _, _): data = bytes
            }
            agent.terminalChunk(id, kind: RemoteHostTerminalChunkKind(chunk).rawValue, data: data)
        }
    }
}

/// XPC 导出对象：远控进程调 App 的入口，跳回主线程交给桥。
nonisolated private final class RemoteHostAppEndpoint: NSObject, RemoteHostAppXPC, @unchecked Sendable {
    private weak var bridge: RemoteHostAgentBridge?

    init(bridge: RemoteHostAgentBridge) {
        self.bridge = bridge
    }

    private func onMain(_ body: @escaping @MainActor (RemoteHostAgentBridge) -> Void) {
        DispatchQueue.main.async { [weak bridge] in
            MainActor.assumeIsolated { if let bridge { body(bridge) } }
        }
    }

    func state(_ payload: Data) {
        guard let state = RemoteHostAgentJSON.decode(RemoteHostAgentState.self, from: payload) else { return }
        onMain { $0.applyState(state) }
    }

    func terminalAttach(_ attachment: String, request: Data) {
        guard let request = RemoteHostAgentJSON.decode(RemoteHostAgentAttach.self, from: request) else { return }
        onMain { $0.attach(attachment, request) }
    }

    func terminalCredit(_ attachment: String, bytes: Int) {
        onMain { $0.credit(attachment, bytes: bytes) }
    }

    func terminalInput(_ attachment: String, data: Data) {
        onMain { $0.input(attachment, data: data) }
    }

    func terminalResize(_ attachment: String, cols: Int, rows: Int, controller: String) {
        onMain { $0.resize(attachment, cols: cols, rows: rows, controller: controller) }
    }

    func terminalDetach(_ attachment: String) {
        onMain { $0.detach(attachment) }
    }

    func request(_ payload: Data, reply: @escaping @Sendable (Data) -> Void) {
        guard let request = RemoteHostAgentJSON.decode(RemoteHostAppRequest.self, from: payload) else {
            reply(RemoteHostAgentJSON.encode(RemoteHostAppReply(error: String(localized: "App 不认得这个请求"))))
            return
        }
        onMain { bridge in
            Task { reply(RemoteHostAgentJSON.encode(await bridge.handle(request))) }
        }
    }
}
