import Foundation
import Synchronization

/// 一个目标的终端、文件、命令（协议第 10–12 节）：共用一个会话与一条链路。
///
/// - 会话按目标的 `features` 要通道（`want`），第一次开通道时才打开。
/// - 有通道开着时按期续（5.2：「终端、文件、命令则是有通道开着时」）；全关了停续，再空闲 `idleTimeout` 就结束会话、关掉链路。
///   这段时间里再用直接复用。会话结束后（被 Provider 记为结束，或空闲结束了）再开通道就重开一个，终端凭同一个
///   `terminal` 编号接回（10.3：接回只认账户与设备）。
/// - 它自己就是三种通道的 `ProviderChannelOpener`：通道各自的重连、续凭据都经它转给当前的会话。
actor ProviderShell: ProviderChannelOpener {
    nonisolated let target: ProviderTarget
    /// 这个目标要开的通道（按 `features`，顺序同协议）。
    nonisolated let channels: [ProviderChannelKind]

    /// 一次会话与它的链路。生产是 `ProviderSessionLease` + `ProviderRouter`，测试换成假的。
    nonisolated protocol Route: ProviderChannelOpener {
        func setKeepingAlive(_ active: Bool) async
        /// 关掉链路、结束会话。
        func end() async
    }

    typealias RouteFactory = @Sendable (_ target: ProviderTarget, _ channels: [ProviderChannelKind]) -> any Route

    /// 全部通道关掉之后，会话再留这么久。
    static let defaultIdleTimeout: TimeInterval = 180

    private let makeRoute: RouteFactory
    private let idleTimeout: TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var route: (any Route)?
    /// 第几个会话：开通道途中、空闲计时途中换过会话时，靠它认出手上那个已经不是当前的了。
    private var generation = 0
    private var active = 0
    private var idle: Task<Void, Never>?
    private var isClosed = false

    /// 目标的 `features` 里有哪几种通道。
    nonisolated static func channels(for target: ProviderTarget) -> [ProviderChannelKind] {
        [(ProviderFeature.terminal, ProviderChannelKind.terminal), (.files, .files), (.exec, .exec)]
            .filter { target.has($0.0) }
            .map(\.1)
    }

    init(target: ProviderTarget, broker: any ProviderSessionBroker,
         connector: any ProviderSocketConnector = ProviderURLSessionConnector(),
         idleTimeout: TimeInterval = ProviderShell.defaultIdleTimeout) {
        self.init(target: target, idleTimeout: idleTimeout) { target, channels in
            let lease = ProviderSessionLease(broker: broker, targetID: target.id, channels: channels)
            return RoutedSession(lease: lease, router: ProviderRouter(lease: lease, connector: connector))
        }
    }

    init(target: ProviderTarget, idleTimeout: TimeInterval = ProviderShell.defaultIdleTimeout,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         makeRoute: @escaping RouteFactory) {
        self.target = target
        channels = Self.channels(for: target)
        self.idleTimeout = idleTimeout
        self.sleep = sleep
        self.makeRoute = makeRoute
    }

    // MARK: - 对外

    /// 一个终端：`terminal` 为 nil 开新的，否则接回那一个。建出来还没连，交给 `TerminalSession.connect(using:)`。
    nonisolated func terminalBackend(terminal: String? = nil,
                                     options: ProviderTerminalBackend.Options = .init()) -> ProviderTerminalBackend {
        ProviderTerminalBackend(opener: self, terminal: terminal, options: options)
    }

    /// 一个新的 SFTP 会话（各开各的文件通道：浏览与传输分开，`ParallelTransfer` 多开几条）。目标有命令通道时，
    /// 会话的 `exec` 走它。
    func sftp() async throws -> SFTPSession {
        try await SFTPSession.open(provider: self, commands: exec)
    }

    /// 命令通道；目标没有时为 nil。
    nonisolated var exec: ProviderExec? {
        channels.contains(.exec) ? ProviderExec(opener: self) : nil
    }

    /// 不再用了（账户移除、重新授权、目标消失）：关掉链路、结束会话。开着的通道随之结束。
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        idle?.cancel()
        idle = nil
        let route = self.route
        self.route = nil
        await route?.end()
    }

    // MARK: - ProviderChannelOpener

    func open(_ kind: ProviderChannelKind) async throws -> any ProviderSocket {
        guard !isClosed else { throw ProviderError.canceled }
        idle?.cancel()
        idle = nil
        let route = currentOrNewRoute()
        let opening = generation
        let socket: any ProviderSocket
        do {
            socket = try await route.open(kind)
        } catch {
            // 一条都没开成：和全关了一样，停续、计时，不让会话与链路一直挂着。
            await becameIdle()
            throw error
        }
        guard !isClosed, generation == opening else {
            // 开的途中会话被关掉了。
            socket.close()
            throw ProviderError.canceled
        }
        active += 1
        if active == 1 { await route.setKeepingAlive(true) }
        return CountedSocket(socket) { [weak self] in
            Task { await self?.released() }
        }
    }

    func renewCredential() async throws {
        guard !isClosed else { throw ProviderError.canceled }
        try await currentOrNewRoute().renewCredential()
    }

    func currentRoute() async -> ProviderRoute? {
        await route?.currentRoute()
    }

    private func currentOrNewRoute() -> any Route {
        if let route { return route }
        let route = makeRoute(target, channels)
        self.route = route
        generation += 1
        return route
    }

    /// 一条通道关了。
    private func released() async {
        active -= 1
        await becameIdle()
    }

    /// 全关了（或一条都没开成）：停续，空闲够久再结束会话。
    private func becameIdle() async {
        guard active == 0, let route, !isClosed else { return }
        await route.setKeepingAlive(false)
        // 停续还在路上时又开了通道：它那一下「续」可能先到、被这一下「停」盖掉了，补一次；也不计时。
        guard active == 0 else {
            if !isClosed { await route.setKeepingAlive(true) }
            return
        }
        idle?.cancel()
        let idling = generation
        idle = Task { [sleep, idleTimeout] in
            guard (try? await sleep(idleTimeout)) != nil else { return }
            await self.endIfIdle(idling)
        }
    }

    private func endIfIdle(_ idling: Int) async {
        guard active == 0, generation == idling, let route else { return }
        self.route = nil
        idle = nil
        await route.end()
    }
}

