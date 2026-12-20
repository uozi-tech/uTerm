import XCTest
@testable import uTerm

final class ProviderAuthorizationTests: XCTestCase {
    private func transport(approveOn approval: Int, outcome: String = "approved") -> ProviderFakeTransport {
        nonisolated(unsafe) var count = 0
        let lock = NSLock()
        return ProviderFakeTransport { call, _ in
            if call.path.hasSuffix("/v1/meta") {
                return ProviderFakeTransport.json(200, ["name": "Example Fleet", "protocolVersions": [1],
                                                        "transports": ["framed-ws-v1"], "targetKinds": ["mac"]])
            }
            if call.path.hasSuffix("/v1/device/authorizations") {
                return ProviderFakeTransport.json(201, [
                    "deviceCode": "dc-1", "userCode": "ABCD-2345", "verificationUri": "https://provider.example.com/authorize",
                    "verificationUriComplete": "https://provider.example.com/authorize?user_code=ABCD-2345",
                    "expiresAt": Date().addingTimeInterval(600).formatted(.iso8601), "intervalSeconds": 5,
                ])
            }
            let attempt = lock.withLock { () -> Int in
                count += 1
                return count
            }
            if attempt < approval { return ProviderFakeTransport.failure(428, "AUTHORIZATION_PENDING") }
            switch outcome {
            case "denied": return ProviderFakeTransport.failure(403, "AUTHORIZATION_DENIED")
            case "expired": return ProviderFakeTransport.failure(410, "AUTHORIZATION_EXPIRED")
            default: return ProviderFakeTransport.tokens("1")
            }
        }
    }

    func testApprovalStoresTheAccountKeyAndTokens() async throws {
        let store = ProviderAccountStore(storage: RemoteMemoryStorage())
        let transport = transport(approveOn: 3)
        let flow = try await ProviderAuthorization.begin(
            endpoint: ProviderTestFixture.endpoint, client: ProviderTestFixture.client, store: store, transport: transport,
            preferEnclave: false, sleep: providerTestSleep)
        XCTAssertEqual(flow.grant.userCode, "ABCD-2345")
        XCTAssertTrue(store.accounts().isEmpty, "批准之前不留下任何东西")

        let account = try await flow.waitForApproval()
        XCTAssertEqual(account.name, "Example Fleet")
        XCTAssertEqual(account.accountName, "jacky")
        XCTAssertEqual(account.tokenID, "tok-1")
        XCTAssertEqual(try store.tokens(for: account.id)?.refreshToken, "rt-1")
        XCTAssertNotNil(try store.key(for: account.id))

        // 申请与轮询都用新密钥签名、都不带令牌；整个轮询用同一个 Idempotency-Key。
        let apply = try XCTUnwrap(transport.calls(to: "/device/authorizations").first)
        XCTAssertNil(apply.headers["UTerm-Token-Id"])
        XCTAssertNil(apply.headers["Authorization"])
        XCTAssertNotNil(apply.headers["UTerm-Signature"])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: apply.body) as? [String: String])
        XCTAssertEqual(body["deviceId"], account.deviceID)
        XCTAssertEqual(body["platform"], "macos")
        XCTAssertEqual(Data(base64Encoded: body["publicKey"] ?? "")?.count, 65)
        let polls = transport.calls(to: "/device/token")
        XCTAssertEqual(polls.count, 3)
        XCTAssertEqual(Set(polls.compactMap { $0.headers["Idempotency-Key"] }).count, 1)
        XCTAssertEqual(Set(polls.compactMap { $0.headers["UTerm-Nonce"] }).count, 3, "每个请求一个新的 nonce")
    }

    func testDenialAndExpiryEndThePollAndStoreNothing() async throws {
        for (outcome, code) in [("denied", "AUTHORIZATION_DENIED"), ("expired", "AUTHORIZATION_EXPIRED")] {
            let store = ProviderAccountStore(storage: RemoteMemoryStorage())
            let flow = try await ProviderAuthorization.begin(
                endpoint: ProviderTestFixture.endpoint, client: ProviderTestFixture.client, store: store,
                transport: transport(approveOn: 2, outcome: outcome), preferEnclave: false, sleep: providerTestSleep)
            do {
                _ = try await flow.waitForApproval()
                XCTFail("应当以 \(code) 结束")
            } catch let error as ProviderError {
                XCTAssertEqual(error.code, code)
            }
            XCTAssertTrue(store.accounts().isEmpty)
        }
    }

    /// 等批准的时候锁了屏：签不出名不是结果，解锁后接着等到批准。
    func testLockingTheDeviceWhileWaitingForApprovalDoesNotEndThePoll() async throws {
        let store = ProviderAccountStore(storage: RemoteMemoryStorage())
        let approving = transport(approveOn: 1)
        nonisolated(unsafe) var lockedPolls = 2
        let lock = NSLock()
        let transport = ProviderFakeTransport { call, index in
            if call.path.hasSuffix("/device/token"), lock.withLock({ lockedPolls -= 1; return lockedPolls >= 0 }) {
                throw ProviderError.deviceLocked
            }
            return try approving.answer(call, index)
        }
        let flow = try await ProviderAuthorization.begin(
            endpoint: ProviderTestFixture.endpoint, client: ProviderTestFixture.client, store: store, transport: transport,
            preferEnclave: false, sleep: providerTestSleep)
        let account = try await flow.waitForApproval()
        XCTAssertTrue(account.isAuthorized)
        XCTAssertEqual(transport.calls(to: "/device/token").count, 3)
    }

    func testProviderThatNeedsANewerAppIsRefusedBeforeAnyKeyIsMade() async throws {
        let transport = ProviderFakeTransport { _, _ in
            ProviderFakeTransport.json(200, ["name": "Future", "protocolVersions": [2], "transports": ["framed-ws-v2"]])
        }
        do {
            _ = try await ProviderAuthorization.begin(endpoint: ProviderTestFixture.endpoint, client: ProviderTestFixture.client,
                                                      store: ProviderAccountStore(storage: RemoteMemoryStorage()),
                                                      transport: transport, preferEnclave: false)
            XCTFail("应当拒绝")
        } catch {
            XCTAssertEqual(error as? ProviderError, .needsNewerApp)
        }
        XCTAssertEqual(transport.calls.count, 1, "只取了 meta")
    }
}

