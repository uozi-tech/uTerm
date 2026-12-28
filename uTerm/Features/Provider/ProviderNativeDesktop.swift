import Foundation
@preconcurrency import Network

/// 把一个支持 `uterm-native-v1` 的 Provider Mac 目标接到原生 `RemoteMacClient` + `RemoteDesktopSession`：
/// - 用内存临时身份（`RemoteMemorySecretStorage`），绝不写钥匙串，也不污染用户的已配对 Mac 列表；
/// - 经 `persistentPairingToken` 在局域网 TCP / P2P ICE / WebSocket 中继三条路上无缝重连与切路；
/// - 按租约有效期的 2/3 自动续期并刷新凭据；窗口关闭时断开连接并通知 Provider 结束会话。
@MainActor
final class ProviderNativeDesktopCoordinator: RemoteDesktopLifecycleOwner {
    nonisolated static let defaultRelayStartDelay: Duration = .milliseconds(600)
    nonisolated static let defaultDirectPriorityWindow: Duration = .milliseconds(1100)

    let target: ProviderTarget
    let client: RemoteMacClient

    private let broker: any ProviderSessionBroker
    private let connector: any ProviderSocketConnector
    private let sessionID: String
    private let grantBox: GrantBox
    private var renewalTask: Task<Void, Never>?
    private var closed = false

    private nonisolated final class GrantBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: ProviderSessionGrant

        init(_ grant: ProviderSessionGrant) {
            current = grant
        }

        func read() -> ProviderSessionGrant {
            lock.withLock { current }
        }

