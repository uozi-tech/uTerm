import XCTest
@testable import uTerm

/// 用着哪些 SSH 主机：记账、移除、只在本机撤销、主机从 uTerm 里删掉。不连任何主机，后端是假的。
@MainActor
final class ToloSSHHostsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var consent: RemoteInstallConsentCenter!
    private var server: FakeToloAPI!
    private var isServerReachable = true
    private var connects = 0
    private var idles = 0
    private let id = UUID()

    override func setUp() async throws {
        suite = "ToloSSHHostsTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.set(true, forKey: DefaultsKey.toloUsesSSHHosts)
        consent = RemoteInstallConsentCenter(store: RemoteInstallConsentStore(defaults: defaults))
        server = try FakeToloAPI()
    }

    override func tearDown() async throws {
        server.stop()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func make() -> ToloSSHHosts {
        ToloSSHHosts(environment: .init(server: ToloServerClient(connect: { [unowned self] in
            guard isServerReachable else { throw URLError(.cannotConnectToHost) }
            return .init(origin: server.origin, key: "key")
        }), connect: { [unowned self] _ in connects += 1; throw ToloSSHHost.Problem(message: "offline") },
            consent: consent, target: { .server($0, name: "web-1") }, manifest: nil, binary: { _ in nil },
            openRuntime: { throw URLError(.cancelled) }, defaults: defaults, idle: { [unowned self] in idles += 1 }, retryDelays: []))
    }

    /// 存一台登记过的。
    private func remember(_ record: ToloSSHHosts.Record) throws {
        defaults.set(try JSONEncoder().encode([id.uuidString: record]), forKey: DefaultsKey.toloSSHHosts)
    }

    func testRegisteringAndRevoking() async throws {
        let client = ToloServerClient(connect: { [server] in .init(origin: server!.origin, key: "key") })
        let made = try await client.register(name: "web-1")
        XCTAssertEqual(made.id, "pc1")
        XCTAssertEqual(made.configuration.token.count, 64)
        let claim = try XCTUnwrap(server.bodies["/api/connect/claim"])
        XCTAssertEqual(claim["name"], "web-1")
        XCTAssertEqual(made.configuration.token, ToloHostPackage.token(setup: FakeToloAPI.setup, client: try XCTUnwrap(claim["clientKey"]), device: try XCTUnwrap(claim["deviceId"])))
        let known = try await client.isRegistered("pc1")
        XCTAssertTrue(known)
        try await client.unregister("pc1")
        let left = try await client.isRegistered("pc1")
        XCTAssertFalse(left)
        try await client.unregister("pc1") // 已经没有了也算成。
        XCTAssertTrue(server.requests.allSatisfy { !$0.contains("token") })
    }

    func testRevokingHereWorksWhileTheHostIsUnreachable() async throws {
        server.computers = ["pc1"]
        try remember(.init(name: "web-1", computer: "pc1"))
        consent.store.record(true, .toloConnector, on: .server(id, name: "web-1"))
        let hosts = make()
        do { try await hosts.remove(id, revokeOnly: false); XCTFail("主机连不上，该报错") } catch {}
        XCTAssertTrue(hosts.isKnown(id))
        XCTAssertEqual(server.computers, ["pc1"], "没停下来就不撤，不然它还跑着却管不到")

        try await hosts.remove(id, revokeOnly: true)
        XCTAssertEqual(server.computers, [])
        XCTAssertFalse(hosts.isKnown(id))
        XCTAssertNil(make().records[id], "记的也没了")
        XCTAssertNil(consent.store.decision(.toloConnector, on: .server(id, name: "web-1")), "下次再用重新问")
        XCTAssertGreaterThan(idles, 0)
    }

    func testDeletingTheServerRevokesEvenLater() async throws {
        server.computers = ["pc1"]
        try remember(.init(name: "web-1", computer: "pc1", isWanted: true))
        isServerReachable = false
        let hosts = make()
        hosts.serverDeleted(id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.computers, ["pc1"])
        XCTAssertFalse(hosts.isKnown(id))

        isServerReachable = true
        let later = make()
        XCTAssertEqual(later.name(id), "web-1")
        later.resume()
        try await wait("下次打开时撤掉") { self.server.computers.isEmpty && later.records.isEmpty }
        XCTAssertEqual(connects, 0, "不去连一台已经删掉的主机")
    }

    func testOnlyHostsInUseAreReconnected() async throws {
        try remember(.init(name: "web-1", computer: "pc1", isWanted: true))
        defaults.set(false, forKey: DefaultsKey.toloUsesSSHHosts)
        make().resume()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(connects, 0, "功能关着什么都不做")

        defaults.set(true, forKey: DefaultsKey.toloUsesSSHHosts)
        let hosts = make()
        hosts.resume()
        try await wait("接") { self.connects == 1 }
        await hosts.disconnect(id)
        let again = make()
        again.resume()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(connects, 1, "用户断开过的不自己接")
    }

    func testClickingAgainAfterANoAsksAgain() {
        consent.store.record(false, .toloConnector, on: .server(id, name: "web-1"))
        make().use(id)
        XCTAssertNil(consent.store.decision(.toloConnector, on: .server(id, name: "web-1")))
    }

    private func wait(_ what: String, seconds: Double = 5, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("没有等到：\(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