final class ProviderAccountClientTests: XCTestCase {
    private func catalogue(headers: [String: String] = [:]) -> ProviderHTTPResponse {
        ProviderFakeTransport.json(200, ["revision": "r1", "targets": [[
            "id": "mac_1", "kind": "mac", "name": "studio", "privilege": "control", "features": ["screen", "pointer"],
            "availability": ["state": "ready"],
        ]]], headers: headers)
    }

    func testRequestsCarryTheAccessTokenAndTheCatalogueHonoursETags() async throws {
        let (store, account) = try ProviderTestFixture.authorizedStore()
        let catalogue = catalogue(headers: ["Etag": "\"r1\""])
        let transport = ProviderFakeTransport { call, _ in
            call.headers["If-None-Match"] == "\"r1\"" ? ProviderHTTPResponse(status: 304, headers: [:], body: Data()) : catalogue
        }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        guard case .catalog(let payload, let etag) = try await client.targets() else { return XCTFail("应当拿到目录") }
        XCTAssertEqual(payload.targets.map(\.id), ["mac_1"])
        XCTAssertEqual(etag, "\"r1\"", "头名不分大小写")
        let second = try await client.targets(ifNoneMatch: etag)
        XCTAssertEqual(second, .notModified)

        let call = try XCTUnwrap(transport.calls.first)
        XCTAssertEqual(call.headers["Authorization"], "Bearer at-0")
        XCTAssertEqual(call.headers["UTerm-Token-Id"], "tok-0")
        XCTAssertEqual(call.headers["UTerm-Device-Id"], "device-1")
        XCTAssertEqual(call.path, "/fleet/v1/targets")
    }

