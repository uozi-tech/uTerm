import Foundation

/// 会话的四个请求（协议第 5 节）。`ProviderAccountClient` 是它的实现；测试里换成假的。
nonisolated protocol ProviderSessionBroker: Sendable {
    func openSession(targetID: String, channels: [ProviderChannelKind]) async throws -> ProviderSessionGrant
    func openSession(targetID: String, channels: [ProviderChannelKind], transports: [String]) async throws -> ProviderSessionGrant
    func renewSession(_ session: String) async throws -> ProviderSessionGrant
    func endSession(_ session: String) async
    func unlock(session: String) async throws -> ProviderUnlockResult
    /// 打洞前交换地址（协议 13.5），返回端点的 SDP 属性行。
    func exchangeICE(session: String, ticket: String, attempt: String, offer: String) async throws -> String
}

nonisolated extension ProviderSessionBroker {
    func openSession(targetID: String, channels: [ProviderChannelKind], transports: [String]) async throws -> ProviderSessionGrant {
        try await openSession(targetID: targetID, channels: channels)
    }
}

extension ProviderAccountClient: ProviderSessionBroker {}

/// 一次会话与它当前那份连接凭据。所有通道都从这里拿凭据（经 `ProviderRouter`），续也只在这里做。
///
/// 续有两个作用：换一份新凭据，以及告诉 Provider 这次会话还在用。所以查看器开着、没有暂停时每过有效期的
/// 三分之二续一次，手里总有一份能立刻重连的凭据；暂停在后台时不续，Provider 因此知道会话已经没人在看。
actor ProviderSessionLease {
    private let broker: any ProviderSessionBroker
    private let targetID: String
    private let channels: [ProviderChannelKind]
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private var current: ProviderSessionGrant?
    private var issuedAt = Date.distantPast
    private var inFlight: Task<ProviderSessionGrant, Error>?
    private var keepAlive: Task<Void, Never>?
    private var ended = false
    private var onRenewed: (@Sendable (ProviderSessionGrant) async -> Void)?

    /// 重连之前，凭据所剩不足这么久就先续。
    static let reconnectMargin: TimeInterval = 30

    /// - Parameter channels: 要开的通道（协议 5.1 的 `want`）。
    init(broker: any ProviderSessionBroker, targetID: String, channels: [ProviderChannelKind],
         initialGrant: ProviderSessionGrant? = nil,
         now: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.broker = broker
        self.targetID = targetID
        self.channels = channels
        self.now = now
        self.sleep = sleep
        if let initialGrant {
            self.current = initialGrant
            self.issuedAt = now()
        }
    }

    /// 一份现在就能拿去连的凭据：没有会话就打开，所剩不足 `reconnectMargin` 就续。
    func grant() async throws -> ProviderSessionGrant {
        if let current, current.expiresAt.timeIntervalSince(now()) >= Self.reconnectMargin { return current }
        return try await fetch()
    }

    /// 不管还剩多久都换一份：连接到了最长寿命、或凭据被拒绝之后用。
    @discardableResult
    func renew() async throws -> ProviderSessionGrant {
        try await fetch()
    }

    /// 同一时刻只有一个请求在路上：画面与输入同时来要时共用它的结果，不会各续一次、互相作废。
    private func fetch() async throws -> ProviderSessionGrant {
        if let inFlight { return try await inFlight.value }
        let task = Task { try await self.request() }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }

    private func request() async throws -> ProviderSessionGrant {
        guard !ended else { throw ProviderError.canceled }
        let grant: ProviderSessionGrant
        var renewed = false
        if let session = current?.session {
            do {
                grant = try await broker.renewSession(session)
                renewed = true
            } catch ProviderError.rejected(404, _, _, _) {
                // 会话因为没有续已经结束（暂停在后台回来）：重新打开。
                current = nil
                grant = try await broker.openSession(targetID: targetID, channels: channels)
            }
        } else {
            grant = try await broker.openSession(targetID: targetID, channels: channels)
        }
        guard !ended else {
            await broker.endSession(grant.session)
            throw ProviderError.canceled
        }
        current = grant
        issuedAt = now()
        // 等它做完再返回：续到之后链路上的 `RENEW` 排在之后开的通道前面。
        if renewed { await onRenewed?(grant) }
        return grant
    }

    /// 每次续到会话（按期续与重连前的续都算；重新打开不算，那是另一个会话）之后调。路由器靠它在活着的链路上
    /// 发 `RENEW`（协议 13.4）。
    func observeRenewals(_ handler: @escaping @Sendable (ProviderSessionGrant) async -> Void) {
        onRenewed = handler
    }

    /// 开始或停止按期续。停下时不结束会话：回来时续得上就接着用，续不上（404）就重开。
    func setKeepingAlive(_ active: Bool) {
        keepAlive?.cancel()
        keepAlive = nil
        guard active, !ended else { return }
        keepAlive = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let delay = await self.nextRenewalDelay() else { return }
                do {
                    try await self.sleep(delay)
                    try Task.checkCancellation()
                    try await self.renew()
                } catch is CancellationError {
                    return
                } catch {
                    // 这一次没续上：隔一小会儿再看。真过期了，连接那一侧会因为凭据被拒而自己来续。
                    try? await self.sleep(5)
                }
            }
        }
    }

    private func nextRenewalDelay() -> TimeInterval? {
        guard let current, !ended else { return nil }
        let validity = current.expiresAt.timeIntervalSince(issuedAt)
        return max(1, issuedAt.addingTimeInterval(validity * 2 / 3).timeIntervalSince(now()))
    }

    /// 打洞前经 Provider 交换地址。用的是手里这份凭据所属的会话；`ticket` 由调用方给：拨号全程用同一对
    /// ticket / secret，中途续到了新的也不换。
    func exchangeICE(ticket: String, attempt: String, offer: String) async throws -> String {
        guard let session = current?.session, !ended else { throw ProviderError.canceled }
        return try await broker.exchangeICE(session: session, ticket: ticket, attempt: attempt, offer: offer)
    }

    func unlock() async throws -> ProviderUnlockResult {
        guard let session = current?.session else { throw ProviderError.canceled }
        return try await broker.unlock(session: session)
    }

    /// 关闭查看器时调用。发不出去也无妨，会话会因为没有续而结束。
    func end() async {
        ended = true
        keepAlive?.cancel()
        keepAlive = nil
        inFlight?.cancel()
        guard let session = current?.session else { return }
        current = nil
        await broker.endSession(session)
    }
}
