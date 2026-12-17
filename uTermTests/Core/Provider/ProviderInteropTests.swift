import XCTest
@testable import uTerm

/// 对着一个真的 Provider 走一遍控制面：授权、目录、会话、刷新、撤销。
///
/// 默认跳过。要跑：让一个 Provider 的测试服务器把它的地址写进 `NSTemporaryDirectory()/provider-interop-url`，
/// 并在设备申请授权后自动批准；这条用例读到那个文件就跑，跑完把文件删掉，服务器据此退出。
/// 这是单测替代不了的那一段：真的 HTTP 上的路径与头、对方写出来的时间格式、ETag、带着同一个
/// Idempotency-Key 的重发。
final class ProviderInteropTests: XCTestCase {
    func testControlPlaneAgainstARunningProvider() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("provider-interop-url")
        let text = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try XCTSkipIf(text.isEmpty, "没有在跑的 Provider：\(file.path)")
        defer { try? FileManager.default.removeItem(at: file) }
        let endpoint = try XCTUnwrap(ProviderEndpoint(text, allowsLoopbackHTTP: true), text)

        let store = ProviderAccountStore(storage: RemoteMemoryStorage())
        let transport = ProviderURLSessionTransport()
        let info = ProviderClientInfo(deviceName: "interop", platform: "macos", appVersion: "0.0.0")

        // 授权：申请、等对方批准、换到令牌。
        let flow = try await ProviderAuthorization.begin(endpoint: endpoint, client: info, store: store, transport: transport,
                                                         preferEnclave: false)
        XCTAssertFalse(flow.grant.userCode.isEmpty)
        XCTAssertGreaterThan(flow.grant.expiresAt, Date(), "对方写的时间解得出来")
        let account = try await within(60) { try await flow.waitForApproval() }
        XCTAssertTrue(account.isAuthorized)
        XCTAssertNotNil(account.accessTokenExpiresAt)
        print("interop: authorized as \(account.accountName ?? "?") on \(account.name)")

        // 目录与 ETag。
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport, client: info))
        guard case .catalog(let payload, let etag) = try await client.targets() else { return XCTFail("应当拿到目录") }
        let target = try XCTUnwrap(payload.targets.first, "对方至少列出一个目标")
        XCTAssertNotNil(target.knownKind, target.kind)
        XCTAssertTrue(target.has(.screen))
        XCTAssertNotNil(etag)
        let again = try await client.targets(ifNoneMatch: etag)
        XCTAssertEqual(again, .notModified)
        print("interop: \(payload.targets.count) targets, first \(target.kind) \(target.features)")

        // 会话：打开、续、解锁、结束。
        let opened = try await client.openSession(targetID: target.id, channels: target.acceptsInput ? [.screen, .input] : [.screen])
        XCTAssertGreaterThan(opened.expiresAt, Date())
        XCTAssertFalse(opened.subprotocols.isEmpty)
        XCTAssertEqual(opened.input != nil, target.acceptsInput)
        let renewed = try await client.renewSession(opened.session)
        XCTAssertEqual(renewed.session, opened.session)
        if target.has(.unlock) {
            let unlock = try await client.unlock(session: opened.session)
            XCTAssertFalse(unlock.outcome.isEmpty)
        }
        await client.endSession(opened.session)
        do {
            _ = try await client.renewSession(opened.session)
            XCTFail("结束了的会话不该还能续")
        } catch let error as ProviderError {
            XCTAssertEqual(error.status, 404)
        }

        // 不存在的目标。
        do {
            _ = try await client.openSession(targetID: "no such/target", channels: [.screen])
            XCTFail("应当找不到")
        } catch let error as ProviderError {
            XCTAssertEqual(error.status, 404, "\(error)")
        }

        // 刷新：让访问令牌看起来快到期，下一个请求就会先刷新；之后旧的访问令牌换掉了，请求照常成功。
        let before = try XCTUnwrap(store.tokens(for: account.id))
        try store.update(account.id) { $0.accessTokenExpiresAt = Date().addingTimeInterval(5) }
        guard case .catalog = try await client.targets() else { return XCTFail("刷新之后应当拿到目录") }
        let after = try XCTUnwrap(store.tokens(for: account.id))
        XCTAssertNotEqual(after.accessToken, before.accessToken)
        XCTAssertNotEqual(after.refreshToken, before.refreshToken)
        XCTAssertNil(store.account(account.id)?.pendingRefreshKey)

        // 撤销本机：之后这台设备的令牌不再被接受。
        let leftover = try XCTUnwrap(store.account(account.id))
        let key = try XCTUnwrap(store.key(for: account.id))
        await client.revokeAndRemove()
        XCTAssertTrue(store.accounts().isEmpty)
        let revoked = ProviderAccountStore(storage: RemoteMemoryStorage())
        try revoked.save(leftover)
        try revoked.saveKey(key, for: leftover.id)
        try revoked.saveTokens(ProviderTokenPair(
            tokenId: leftover.tokenID ?? "", accessToken: after.accessToken, accessTokenExpiresAt: Date().addingTimeInterval(600),
            refreshToken: after.refreshToken, refreshTokenExpiresAt: Date().addingTimeInterval(600), accountName: nil), for: leftover.id)
        let stale = try XCTUnwrap(ProviderAccountClient(account: leftover, store: revoked, transport: transport, client: info))
        do {
            _ = try await stale.targets()
            XCTFail("撤销之后不该还能取目录")
        } catch {
            XCTAssertEqual(error as? ProviderError, .needsAuthorization)
        }
        print("interop: done")
    }
}