    func testExpiringAccessTokenIsRefreshedFirstAndConcurrentRequestsShareOneRefresh() async throws {
        let (store, account) = try ProviderTestFixture.authorizedStore(accessExpiresIn: 10)
        let catalogue = catalogue()
        let transport = ProviderFakeTransport { call, _ in
            call.path.hasSuffix("/device/refresh") ? ProviderFakeTransport.tokens("1") : catalogue
        }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        async let first = client.targets()
        async let second = client.targets()
        _ = try await (first, second)

        let refreshes = transport.calls(to: "/device/refresh")
        XCTAssertEqual(refreshes.count, 1, "两处同时刷新会互相把对方刚拿到的令牌作废")
        XCTAssertEqual(refreshes[0].headers["Authorization"], "Bearer rt-0", "刷新出示的是刷新令牌")
        XCTAssertNotNil(refreshes[0].headers["Idempotency-Key"])
        XCTAssertTrue(refreshes[0].body.isEmpty)
        XCTAssertEqual(Set(transport.calls(to: "/v1/targets").compactMap { $0.headers["Authorization"] }), ["Bearer at-1"])
        XCTAssertEqual(store.account(account.id)?.tokenID, "tok-1")
        XCTAssertNil(store.account(account.id)?.pendingRefreshKey, "新令牌存好之后才清掉")
    }

    func testRejectedAccessTokenIsRefreshedOnceThenRetried() async throws {
        let (store, account) = try ProviderTestFixture.authorizedStore()
        let catalogue = catalogue()
        let transport = ProviderFakeTransport { call, _ in
            if call.path.hasSuffix("/device/refresh") { return ProviderFakeTransport.tokens("1") }
            return call.headers["Authorization"] == "Bearer at-0"
                ? ProviderFakeTransport.failure(401, "DEVICE_AUTH_INVALID")
                : catalogue
        }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        guard case .catalog = try await client.targets() else { return XCTFail("刷新之后应当成功") }
        XCTAssertEqual(transport.calls.map { $0.path.components(separatedBy: "/v1/").last }, ["targets", "device/refresh", "targets"])
    }

    func testRevokedDeviceNeedsAuthorizationAndLosesItsTokensButKeepsItsIdentity() async throws {
        let (store, account) = try ProviderTestFixture.authorizedStore()
        let transport = ProviderFakeTransport { _, _ in ProviderFakeTransport.failure(401, "DEVICE_AUTH_INVALID") }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        do {
            _ = try await client.targets()
            XCTFail("应当要求重新授权")
        } catch {
            XCTAssertEqual(error as? ProviderError, .needsAuthorization)
        }
        XCTAssertNil(try store.tokens(for: account.id))
        XCTAssertEqual(store.account(account.id)?.isAuthorized, false)
        XCTAssertEqual(store.account(account.id)?.deviceID, "device-1", "账户与设备编号留着，重新授权时 Provider 认得出是同一台")
        XCTAssertNotNil(try store.key(for: account.id))
    }

    /// Mac 锁屏后隔区里的密钥签不了名，以前一律报成「授权已失效，请重新授权」。
    func testSigningWhileTheDeviceIsLockedIsNotALostAuthorization() {
        let requester = ProviderRequester(endpoint: ProviderTestFixture.endpoint,
                                          transport: ProviderFakeTransport { _, _ in throw ProviderError.canceled })
        func failure(_ key: ProviderFailingKey) -> ProviderError? {
            do {
                _ = try requester.request(method: "GET", path: ["v1", "targets"],
                                          identity: ProviderRequestIdentity(deviceID: "device-1", key: key))
                return nil
            } catch {
                return error as? ProviderError
            }
        }
        XCTAssertEqual(failure(.locked), .deviceLocked)
        XCTAssertEqual(failure(.damaged), .needsAuthorization, "密钥真的坏了，只能重新授权")
        XCTAssertTrue(ProviderError.deviceLocked.isTransient)
        XCTAssertFalse(ProviderError.needsAuthorization.isTransient)
        XCTAssertNotEqual(ProviderCopy.error(ProviderError.deviceLocked), ProviderCopy.error(ProviderError.needsAuthorization))
    }

