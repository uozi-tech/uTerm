import Foundation

/// 一次会话的全部通道从这里开（`ProviderChannelOpener`）：经链路（协议 13）或经 Provider 的网关。
///
/// - 一个会话至多一条活链路，所有通道共用；建链路同一时刻只有一处在建，后来的等它的结果。
/// - 按 13.6 挑：各走法同时开始；先接通的不立刻用，给更好的走法至多 `grace`；`gatewayCutoff` 内一条都没接通、
///   这个通道又有网关地址，就用网关。没采用的、晚到的都关掉。
/// - 应答里没有 `links` 时直接走网关，不多等。选定之后用到断为止；断了下次 `open` 重新挑。
/// - 握手没有应答就断开（13.2）当作凭据不被接受：续一次再挑一次。
actor ProviderRouter: ProviderChannelOpener {
    struct Timing: Sendable {
        var grace: Duration = .milliseconds(1500)
        var gatewayCutoff: Duration = .milliseconds(2500)
        /// 刚因为链路接不通而用了网关，这么久之内有网关地址的通道直接走网关，不每开一个通道都白等 2.5 秒。
        var gatewayStickiness: TimeInterval = 60
        var connect: Duration = ProviderLinkProtocol.handshakeTimeout
        var handshake: Duration = ProviderLinkProtocol.handshakeTimeout
        /// 一个走法从开始到握完手至多这么久。打洞最长：收集 1.2 秒、交换至多 8 秒、打通 6 秒、确认 1.5 秒、握手 5 秒。
        var attempt: Duration = .seconds(25)

        static let standard = Timing()
    }

    nonisolated let lease: ProviderSessionLease
    private let connector: any ProviderSocketConnector
    private let dialer: any ProviderLinkDialer
    private let timing: Timing
    private let clock: @Sendable () -> Date
    private let linkSleep: @Sendable (TimeInterval) async throws -> Void

    private var link: ProviderLink?
    private var picking: Task<Pick, Never>?
    private var gatewayUntil: Date?
    private var route: ProviderRoute?
    private var isClosed = false
    /// 上一条链路被端点以 4401（会话不再有效）关掉：下次挑之前先续。
    private var renewsBeforePick = false
    private var observesRenewals = false

    enum Pick: Sendable {
        case link(ProviderLink)
        /// 到了 `gatewayCutoff` 一条都没接通。
        case gateway
        /// 续过一次仍然每条都在握手时被不作声地断开。
        case rejected
        case failed
    }

    /// - Parameters:
    ///   - dialer: nil = 真的网络（`ProviderNetworkLinkDialer`，`relay-ws` 用同一个 `connector`）。
    ///   - clock / linkSleep: 链路保活用的时钟，测试里换掉。
    init(lease: ProviderSessionLease, connector: any ProviderSocketConnector = ProviderURLSessionConnector(),
         dialer: (any ProviderLinkDialer)? = nil, timing: Timing = .standard,
         clock: @escaping @Sendable () -> Date = { Date() },
         linkSleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.lease = lease
        self.connector = connector
        self.dialer = dialer ?? ProviderNetworkLinkDialer(connector: connector)
        self.timing = timing
        self.clock = clock
        self.linkSleep = linkSleep
    }

    // MARK: - ProviderChannelOpener

    func open(_ kind: ProviderChannelKind) async throws -> any ProviderSocket {
        guard !isClosed else { throw ProviderError.canceled }
        if !observesRenewals {
            // 第一次开通道时才接上：在那之前没有链路，续了也没人要知道。
            observesRenewals = true
            await lease.observeRenewals { [weak self] grant in await self?.renewed(grant) }
        }
        let grant = try await lease.grant()
        guard grant.offers(kind) else { throw ProviderSocketError.handshake(status: 403) }
        let url = grant.url(for: kind)

        if let link {
            do {
                return try await opened(on: link, kind)
            } catch ProviderSocketError.closed {
                // 链路正好断了：下面重新挑一次。
                await retire(link)
            }
        }
        if let url, grant.links == nil || (gatewayUntil.map { clock() < $0 } ?? false) {
            return try await gateway(url, grant)
        }
        let outcome = await pick(grant, gatewayAllowed: url != nil)
        if case .link(let link) = outcome {
            do {
                return try await opened(on: link, kind)
            } catch ProviderSocketError.closed {
                throw ProviderSocketError.handshake(status: nil)
            }
        }
        if let url {
            gatewayUntil = clock().addingTimeInterval(timing.gatewayStickiness)
            return try await gateway(url, try await lease.grant())
        }
        if case .rejected = outcome { throw ProviderSocketError.handshake(status: 401) }
        throw ProviderSocketError.handshake(status: nil)
    }

    func renewCredential() async throws {
        try await lease.renew()
    }

    func currentRoute() -> ProviderRoute? { route }

    /// 不再用了：关掉链路（上面的通道都结束），停下正在挑的。会话由调用方另行结束。
    func close() async {
        isClosed = true
        picking?.cancel()
        picking = nil
        let link = self.link
        self.link = nil
        await link?.close()
    }

    // MARK: - 开

    private func opened(on link: ProviderLink, _ kind: ProviderChannelKind) async throws -> any ProviderSocket {
        let socket = try await link.open(kind)
        route = link.route
        return socket
    }

    private func gateway(_ url: URL, _ grant: ProviderSessionGrant) async throws -> any ProviderSocket {
        let socket = try await connector.connect(to: url, subprotocols: grant.subprotocols)
        route = .gateway
        return socket
    }

    // MARK: - 挑

    /// 同一时刻只挑一次。别人正在挑就等它；它因为到了时限选了网关、而自己没有网关地址，就自己再挑一次。
    private func pick(_ grant: ProviderSessionGrant, gatewayAllowed: Bool) async -> Pick {
        if let running = picking {
            let result = await running.value
            if case .gateway = result, !gatewayAllowed {} else { return result }
        }
        let task = Task { await self.race(grant, gatewayAllowed: gatewayAllowed) }
        picking = task
        let result = await task.value
        if picking == task { picking = nil }
        return result
    }

    private func race(_ grant: ProviderSessionGrant, gatewayAllowed: Bool) async -> Pick {
        var grant = grant
        if renewsBeforePick {
            renewsBeforePick = false
            if let renewed = try? await lease.renew() { grant = renewed }
        }
        guard let links = grant.links else { return .failed }
        var selection = await select(links, gatewayAllowed: gatewayAllowed)
        if case .rejected = selection, let renewed = try? await lease.renew(), let fresh = renewed.links {
            selection = await select(fresh, gatewayAllowed: gatewayAllowed)
        }
        switch selection {
        case .candidate(let candidate):
            let link = ProviderLink(candidate, clock: clock, sleep: linkSleep)
            await link.setOnClose { [weak self] code in
                Task { await self?.linkEnded(link, code: code) }
            }
            guard !isClosed, !Task.isCancelled else {
                await link.close()
                return .failed
            }
            await link.start()
            self.link = link
            return .link(link)
        case .gateway: return .gateway
        case .rejected: return .rejected
        case .failed: return .failed
        }
    }

    /// 会话续到了：告诉活着的链路的端点新的 `ticket`，它才知道会话续到了什么时候（13.4 的 `RENEW`）。
    /// 链路的密钥不变；应答里没有 `links` 时不发。
    private func renewed(_ grant: ProviderSessionGrant) async {
        guard !isClosed, let ticket = grant.links?.ticket, let link else { return }
        await link.renew(ticket: ticket)
    }

    private func linkEnded(_ ended: ProviderLink, code: Int?) {
        if link === ended { link = nil }
        if code == 4401 { renewsBeforePick = true }
    }

    /// 发现链路已经断了（结束的回调可能还在路上）：照它的关闭码记下要不要先续。
    private func retire(_ ended: ProviderLink) async {
        if await ended.peerCloseCode == 4401 { renewsBeforePick = true }
        if link === ended { link = nil }
    }

    enum Selection: Sendable {
        case candidate(ProviderLinkCandidate)
        case gateway
        case rejected
        case failed
    }

    /// 13.6 的挑法。纯粹的并发赛跑，不碰 actor 的状态。
    nonisolated func select(_ links: ProviderLinks, gatewayAllowed: Bool) async -> Selection {
        let arena = ProviderLinkArena()
        let endpoints = links.endpoints
        let dialer = self.dialer, timing = self.timing, lease = self.lease
        let exchange = ProviderICEExchange { attempt, offer in
            do {
                return try await lease.exchangeICE(ticket: links.ticket, attempt: attempt, offer: offer)
            } catch ProviderError.rejected(400, _, _, _) {
                // 这份 ticket 不属于这个会话或已经过期（13.5）：当作凭据不被接受，由 `race` 续一次再挑。
                throw ProviderLinkError.rejected
            }
        }
        var attempts: [Task<Void, Never>] = []
        for (index, endpoint) in endpoints.enumerated() {
            attempts.append(Task {
                do {
                    let candidate = try await RemoteDeadline.run(timing.attempt, timeoutError: ProviderLinkError.timeout,
                                                                 discard: { $0.discard() }) {
                        let transport = try await dialer.dial(endpoint, secret: links.secret, exchangeICE: exchange)
                        return try await ProviderLinkHandshake.initiate(
                            transport, endpoint: endpoint, ticket: links.ticket, secret: links.secret,
                            connectTimeout: timing.connect, timeout: timing.handshake)
                    }
                    arena.post(.connected(index, candidate))
                } catch {
                    arena.post(.failed(index, rejected: (error as? ProviderLinkError) == .rejected))
                }
            })
        }
        var timers: [Task<Void, Never>] = []
        if gatewayAllowed {
            timers.append(Task {
                guard (try? await Task.sleep(for: timing.gatewayCutoff)) != nil else { return }
                arena.post(.cutoff)
            })
        }
        defer {
            timers.forEach { $0.cancel() }
            attempts.forEach { $0.cancel() }
            // 之后才接通的（或已经接通、还没轮到看的）一律关掉。
            arena.close()
        }

        var best: ProviderLinkCandidate?
        var pending = Set(endpoints.indices)
        var rejected = false
        var graceStarted = false
        var graceOver = false
        var cutoffPassed = false
        while true {
            switch await withTaskCancellationHandler(operation: { await arena.next() },
                                                     onCancel: { arena.post(.cancelled) }) {
            case .connected(let index, let candidate):
                pending.remove(index)
                if let current = best, current.endpoint.rank <= candidate.endpoint.rank {
                    candidate.discard()
                } else {
                    best?.discard()
                    best = candidate
                }
                if !graceStarted {
                    graceStarted = true
                    timers.append(Task {
                        guard (try? await Task.sleep(for: timing.grace)) != nil else { return }
                        arena.post(.graceOver)
                    })
                }
            case .failed(let index, let wasRejected):
                pending.remove(index)
                rejected = rejected || wasRejected
            case .graceOver:
                graceOver = true
            case .cutoff:
                cutoffPassed = true
            case .cancelled:
                best?.discard()
                return .failed
            }
            if let chosen = best {
                // 还在试的里面没有比它好的，就不用等宽限期了。
                let betterPending = pending.contains { endpoints[$0].rank < chosen.endpoint.rank }
                if chosen.endpoint.rank == 0 || graceOver || !betterPending { return .candidate(chosen) }
            } else if cutoffPassed {
                return .gateway
            } else if pending.isEmpty {
                return rejected ? .rejected : .failed
            }
        }
    }
}