extension ProviderShell {
    /// 生产用的那一套：会话 + 路由。
    private nonisolated struct RoutedSession: Route {
        let lease: ProviderSessionLease
        let router: ProviderRouter

        func open(_ kind: ProviderChannelKind) async throws -> any ProviderSocket { try await router.open(kind) }
        func renewCredential() async throws { try await router.renewCredential() }
        func currentRoute() async -> ProviderRoute? { await router.currentRoute() }
        func setKeepingAlive(_ active: Bool) async { await lease.setKeepingAlive(active) }

        func end() async {
            await router.close()
            await lease.end()
        }
    }

    /// 包一层，好知道通道什么时候没了：本端关掉、或者读到了结束，都只算一次。
    private nonisolated final class CountedSocket: ProviderSocket {
        private let socket: any ProviderSocket
        private let onRelease: @Sendable () -> Void
        private let released = Mutex(false)

        init(_ socket: any ProviderSocket, onRelease: @escaping @Sendable () -> Void) {
            self.socket = socket
            self.onRelease = onRelease
        }

        func send(_ text: String) async throws { try await socket.send(text) }
        func send(_ data: Data) async throws { try await socket.send(data) }
        func ping() async throws { try await socket.ping() }

        func receive() async throws -> ProviderSocketMessage {
            do {
                return try await socket.receive()
            } catch {
                release()
                throw error
            }
        }

        func close() {
            socket.close()
            release()
        }

        private func release() {
            let first = released.withLock { done -> Bool in
                defer { done = true }
                return !done
            }
            if first { onRelease() }
        }
    }
}