    /// 名单、密钥、令牌哪一样因为锁着读不出来都一样：不发请求、不清令牌，解锁后照常。
    func testLockedKeychainKeepsTheAuthorizationAndWorksAgainAfterUnlocking() async throws {
        for prefix in ["", "accounts", "key.", "tokens."] {
            let storage = ProviderLockableStorage()
            let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
            let catalogue = catalogue()
            let transport = ProviderFakeTransport { _, _ in catalogue }
            let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                             client: ProviderTestFixture.client))
            storage.setLocked(prefix)
            do {
                _ = try await client.targets()
                XCTFail("「\(prefix)」锁着时应当失败")
            } catch {
                XCTAssertEqual(error as? ProviderError, .deviceLocked, "「\(prefix)」")
            }
            XCTAssertTrue(transport.calls.isEmpty, "「\(prefix)」")

            storage.setLocked(nil)
            XCTAssertEqual(try store.tokens(for: account.id)?.accessToken, "at-0")
            XCTAssertEqual(store.account(account.id), account)
            guard case .catalog = try await client.targets() else { return XCTFail("解锁后应当照常") }
        }
    }

    func testAMissingKeyStillNeedsAuthorization() async throws {
        let storage = ProviderLockableStorage()
        let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
        try storage.delete("key." + account.id.uuidString)
        let transport = ProviderFakeTransport { _, _ in throw ProviderError.canceled }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        do {
            _ = try await client.targets()
            XCTFail("应当要求重新授权")
        } catch {
            XCTAssertEqual(error as? ProviderError, .needsAuthorization)
        }
    }

    /// 名单读不出来时改名单要报错，不能拿空名单写回去。
    func testAnUnreadableAccountListIsNeverOverwritten() throws {
        let storage = ProviderLockableStorage()
        let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
        storage.setLocked("accounts")
        var other = account
        other.id = UUID()
        XCTAssertThrowsError(try store.save(other))
        XCTAssertThrowsError(try store.remove(other.id))
        storage.setLocked(nil)
        XCTAssertEqual(store.accounts(), [account])
    }

    func testLostRefreshResponseIsRetriedWithTheSameKeyAndTheSameRefreshToken() async throws {
        let (store, account) = try ProviderTestFixture.authorizedStore(accessExpiresIn: 10)
        let catalogue = catalogue()
        let transport = ProviderFakeTransport { call, index in
            if call.path.hasSuffix("/device/refresh") {
                // 第一次刷新的应答丢了。
                if index == 0 { throw ProviderError.unreachable("lost") }
                return ProviderFakeTransport.tokens("2")
            }
            return catalogue
        }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        do {
            _ = try await client.targets()
            XCTFail("第一次应当失败")
        } catch {
            XCTAssertEqual((error as? ProviderError)?.isTransient, true)
        }
        let pending = try XCTUnwrap(store.account(account.id)?.pendingRefreshKey, "键在请求发出之前已经落盘")
        XCTAssertEqual(try store.tokens(for: account.id)?.refreshToken, "rt-0", "旧令牌还在")

        // 换一个客户端对象，相当于进程重启之后再来。
        let restarted = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                            client: ProviderTestFixture.client))
        _ = try await restarted.targets()
        let refreshes = transport.calls(to: "/device/refresh")
        XCTAssertEqual(refreshes.map { $0.headers["Idempotency-Key"] }, [pending, pending])
        XCTAssertEqual(refreshes.map { $0.headers["Authorization"] }, ["Bearer rt-0", "Bearer rt-0"])
        XCTAssertEqual(try store.tokens(for: account.id)?.refreshToken, "rt-2")
    }

    func testSessionGrantMustBeEncryptedAndCarryACredential() async throws {
        let (store, account) = try ProviderTestFixture.authorizedStore()
        nonisolated(unsafe) var grant: [String: Any] = [
            "session": "s1", "transport": "framed-ws-v1", "privilege": "control",
            "screen": ["url": "https://console.example.com/screen"], "subprotocols": ["a", "b"],
            "expiresAt": "2030-01-01T00:00:00Z",
        ]
        let lock = NSLock()
        let transport = ProviderFakeTransport { _, _ in lock.withLock { ProviderFakeTransport.json(201, grant) } }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        func open() async -> ProviderError? {
            do {
                _ = try await client.openSession(targetID: "mac_1", channels: [.screen, .input])
                return nil
            } catch {
                return error as? ProviderError
            }
        }
        let insecure = await open()
        XCTAssertEqual(insecure, .malformed, "凭据只在子协议里，地址不是 wss 就不连")
        lock.withLock { grant["screen"] = ["url": "wss://console.example.com/screen"]; grant["subprotocols"] = [String]() }
        let empty = await open()
        XCTAssertEqual(empty, .malformed, "没有凭据")
        lock.withLock { grant["subprotocols"] = ["a", "b"]; grant["transport"] = "quic-v9" }
        let future = await open()
        XCTAssertEqual(future, .needsNewerApp)
        lock.withLock { grant["transport"] = "framed-ws-v1" }
        let good = await open()
        XCTAssertNil(good)

        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.calls.last).body) as? [String: Any])
        XCTAssertEqual(body["want"] as? [String], ["screen", "input"])
        XCTAssertEqual(body["transports"] as? [String], ["framed-ws-v1"])
        XCTAssertEqual(transport.calls.last?.path, "/fleet/v1/targets/mac_1/sessions")
    }

    func testRemovingTheAccountRevokesFirstAndRemovesLocallyEvenWhenThatFails() async throws {
        let (store, account) = try ProviderTestFixture.authorizedStore()
        let transport = ProviderFakeTransport { _, _ in throw ProviderError.unreachable("offline") }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        await client.revokeAndRemove()
        XCTAssertEqual(transport.calls.first?.method, "DELETE")
        XCTAssertEqual(transport.calls.first?.path, "/fleet/v1/device")
        XCTAssertNotNil(transport.calls.first?.headers["Idempotency-Key"])
        XCTAssertTrue(store.accounts().isEmpty)
        XCTAssertNil(try store.key(for: account.id))
        XCTAssertNil(try store.tokens(for: account.id))
    }
}