        func write(_ grant: ProviderSessionGrant) {
            lock.withLock { current = grant }
        }
    }

    init?(target: ProviderTarget, grant: ProviderSessionGrant, broker: any ProviderSessionBroker,
          connector: any ProviderSocketConnector = ProviderURLSessionConnector()) {
        guard grant.transport == ProviderProtocol.utermNative,
              let native = grant.native,
              let macID = UUID(uuidString: native.macId),
              let publicKey = Data(base64Encoded: native.publicKey), publicKey.count == 32,
              let token = Data(base64Encoded: native.token), token.count == 16 else {
            return nil
        }
        self.target = target
        self.broker = broker
        self.connector = connector
        self.sessionID = grant.session
        let box = GrantBox(grant)
        self.grantBox = box

        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        let expectedPeer = RemotePeer(id: macID, name: target.name, publicKey: publicKey, pairedAt: Date())
        let placeholder = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: 1)!)
        let client = RemoteMacClient(macName: target.name, endpoint: placeholder, identity: identity,
                                     expectedPeer: expectedPeer)
        client.persistsPairedPeer = false
        client.persistentPairingToken = token
        client.localNetworkLimit = .milliseconds(600)
        // Provider 目标没有 Bonjour 发现，native.tcp 只是远端自报的内网 IP；若本机 Wi-Fi 碰巧与机房同属
        // RFC1918 网段（如 192.168.2.0/24），后台 TCP-only 探测会误判“局域网可达”并在 1s/20s/80s 反复掐断公网 P2P。
        client.holdsRoute = { true }
        let prohibitTunnels = !ProviderLocalState.isIsolated
        client.localTransportFactory = { endpoint, required in
            RemoteNWTransport(connection: NWConnection(
                to: endpoint,
                using: RemoteLink.parameters(requiredInterfaceType: required, prohibitTunnels: prohibitTunnels)
            ))
        }
        self.client = client

        let lanEndpoint = Self.lanEndpoint(from: native)
        let dialer = Self.makeInternetDialer(sessionID: grant.session, grantBox: box, broker: broker,
                                             connector: connector)
        client.updateRoutes(endpoint: lanEndpoint, internetDialer: dialer)
        client.watchSystemStats(true)
        startRenewalLoop()
    }

    deinit {
        renewalTask?.cancel()
        if !closed {
            let broker = self.broker
            let sessionID = self.sessionID
            Task { await broker.endSession(sessionID) }
        }
    }

    func makeUnlockHandler() -> (@MainActor () async -> (outcome: String, note: String?)?)? {
        let grant = grantBox.read()
        guard target.has(.unlock), target.canControl, grant.privilege == "control" else { return nil }
        let broker = self.broker
        let sessionID = self.sessionID
        return {
            guard let result = try? await broker.unlock(session: sessionID) else { return nil }
            return (result.outcome, ProviderCopy.unlock(result))
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        renewalTask?.cancel()
        renewalTask = nil
        client.watchSystemStats(false)
        client.disconnect()
        let broker = self.broker
        let sessionID = self.sessionID
        Task { await broker.endSession(sessionID) }
    }

    private func startRenewalLoop() {
        renewalTask?.cancel()
        renewalTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.closed else { return }
                let grant = self.grantBox.read()
                let remaining = grant.expiresAt.timeIntervalSinceNow
                let delay = max(15, min(remaining * 2 / 3, 600))
                do {
                    try await Task.sleep(for: .seconds(delay))
                    try Task.checkCancellation()
                } catch {
                    return
                }
                guard !self.closed else { return }
                do {
                    let renewed = try await self.broker.renewSession(self.sessionID)
                    guard !self.closed else { return }
                    self.grantBox.write(renewed)
                    if let native = renewed.native, let tok = Data(base64Encoded: native.token), tok.count == 16 {
                        self.client.persistentPairingToken = tok
                        let dialer = Self.makeInternetDialer(sessionID: self.sessionID, grantBox: self.grantBox,
                                                             broker: self.broker, connector: self.connector)
                        let endpoint = self.client.path == .localNetwork ? Self.lanEndpoint(from: native) : nil
                        self.client.updateRoutes(endpoint: endpoint, internetDialer: dialer)
                    }
                } catch {
                    // 续期偶发失败时稍后重试；若会话真被撤回，下次重连或心跳会感知。
                    try? await Task.sleep(for: .seconds(10))
                }
            }
        }
    }

    private static func lanEndpoint(from native: ProviderNativeGrant) -> NWEndpoint? {
        for entry in native.tcp ?? [] {
            guard ProviderAddressGuard.allowsName(entry.host),
                  ProviderLocalSubnet.isOnPhysicalLAN(host: entry.host),
                  let port = NWEndpoint.Port(rawValue: entry.port) else { continue }
            return NWEndpoint.hostPort(host: NWEndpoint.Host(entry.host), port: port)
        }
        return nil
    }

    typealias NativeICEDialer = @Sendable ([ProviderHostPort], Data, ProviderICEExchange) async throws -> RemoteP2PTransport

    nonisolated static func makeInternetDialer(
        sessionID: String,
        readGrant: @escaping @Sendable () -> ProviderSessionGrant,
        broker: any ProviderSessionBroker,
        connector: any ProviderSocketConnector,
        relayStartDelay: Duration = defaultRelayStartDelay,
        directPriorityWindow: Duration = defaultDirectPriorityWindow,
        iceDialer: @escaping NativeICEDialer = ProviderICE.dialP2P
    ) -> RemoteMacClient.InternetDialer {
        { context in
            let grant = readGrant()
            guard let native = grant.native else { throw ProviderLinkError.malformed }

            let iceSecret: Data? = {
                guard let data = Data(base64Encoded: native.secret), data.count == 32 else { return nil }
                return data
            }()
            let relayTarget: (url: URL, subprotocols: [String])? = {
                guard let rawRelay = native.relayUrl,
                      let url = URL(string: rawRelay),
                      let host = url.host,
                      ProviderAddressGuard.allowsName(host),
                      !grant.subprotocols.isEmpty else { return nil }
                return (url, grant.subprotocols)
            }()

            if let secret = iceSecret, let relayTarget {
                let exchange = ProviderICEExchange { attempt, offer in
                    try await broker.exchangeICE(session: sessionID, ticket: native.ticket,
                                                 attempt: attempt, offer: offer)
                }
                let iceStep = context.trace.begin(.direct, detail: "ICE")
                let directTask = Task<(transport: RemoteP2PTransport?, detail: String), Never> {
                    do {
                        let transport = try await iceDialer(native.stun ?? [], secret, exchange)
                        return (transport, "ICE")
                    } catch {
                        return (nil, error.localizedDescription)
                    }
                }
                let relayStep = context.trace.begin(.relayDial, detail: "WS")
                let race = RemoteRelayRace {
                    if relayStartDelay > .zero {
                        try await Task.sleep(for: relayStartDelay)
                    }
                    let socket = try await connector.connect(to: relayTarget.url, subprotocols: relayTarget.subprotocols)
                    return ProviderSocketTransport(socket: socket)
                }
                let early = try? await RemoteDeadline.run(directPriorityWindow, timeoutError: RemoteProtocolError.timeout) {
                    await directTask.value
                }
                let pick: RemotePathPick
                if let early, let transport = early.transport {
                    pick = .direct(transport, detail: early.detail)
                } else {
                    pick = await RemotePathPick.first(direct: directTask, relay: race)
                }
                switch pick {
                case .direct(let transport, let detail):
                    race.abandon()
                    context.trace.end(iceStep, ok: true, detail: detail)
                    context.trace.end(relayStep, ok: false, detail: "ICE")
                    return RemoteDialedPath(transport: transport, handshakeKeys: nil, path: .direct)
                case .relay(let transport, let directDetail):
                    context.trace.end(relayStep, ok: true, detail: "WS")
                    context.trace.end(iceStep, ok: false, detail: directDetail ?? "WS")
                    Task { if let late = await directTask.value.transport { late.cancel() } }
                    return RemoteDialedPath(transport: transport, handshakeKeys: nil, path: .relay)
                case .failed(let error, let directDetail):
                    context.trace.end(iceStep, ok: false, detail: directDetail)
                    context.trace.end(relayStep, ok: false, detail: error.localizedDescription)
                    throw error
                }
            }

            if let secret = iceSecret {
                let iceStep = context.trace.begin(.direct, detail: "ICE")
                do {
                    let exchange = ProviderICEExchange { attempt, offer in
                        try await broker.exchangeICE(session: sessionID, ticket: native.ticket,
                                                     attempt: attempt, offer: offer)
                    }
                    let transport = try await iceDialer(native.stun ?? [], secret, exchange)
                    context.trace.end(iceStep, ok: true, detail: "ICE")
                    return RemoteDialedPath(transport: transport, handshakeKeys: nil, path: .direct)
                } catch {
                    context.trace.end(iceStep, ok: false, detail: error.localizedDescription)
                    throw error
                }
            }

            if let relayTarget {
                let relayStep = context.trace.begin(.relayDial, detail: "WS")
                do {
                    let socket = try await connector.connect(to: relayTarget.url, subprotocols: relayTarget.subprotocols)
                    context.trace.end(relayStep, ok: true, detail: "WS")
                    return RemoteDialedPath(transport: ProviderSocketTransport(socket: socket),
                                            handshakeKeys: nil, path: .relay)
                } catch {
                    context.trace.end(relayStep, ok: false, detail: error.localizedDescription)
                    throw error
                }
            }
            throw ProviderLinkError.timeout
        }
    }

    private static func makeInternetDialer(
        sessionID: String,
        grantBox: GrantBox,
        broker: any ProviderSessionBroker,
        connector: any ProviderSocketConnector
    ) -> RemoteMacClient.InternetDialer {
        makeInternetDialer(sessionID: sessionID, readGrant: { grantBox.read() }, broker: broker, connector: connector)
    }
}
