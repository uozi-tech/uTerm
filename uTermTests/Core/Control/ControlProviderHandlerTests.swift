import SwiftData
import XCTest
@testable import uTerm

/// `provider-*`：网络是假的、账户存在内存里，不碰钥匙串与正式版的设置。
@MainActor
final class ControlProviderHandlerTests: XCTestCase {
    private let address = "https://provider.example.com/fleet"
    private var settings: ControlSettings!
    private var directory: ProviderDirectory!
    private var enrollment: ProviderEnrollment!
    private var transport: ProviderFakeTransport!
    private var handler: ControlHandler!
    private var revealed = 0
    private var opened: [URL] = []
    private let token = TokenAnswer()

    /// 换令牌那个端点此刻怎么答。
    private nonisolated final class TokenAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = ProviderFakeTransport.failure(428, "AUTHORIZATION_PENDING")
        var value: ProviderHTTPResponse {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        let suite = "ControlProviderHandlerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        settings = ControlSettings(defaults: defaults)
        settings.isEnabled = true
        settings.allowMutations = false
        transport = ProviderFakeTransport { [token] call, _ in
            if call.path.hasSuffix("/v1/meta") {
                return ProviderFakeTransport.json(200, ["name": "Example Fleet", "protocolVersions": [1], "transports": ["framed-ws-v1"]])
            }
            if call.path.hasSuffix("/device/authorizations") {
                return ProviderFakeTransport.json(201, [
                    "deviceCode": "device-secret", "userCode": "ABCD-2345",
                    "verificationUri": "https://provider.example.com/authorize",
                    "verificationUriComplete": "https://provider.example.com/authorize?user_code=ABCD-2345",
                    "expiresAt": Date().addingTimeInterval(600).formatted(.iso8601), "intervalSeconds": 1,
                ])
            }
            if call.path.hasSuffix("/device/token") { return token.value }
            return ProviderFakeTransport.json(200, ["revision": "r1", "targets": [[
                "id": "t1", "kind": "mac", "name": "studio", "privilege": "control", "features": ["screen"],
                "availability": ["state": "ready"],
            ]]])
        }
        directory = ProviderDirectory(
            store: ProviderAccountStore(storage: RemoteMemoryStorage()),
            cache: ProviderCatalogCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(suite)),
            transport: transport, defaults: defaults, authenticator: nil)
        enrollment = ProviderEnrollment(directory: directory)
        handler = try makeHandler(confirmTimeout: .seconds(10))
    }

    private func makeHandler(confirmTimeout: Duration) throws -> ControlHandler {
        let container = try ModelContainer(
            for: ServerProfile.self, KnownHost.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        return ControlHandler(
            settings: settings, modelContainer: container, forwardingCoordinator: ForwardingCoordinator(),
            pool: ControlConnectionPool.shared, registry: TerminalSessionRegistry(),
            providers: ControlProviders(directory: directory, enrollment: enrollment, confirmTimeout: confirmTimeout,
                                        reveal: { [unowned self] in revealed += 1 },
                                        openBrowser: { [unowned self] in opened.append($0) }))
    }

    private func request(_ action: ControlAction, _ provider: String? = nil, wait: Double? = nil) -> ControlRequest {
        var request = ControlRequest(action: action, waitSeconds: wait)
        request.provider = provider
        return request
    }

    private func untilConfirming() async throws {
        for _ in 0..<100 {
            if case .confirming = enrollment.step { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("没有停在确认那一步")
    }

    private func approve() { token.value = ProviderFakeTransport.tokens("1") }

    /// 走完一次添加。
    private func addOnce() async throws {
        let adding = Task { await handler.handle(request(.providerAdd, address)) }
        try await untilConfirming()
        enrollment.confirm()
        _ = await adding.value
        approve()
        let done = await handler.handle(request(.providerWait, wait: 10))
        XCTAssertTrue(done.ok, done.message)
    }

    func testAddingStopsForTheUserInTheAppThenWaitsForTheBrowser() async throws {
        let adding = Task { await handler.handle(request(.providerAdd, address)) }
        try await untilConfirming()
        XCTAssertEqual(enrollment.step, .confirming(host: "provider.example.com"))
        XCTAssertEqual(revealed, 1, "确认要摆到用户面前")
        XCTAssertTrue(transport.calls.isEmpty, "用户点头之前一个请求都不发")

        enrollment.confirm()
        let pending = await adding.value
        XCTAssertTrue(pending.ok, pending.message)
        XCTAssertEqual(pending.enrollment?.state, "awaiting_approval")
        XCTAssertEqual(pending.enrollment?.userCode, "ABCD-2345")
        XCTAssertEqual(opened.map(\.host), ["provider.example.com"])
        let encoded = String(decoding: try JSONEncoder().encode(pending), as: UTF8.self)
        XCTAssertFalse(encoded.contains("device-secret"), "设备码能换令牌，不出应用")

        let still = await handler.handle(request(.providerWait, wait: 0))
        XCTAssertEqual(still.enrollment?.state, "awaiting_approval", "没批准就照实说还在等")

        approve()
        // 界面看到完成会马上收回 `.idle`，等结果的这边仍要拿得到。
        let waiting = Task { await handler.handle(request(.providerWait, wait: 10)) }
        for _ in 0..<500 where enrollment.step != .done { try await Task.sleep(for: .milliseconds(10)) }
        enrollment.reset()
        let done = await waiting.value
        XCTAssertEqual(done.enrollment?.state, "added", done.message)
        XCTAssertEqual(done.providers?.first?.name, "Example Fleet")
        XCTAssertEqual(done.providers?.first?.ready, 1)
    }

    func testAddingAgainWithAValidAuthorizationChangesNothing() async throws {
        try await addOnce()
        let again = await handler.handle(request(.providerAdd, address + "/"))
        XCTAssertTrue(again.ok, again.message)
        XCTAssertEqual(again.enrollment?.state, "added")
        XCTAssertEqual(enrollment.step, .done, "没有再走一遍确认")
        XCTAssertEqual(directory.accounts.count, 1)
    }

    func testDecliningInTheAppIsReportedAsTheUsersDecision() async throws {
        let adding = Task { await handler.handle(request(.providerAdd, address)) }
        try await untilConfirming()
        enrollment.cancel()
        let response = await adding.value
        XCTAssertEqual(response.code, "authorization_denied")
        XCTAssertTrue(transport.calls.isEmpty)
    }

    func testNobodyConfirmingWithdrawsTheRequest() async throws {
        let impatient = try makeHandler(confirmTimeout: .milliseconds(200))
        let response = await impatient.handle(request(.providerAdd, address))
        XCTAssertEqual(response.code, "authorization_timeout")
        XCTAssertEqual(enrollment.step, .idle, "超时之后界面上不留着一个没人要的确认")
    }

    func testProviderRefusingIsReportedWithItsReason() async throws {
        token.value = ProviderFakeTransport.failure(403, "AUTHORIZATION_DENIED")
        let adding = Task { await handler.handle(request(.providerAdd, address)) }
        try await untilConfirming()
        enrollment.confirm()
        _ = await adding.value
        let response = await handler.handle(request(.providerWait, wait: 10))
        XCTAssertEqual(response.code, "provider_failed")
    }

    func testAnotherAdditionInProgressIsNotReplaced() async throws {
        enrollment.ask(endpoint: try XCTUnwrap(ProviderEndpoint("https://other.example.com"))) { _ in }
        let response = await handler.handle(request(.providerAdd, address))
        XCTAssertEqual(response.code, "provider_busy")
        XCTAssertEqual(enrollment.step, .confirming(host: "other.example.com"))
    }

    func testAddressMustBeHTTPSOrAProviderLink() async throws {
        let plain = await handler.handle(request(.providerAdd, "http://provider.example.com"))
        XCTAssertEqual(plain.code, "invalid_request")
        let adding = Task {
            await handler.handle(request(.providerAdd, "uterm://provider?v=1&u=https%3A%2F%2Fprovider.example.com%2Ffleet"))
        }
        try await untilConfirming()
        XCTAssertEqual(enrollment.endpoint?.text, address)
        enrollment.cancel()
        _ = await adding.value
    }

    func testRemovingNeedsTheMutationSwitchAndRevokesTheDevice() async throws {
        try await addOnce()
        let gated = await handler.handle(request(.providerRemove, "Example Fleet"))
        XCTAssertEqual(gated.code, "mutations_disabled")
        settings.allowMutations = true
        let unknown = await handler.handle(request(.providerRemove, "nope"))
        XCTAssertEqual(unknown.code, "provider_not_found")
        let removed = await handler.handle(request(.providerRemove, "example fleet"))
        XCTAssertTrue(removed.ok, removed.message)
        XCTAssertTrue(directory.isEmpty)
        XCTAssertEqual(transport.calls.last?.method, "DELETE")
    }

    func testListingWithoutAnyProvider() async throws {
        let response = await handler.handle(request(.providerList))
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.providers, [])
        let nothing = await handler.handle(request(.providerWait, wait: 0))
        XCTAssertEqual(nothing.code, "provider_not_found")
    }
}