final class ProviderCatalogTests: XCTestCase {
    private func target(_ id: String, ready: Bool = true) -> ProviderTarget {
        ProviderTarget(id: id, kind: "mac", name: id, group: "Build", detail: nil, privilege: "control",
                       features: ["screen", "pointer"],
                       availability: ready ? .ready : .init(state: "unavailable", code: "not_ready", reason: "booting"))
    }

    func testTargetsTheProviderStopsListingAreDropped() {
        var snapshot = ProviderCatalogSnapshot()
        snapshot.apply(.init(revision: "r1", targets: [target("a"), target("b"), target("c")]), etag: "\"r1\"", at: Date())
        snapshot.apply(.init(revision: "r2", targets: [target("c"), target("a")]), etag: "\"r2\"", at: Date())
        XCTAssertEqual(snapshot.entries.map(\.id), ["c", "a"], "顺序跟着 Provider 走，它不再列出的不留")

        snapshot.apply(.init(revision: "r3", targets: [target("b"), target("b")]), etag: nil, at: Date())
        XCTAssertEqual(snapshot.entries.map(\.id), ["b"], "回来了照常显示；重复的编号只留一个")

        snapshot.apply(.init(revision: "r4", targets: []), etag: nil, at: Date())
        XCTAssertTrue(snapshot.entries.isEmpty, "一份空目录就是一个目标都不列")
    }

    func testSnapshotSavedByAnOlderVersionLosesTheTargetsItKeptAsMissing() throws {
        let stored = """
        {"revision":"r2","etag":"\\"r2\\"","fetchedAt":"2026-12-14T10:00:00Z","entries":[
          {"target":{"id":"a","kind":"mac","name":"a","privilege":"control","features":["screen"],"availability":{"state":"ready"}},"missing":false},
          {"target":{"id":"b","kind":"mac","name":"b","privilege":"control","features":["screen"],"availability":{"state":"ready"}},"missing":true},
          {"target":{"id":"c","kind":"mac","name":"c","privilege":"control","features":["screen"],"availability":{"state":"ready"}}}
        ]}
        """
        let snapshot = try ProviderJSON.decoder().decode(ProviderCatalogSnapshot.self, from: Data(stored.utf8))
        XCTAssertEqual(snapshot.entries.map(\.id), ["a", "c"])
        XCTAssertEqual(snapshot.etag, "\"r2\"")
        XCTAssertNotNil(snapshot.fetchedAt)
        XCTAssertTrue(snapshot.canOpen(snapshot.entries[1]))
    }