/// 赛跑的结果收集处：各走法的任务往里放，挑的那一侧一个个取。挑完之后再放进来的接通的链路直接关掉。
private nonisolated final class ProviderLinkArena: @unchecked Sendable {
    enum Event {
        case connected(Int, ProviderLinkCandidate)
        case failed(Int, rejected: Bool)
        case graceOver
        case cutoff
        case cancelled
    }

    private let lock = NSLock()
    private var events: [Event] = []
    private var waiter: CheckedContinuation<Event, Never>?
    private var isClosed = false

    func post(_ event: Event) {
        let (waiter, late) = lock.withLock { () -> (CheckedContinuation<Event, Never>?, Event?) in
            if isClosed { return (nil, event) }
            if let waiter = self.waiter {
                self.waiter = nil
                return (waiter, nil)
            }
            events.append(event)
            return (nil, nil)
        }
        if let waiter { return waiter.resume(returning: event) }
        if case .connected(_, let candidate) = late { candidate.discard() }
    }

    func next() async -> Event {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Event? in
                if !events.isEmpty { return events.removeFirst() }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func close() {
        let leftover = lock.withLock { () -> [Event] in
            isClosed = true
            defer { events = [] }
            return events
        }
        for case .connected(_, let candidate) in leftover { candidate.discard() }
    }
}
