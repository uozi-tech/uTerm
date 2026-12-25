import Foundation

/// 这台设备报给 Provider 的自我介绍。
nonisolated struct ProviderClientInfo: Equatable, Sendable {
    var deviceName: String
    /// `macos` 或 `ios`。
    var platform: String
    var appVersion: String

    @MainActor static var current: ProviderClientInfo {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        #if os(iOS)
        let platform = "ios"
        #else
        let platform = "macos"
        #endif
        return ProviderClientInfo(deviceName: LANSyncCoordinator.localDeviceName(), platform: platform, appVersion: version)
    }
}

/// 设备授权（协议 3.2 的第 1–3 步）：申请 → 用户在浏览器里批准 → 轮询换到令牌。
///
/// 账户在换到令牌之后才写进名单：中途放弃的添加不留下任何东西。
actor ProviderAuthorization {
    nonisolated let endpoint: ProviderEndpoint
    nonisolated let meta: ProviderMeta
    nonisolated let grant: ProviderAuthorizationGrant

    private let requester: ProviderRequester
    private let store: ProviderAccountStore
    private let account: ProviderAccount
    private let key: any ProviderDeviceKey
    /// 一个设备码的整个轮询用同一个键：批准之后的那次应答丢了，重发仍能拿到一对可用的令牌。
    private let idempotencyKey = ProviderRandom.idempotencyKey()
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private struct ApplyBody: Encodable {
        var deviceId: String
        var deviceName: String
        var publicKey: String
        var platform: String
        var appVersion: String
    }

    private struct TokenBody: Encodable {
        var deviceCode: String
    }

    /// 取 `meta`、生成密钥、申请设备码。
    /// - Parameter existing: 给已有账户重新授权时传它：沿用它的编号与 `deviceID`，Provider 认得出是同一台设备。
    static func begin(endpoint: ProviderEndpoint, existing: ProviderAccount? = nil, client: ProviderClientInfo,
                      store: ProviderAccountStore = .shared, transport: any ProviderHTTPTransport = ProviderURLSessionTransport(),
                      preferEnclave: Bool = !ProviderLocalState.isIsolated,
                      sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async throws -> ProviderAuthorization {
        let requester = ProviderRequester(endpoint: endpoint, transport: transport, clientVersion: client.appVersion)
        let meta = try await requester.meta()
        guard meta.isSupported else { throw ProviderError.needsNewerApp }

        let key = ProviderDeviceKeys.generate(preferEnclave: preferEnclave)
        let account = ProviderAccount(id: existing?.id ?? UUID(), baseURL: endpoint.text, name: meta.name,
                                      deviceID: existing?.deviceID ?? UUID().uuidString.lowercased(),
                                      addedAt: existing?.addedAt ?? Date())
        let body = try ProviderJSON.encoder().encode(ApplyBody(
            deviceId: account.deviceID, deviceName: client.deviceName, publicKey: key.publicKey.base64EncodedString(),
            platform: client.platform, appVersion: client.appVersion))
        let identity = ProviderRequestIdentity(deviceID: account.deviceID, key: key)
        let response = try await requester.send(try requester.request(
            method: "POST", path: ["v1", "device", "authorizations"], body: body, identity: identity))
        let grant = try requester.decode(ProviderAuthorizationGrant.self, from: response)
        return ProviderAuthorization(endpoint: endpoint, meta: meta, grant: grant, requester: requester, store: store,
                                     account: account, key: key, sleep: sleep)
    }

    private init(endpoint: ProviderEndpoint, meta: ProviderMeta, grant: ProviderAuthorizationGrant, requester: ProviderRequester,
                 store: ProviderAccountStore, account: ProviderAccount, key: any ProviderDeviceKey,
                 sleep: @escaping @Sendable (TimeInterval) async throws -> Void) {
        self.endpoint = endpoint
        self.meta = meta
        self.grant = grant
        self.requester = requester
        self.store = store
        self.account = account
        self.key = key
        self.sleep = sleep
    }

    /// 轮询到有结果为止。批准了就把账户、密钥、令牌存好并返回账户；被拒绝或设备码过期抛
    /// `ProviderError.rejected`（`AUTHORIZATION_DENIED` / `AUTHORIZATION_EXPIRED`）。取消任务即停止。
    func waitForApproval() async throws -> ProviderAccount {
        let body = try ProviderJSON.encoder().encode(TokenBody(deviceCode: grant.deviceCode))
        let identity = ProviderRequestIdentity(deviceID: account.deviceID, key: key)
        var interval = grant.pollInterval
        while true {
            try Task.checkCancellation()
            do {
                let response = try await requester.send(try requester.request(
                    method: "POST", path: ["v1", "device", "token"], body: body, identity: identity,
                    idempotencyKey: idempotencyKey))
                let pair = try requester.decode(ProviderTokenPair.self, from: response)
                try store.save(account)
                try store.saveKey(key, for: account.id)
                try store.saveTokens(pair, for: account.id)
                return store.account(account.id) ?? account
            } catch let error as ProviderError {
                switch error {
                case .rejected(_, "AUTHORIZATION_PENDING", _, _), .rejected(_, "IDEMPOTENCY_IN_PROGRESS", _, _):
                    break
                case .rejected(_, "RATE_LIMITED", _, let retryAfter):
                    interval = max(interval, min(60, retryAfter ?? interval * 2))
                case .unreachable, .deviceLocked:
                    // 手机切到浏览器去批准的那一阵网络请求常被掐断，等的时候锁了屏签不了名：都不是结果，接着等。
                    break
                default:
                    throw error
                }
            }
            guard grant.expiresAt > Date() else {
                throw ProviderError.rejected(status: 410, code: "AUTHORIZATION_EXPIRED", message: "", retryAfter: nil)
            }
            try await sleep(interval)
        }
    }
}

nonisolated enum ProviderCatalogResponse: Equatable, Sendable {
    case notModified
    case catalog(ProviderCatalogPayload, etag: String?)
}

/// 一个已授权账户的全部带令牌的请求。每个账户一个：刷新令牌要串行，两处同时刷新会互相把对方刚拿到的作废。
actor ProviderAccountClient {
    nonisolated let accountID: UUID

    private let requester: ProviderRequester
    private let store: ProviderAccountStore
    private let client: ProviderClientInfo
    private var refreshing: Task<Void, Error>?

    /// 访问令牌剩不到这么久就先刷新，免得请求在路上时过期。
    private static let refreshMargin: TimeInterval = 60

    init?(account: ProviderAccount, store: ProviderAccountStore = .shared,
          transport: any ProviderHTTPTransport = ProviderURLSessionTransport(), client: ProviderClientInfo) {
        guard let endpoint = account.endpoint else { return nil }
        accountID = account.id
        self.store = store
        self.client = client
        requester = ProviderRequester(endpoint: endpoint, transport: transport, clientVersion: client.appVersion)
    }

    // MARK: - 目录

    func targets(ifNoneMatch etag: String? = nil) async throws -> ProviderCatalogResponse {
        let response = try await authorized(method: "GET", path: ["v1", "targets"], ifNoneMatch: etag)
        if response.status == 304 { return .notModified }
        return .catalog(try requester.decode(ProviderCatalogPayload.self, from: response), etag: response.header("ETag"))
    }

    // MARK: - 会话

    private struct OpenBody: Encodable {
        struct Client: Encodable {
            var platform: String
            var appVersion: String
        }

        struct Links: Encodable {
            var kinds: [String]
        }

        var want: [String]
        var transports: [String]
        var client: Client
        var links: Links
    }

    /// 打开会话（协议 5.1）。`channels` 是要开的通道；默认请求 `framed-ws-v1`，原生 Mac 桌面入口显式传入 `ProviderProtocol.transports`。
    func openSession(targetID: String, channels: [ProviderChannelKind]) async throws -> ProviderSessionGrant {
        try await openSession(targetID: targetID, channels: channels, transports: [ProviderProtocol.framedWebSocket])
    }

    func openSession(targetID: String, channels: [ProviderChannelKind], transports: [String]) async throws -> ProviderSessionGrant {
        let body = try ProviderJSON.encoder().encode(OpenBody(
            want: channels.map(\.rawValue), transports: transports,
            client: .init(platform: client.platform, appVersion: client.appVersion),
            links: .init(kinds: ProviderLinks.kinds)))
        let response = try await authorized(method: "POST", path: ["v1", "targets", targetID, "sessions"], body: body)
        return try supported(requester.decode(ProviderSessionGrant.self, from: response))
    }

    func renewSession(_ session: String) async throws -> ProviderSessionGrant {
        let response = try await authorized(method: "POST", path: ["v1", "sessions", session, "renew"])
        return try supported(requester.decode(ProviderSessionGrant.self, from: response))
    }

    /// 发不出去也无妨：会话会因为没有续而结束。
    func endSession(_ session: String) async {
        _ = try? await authorized(method: "DELETE", path: ["v1", "sessions", session])
    }

    func unlock(session: String) async throws -> ProviderUnlockResult {
        let response = try await authorized(method: "POST", path: ["v1", "sessions", session, "actions", "unlock"])
        return try requester.decode(ProviderUnlockResult.self, from: response)
    }

    private struct ICEBody: Encodable {
        var ticket: String
        var attempt: String
        var offer: String
    }

    private struct ICEAnswer: Decodable {
        var answer: String
    }

    /// 打洞前交换地址（协议 13.5）：把本机的 SDP 属性行交给 Provider，拿回端点的。`ticket` 是派生这次数据报密钥的
    /// 那个 `secret` 配对的那一份，端点按它取 `secret`。
    func exchangeICE(session: String, ticket: String, attempt: String, offer: String) async throws -> String {
        let body = try ProviderJSON.encoder().encode(ICEBody(ticket: ticket, attempt: attempt, offer: offer))
        let response = try await authorized(method: "POST", path: ["v1", "sessions", session, "ice"], body: body)
        let answer = try requester.decode(ICEAnswer.self, from: response).answer
        guard answer.utf8.count <= ProviderICE.maxDescriptionBytes else { throw ProviderError.malformed }
        return answer
    }

    private func supported(_ grant: ProviderSessionGrant) throws -> ProviderSessionGrant {
        guard grant.isSupported else { throw ProviderError.needsNewerApp }
        guard grant.isWellFormed else { throw ProviderError.malformed }
        return grant
    }

    // MARK: - 撤销本机

    /// 告诉 Provider 这台设备不再用了，然后删掉本机的账户、密钥与令牌。请求发不出去时本机照删。
    func revokeAndRemove() async {
        _ = try? await authorized(method: "DELETE", path: ["v1", "device"], idempotencyKey: ProviderRandom.idempotencyKey())
        try? store.remove(accountID)
    }

    // MARK: - 令牌

    private func identity() throws -> (ProviderAccount, ProviderRequestIdentity, ProviderTokenSecrets) {
        do {
            guard let account = try store.storedAccount(accountID), let tokenID = account.tokenID,
                  let key = try store.key(for: accountID), let tokens = try store.tokens(for: accountID) else {
                throw ProviderError.needsAuthorization
            }
            return (account, ProviderRequestIdentity(deviceID: account.deviceID, key: key, tokenID: tokenID), tokens)
        } catch {
            throw ProviderError.credentialFailure(error)
        }
    }

    private func authorized(method: String, path: [String], body: Data? = nil, idempotencyKey: String? = nil,
                            ifNoneMatch: String? = nil) async throws -> ProviderHTTPResponse {
        var refreshedForThisRequest = false
        while true {
            var (account, identity, tokens) = try identity()
            if let expiry = account.accessTokenExpiresAt, expiry.timeIntervalSinceNow < Self.refreshMargin,
               !refreshedForThisRequest {
                try await refresh()
                refreshedForThisRequest = true
                (account, identity, tokens) = try self.identity()
            }
            identity.bearer = tokens.accessToken
            do {
                return try await requester.send(try requester.request(
                    method: method, path: path, body: body, identity: identity, idempotencyKey: idempotencyKey,
                    ifNoneMatch: ifNoneMatch))
            } catch ProviderError.rejected(401, _, _, _) where !refreshedForThisRequest {
                // 访问令牌失效或签名不被接受：刷新一次再试。刷新也是 401 时 `refresh` 会抛 `needsAuthorization`。
                try await refresh()
                refreshedForThisRequest = true
            } catch ProviderError.rejected(401, _, _, _) {
                try? store.clearTokens(for: accountID)
                throw ProviderError.needsAuthorization
            }
        }
    }

    private func refresh() async throws {
        if let refreshing {
            return try await refreshing.value
        }
        let task = Task { try await self.performRefresh() }
        refreshing = task
        defer { refreshing = nil }
        try await task.value
    }

    private func performRefresh() async throws {
        let (account, base, tokens) = try identity()
        let key: String
        if let pending = account.pendingRefreshKey {
            key = pending
        } else {
            key = ProviderRandom.idempotencyKey()
            // 键要在请求发出之前落盘：应答回来、还没存好时进程没了，下次才有同一个键可用。
            try store.update(accountID) { $0.pendingRefreshKey = key }
        }
        var identity = base
        identity.bearer = tokens.refreshToken
        do {
            let response = try await requester.send(try requester.request(
                method: "POST", path: ["v1", "device", "refresh"], identity: identity, idempotencyKey: key))
            try store.saveTokens(try requester.decode(ProviderTokenPair.self, from: response), for: accountID)
        } catch ProviderError.rejected(401, _, _, _) {
            try? store.clearTokens(for: accountID)
            throw ProviderError.needsAuthorization
        }
    }
}