    func testUnreachableProviderKeepsEveryTargetButOpensNone() {
        var snapshot = ProviderCatalogSnapshot()
        snapshot.apply(.init(revision: "r1", targets: [target("a"), target("b", ready: false)]), etag: nil, at: Date())
        XCTAssertTrue(snapshot.canOpen(snapshot.entries[0]))
        XCTAssertFalse(snapshot.canOpen(snapshot.entries[1]))
        XCTAssertEqual(snapshot.availability(of: snapshot.entries[1]).reason, "booting")

        snapshot.markUnreachable()
        XCTAssertEqual(snapshot.entries.count, 2)
        XCTAssertFalse(snapshot.canOpen(snapshot.entries[0]))
        XCTAssertEqual(snapshot.availability(of: snapshot.entries[0]).code, "offline")
        snapshot.markUnchanged(at: Date())
        XCTAssertTrue(snapshot.canOpen(snapshot.entries[0]))
    }

    func testRefreshTreatsTransientFailuresAsUnreachableAndSurfacesTheRest() async throws {
        let (store, account) = try ProviderTestFixture.authorizedStore()
        nonisolated(unsafe) var response = ProviderFakeTransport.failure(503, "PROVIDER_UNAVAILABLE")
        let lock = NSLock()
        let transport = ProviderFakeTransport { _, _ in lock.withLock { response } }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        var snapshot = ProviderCatalogSnapshot()
        snapshot.apply(.init(revision: "r1", targets: [target("a")]), etag: "\"r1\"", at: Date())

        let offline = try await snapshot.refreshed(using: client)
        XCTAssertTrue(offline.unreachable)
        XCTAssertEqual(offline.entries.map(\.id), ["a"])

        lock.withLock { response = ProviderFakeTransport.failure(401, "DEVICE_AUTH_INVALID") }
        do {
            _ = try await snapshot.refreshed(using: client)
            XCTFail("授权没了要让界面知道")
        } catch {
            XCTAssertEqual(error as? ProviderError, .needsAuthorization)
        }
    }

    /// 本机锁着不是 Provider 连不上：目标照旧可用，报出来的是锁屏。
    func testRefreshWhileTheDeviceIsLockedDoesNotMarkTheProviderUnreachable() async throws {
        let storage = ProviderLockableStorage()
        let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store,
                                                         transport: ProviderFakeTransport { _, _ in throw ProviderError.canceled },
                                                         client: ProviderTestFixture.client))
        var snapshot = ProviderCatalogSnapshot()
        snapshot.apply(.init(revision: "r1", targets: [target("a")]), etag: nil, at: Date())
        storage.setLocked("")
        do {
            _ = try await snapshot.refreshed(using: client)
            XCTFail("锁着要让界面知道")
        } catch {
            XCTAssertEqual(error as? ProviderError, .deviceLocked)
        }
    }

    func testSnapshotSurvivesTheDiskAndForgetsThatItWasUnreachable() {
        let cache = ProviderCatalogCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-cache-\(UUID().uuidString)"))
        let id = UUID()
        var snapshot = ProviderCatalogSnapshot()
        snapshot.apply(.init(revision: "r1", targets: [target("a"), target("b")]), etag: "\"r1\"", at: Date(timeIntervalSince1970: 1_797_235_800))
        snapshot.apply(.init(revision: "r2", targets: [target("a")]), etag: "\"r2\"", at: Date(timeIntervalSince1970: 1_797_235_800))
        snapshot.markUnreachable()
        cache.save(snapshot, for: id)

        var expected = snapshot
        expected.unreachable = false
        XCTAssertEqual(cache.load(id), expected)
        cache.remove(id)
        XCTAssertEqual(cache.load(id), ProviderCatalogSnapshot())
    }
}
