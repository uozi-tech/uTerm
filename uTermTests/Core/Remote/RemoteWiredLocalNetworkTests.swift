import os
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 局域网有线 / 雷电桥（`.wiredEthernet`）优先选路与回退行为。
@MainActor
final class RemoteWiredLocalNetworkTests: XCTestCase {

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [NWInterface.InterfaceType?] = []
        func append(_ value: NWInterface.InterfaceType?) { lock.withLock { values.append(value) } }
        var items: [NWInterface.InterfaceType?] { lock.withLock { values } }
    }

    private final class FailingTransport: RemoteTransport, @unchecked Sendable {
        let error: Error
        init(error: Error = RemoteProtocolError.closed) { self.error = error }
        func start(queue: DispatchQueue, onEvent: @escaping @Sendable (RemoteTransportEvent) -> Void) {
            queue.async { onEvent(.failed(self.error)) }
        }
        func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) { completion(error) }
        func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
            completion(nil, true, error)
        }
        func cancel() {}
    }

    private final class HangingTransport: RemoteTransport, @unchecked Sendable {
        func start(queue: DispatchQueue, onEvent: @escaping @Sendable (RemoteTransportEvent) -> Void) {}
        func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {}
        func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {}
        func cancel() {}
    }

    private struct Mac {
        let server: RemoteHostServer
        let port: NWEndpoint.Port
        let phone: RemoteIdentityStore
        let peer: RemotePeer
    }

    private func makeMac() async throws -> Mac {
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false)
        server.start()
        addTeardownBlock { @MainActor in server.stop() }
        let deadline = Date().addingTimeInterval(5)
        while server.port == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let port = try XCTUnwrap(server.port.flatMap { NWEndpoint.Port(rawValue: $0) })
        let phone = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try phone.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        let peer = RemotePeer(id: server.localID, name: "测试 Mac",
                              publicKey: try server.identity.localIdentity().publicKey.rawRepresentation,
                              pairedAt: Date())
        return Mac(server: server, port: port, phone: phone, peer: peer)
    }

    func test_link_parameters_set_required_interface_type() {
        XCTAssertEqual(RemoteLink.parameters().requiredInterfaceType, .other)
        XCTAssertEqual(RemoteLink.parameters(requiredInterfaceType: .wiredEthernet).requiredInterfaceType,
                       .wiredEthernet)
    }

    func test_wired_device_ids_merges_multiple_bonjour_entries() {
        let wiredID = UUID()
        let wifiOnlyID = UUID()
        let ids = RemoteMacDirectory.wiredDeviceIDs([
            (deviceID: wiredID.uuidString, isWired: false),
            (deviceID: wiredID.uuidString, isWired: true),
            (deviceID: wifiOnlyID.uuidString, isWired: false),
            (deviceID: "not-a-uuid", isWired: true),
            (deviceID: nil, isWired: true),
        ])
        XCTAssertEqual(ids, [wiredID])
    }

    func test_thunderbolt_bridge_is_picked_among_several_wired_ports() {
        XCTAssertEqual(RemoteMacDirectory.preferredWired(["anri0", "en16", "bridge0"]), "bridge0")
        XCTAssertEqual(RemoteMacDirectory.preferredWired(["en7", "en5"]), "en5")
        XCTAssertNil(RemoteMacDirectory.preferredWired([]))
    }

    func test_prefers_wired_interface_first_and_stops_when_wired_connects() async throws {
        let mac = try await makeMac()
        let lan = NWEndpoint.hostPort(host: "127.0.0.1", port: mac.port)
        let client = RemoteMacClient(macName: "Mac", endpoint: lan, identity: mac.phone, expectedPeer: mac.peer)
        addTeardownBlock { @MainActor in client.disconnect() }
        let recorder = Recorder()
        let port = mac.port
        client.localTransportFactory = { _, required in
            recorder.append(required)
            return RemoteNWTransport(connection: NWConnection(
                to: .hostPort(host: "127.0.0.1", port: port), using: RemoteLink.parameters()))
        }
        client.updateRoutes(endpoint: lan, preferWiredLocalNetwork: true, internetDialer: nil)

        await client.connect()
        XCTAssertEqual(client.state, .connected)
        XCTAssertEqual(recorder.items, [.wiredEthernet])
    }

    func test_wired_failure_falls_back_to_default_local_network() async throws {
        let mac = try await makeMac()
        let lan = NWEndpoint.hostPort(host: "127.0.0.1", port: mac.port)
        let client = RemoteMacClient(macName: "Mac", endpoint: lan, identity: mac.phone, expectedPeer: mac.peer)
        addTeardownBlock { @MainActor in client.disconnect() }
        let recorder = Recorder()
        let port = mac.port
        client.localTransportFactory = { _, required in
            recorder.append(required)
            if required == .wiredEthernet {
                return FailingTransport()
            }
            return RemoteNWTransport(connection: NWConnection(
                to: .hostPort(host: "127.0.0.1", port: port), using: RemoteLink.parameters()))
        }
        client.updateRoutes(endpoint: lan, preferWiredLocalNetwork: true, internetDialer: nil)

        await client.connect()
        XCTAssertEqual(client.state, .connected)
        XCTAssertEqual(recorder.items, [.wiredEthernet, nil])
    }

    func test_wired_stall_respects_short_timeout_and_falls_back() async throws {
        let mac = try await makeMac()
        let lan = NWEndpoint.hostPort(host: "127.0.0.1", port: mac.port)
        let client = RemoteMacClient(macName: "Mac", endpoint: lan, identity: mac.phone, expectedPeer: mac.peer)
        addTeardownBlock { @MainActor in client.disconnect() }
        client.wiredLocalNetworkLimit = .milliseconds(120)
        let recorder = Recorder()
        let port = mac.port
        client.localTransportFactory = { _, required in
            recorder.append(required)
            if required == .wiredEthernet {
                return HangingTransport()
            }
            return RemoteNWTransport(connection: NWConnection(
                to: .hostPort(host: "127.0.0.1", port: port), using: RemoteLink.parameters()))
        }
        client.updateRoutes(endpoint: lan, preferWiredLocalNetwork: true, internetDialer: nil)

        await client.connect()
        XCTAssertEqual(client.state, .connected)
        XCTAssertEqual(recorder.items, [.wiredEthernet, nil])
    }

    func test_skips_wired_attempt_when_not_discovered_on_wired_interface() async throws {
        let mac = try await makeMac()
        let lan = NWEndpoint.hostPort(host: "127.0.0.1", port: mac.port)
        let client = RemoteMacClient(macName: "Mac", endpoint: lan, identity: mac.phone, expectedPeer: mac.peer)
        addTeardownBlock { @MainActor in client.disconnect() }
        let recorder = Recorder()
        let port = mac.port
        client.localTransportFactory = { _, required in
            recorder.append(required)
            return RemoteNWTransport(connection: NWConnection(
                to: .hostPort(host: "127.0.0.1", port: port), using: RemoteLink.parameters()))
        }
        client.updateRoutes(endpoint: lan, preferWiredLocalNetwork: false, internetDialer: nil)

        await client.connect()
        XCTAssertEqual(client.state, .connected)
        XCTAssertEqual(recorder.items, [nil])
    }

    func test_permanent_identity_mismatch_on_wired_does_not_fallback() async throws {
        let mac = try await makeMac()
        let wrongPeer = RemotePeer(id: UUID(), name: "别的 Mac",
                                   publicKey: Data(repeating: 0xAA, count: 32), pairedAt: Date())
        let lan = NWEndpoint.hostPort(host: "127.0.0.1", port: mac.port)
        let client = RemoteMacClient(macName: "Mac", endpoint: lan, identity: mac.phone, expectedPeer: wrongPeer)
        addTeardownBlock { @MainActor in client.disconnect() }
        let recorder = Recorder()
        let port = mac.port
        client.localTransportFactory = { _, required in
            recorder.append(required)
            return RemoteNWTransport(connection: NWConnection(
                to: .hostPort(host: "127.0.0.1", port: port), using: RemoteLink.parameters()))
        }
        client.updateRoutes(endpoint: lan, preferWiredLocalNetwork: true, internetDialer: nil)

        await client.connect()
        if case .failed = client.state {} else { XCTFail("expected failed, got \(client.state)") }
        XCTAssertEqual(recorder.items, [.wiredEthernet])
    }

    /// 有线试连失败后，冷却期内的下一次建连直接走默认局域网，不再白等有线时限；网络路径变化后冷却作废。
    /// 改动前每次 `connect()` 都会先试有线（第二轮记录是 `[.wiredEthernet, nil]`），这条会红。
    func test_wired_failure_cools_down_until_network_changes() async {
        let lan = NWEndpoint.hostPort(host: "127.0.0.1", port: 9)
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        let client = RemoteMacClient(macName: "Mac", endpoint: lan, identity: identity)
        addTeardownBlock { @MainActor in client.disconnect() }
        let recorder = Recorder()
        client.localTransportFactory = { _, required in
            recorder.append(required)
            return FailingTransport()
        }
        client.updateRoutes(endpoint: lan, preferWiredLocalNetwork: true, internetDialer: nil)

        await client.connect()
        XCTAssertEqual(recorder.items, [.wiredEthernet, nil])

        await client.connect()
        XCTAssertEqual(recorder.items, [.wiredEthernet, nil, nil], "冷却期内不该再先试有线")

        client.networkChanged(isSatisfied: true)
        await client.connect()
        XCTAssertEqual(recorder.items, [.wiredEthernet, nil, nil, .wiredEthernet, nil],
                       "网络路径变化后应重新先试有线")
    }

    // MARK: - 从 Wi-Fi 换到有线 / 雷电

    /// 连着 Wi-Fi 的客户端：有线上看得到那台 Mac，但 `isWiredUp` 为 false 时连不通。
    private func makeWiFiClient(_ mac: Mac, isWiredUp: OSAllocatedUnfairLock<Bool>, recorder: Recorder) async -> RemoteMacClient {
        let lan = NWEndpoint.hostPort(host: "127.0.0.1", port: mac.port)
        let client = RemoteMacClient(macName: "Mac", endpoint: lan, identity: mac.phone, expectedPeer: mac.peer)
        addTeardownBlock { @MainActor in client.disconnect() }
        client.localReturnSettle = .milliseconds(50)
        client.localReturnRetry = .milliseconds(100)
        client.localTransportFactory = { _, required in
            recorder.append(required)
            if required == .wiredEthernet, !isWiredUp.withLock({ $0 }) { return FailingTransport() }
            return RemoteNWTransport(connection: NWConnection(to: lan, using: RemoteLink.parameters()))
        }
        client.updateRoutes(endpoint: lan, preferWiredLocalNetwork: true, internetDialer: nil)
        await client.connect()
        return client
    }

    /// 2026-12-22 真机：对面刚重启，雷电口上还没应答，退到 Wi-Fi 后一直没换回来，跨屏鼠标一顿一顿的。
    func test_wifi_connection_moves_to_the_wire_once_it_answers_and_then_stays() async throws {
        let mac = try await makeMac()
        let isWiredUp = OSAllocatedUnfairLock(initialState: false), recorder = Recorder()
        let client = await makeWiFiClient(mac, isWiredUp: isWiredUp, recorder: recorder)
        XCTAssertEqual(recorder.items.prefix(2), [.wiredEthernet, nil])
        try await waitUntil { recorder.items.count >= 4 }
        XCTAssertEqual(client.state, .connected, "有线试不通就接着用 Wi-Fi")

        isWiredUp.withLock { $0 = true }
        try await waitUntil { client.state != .connected }
        XCTAssertNotEqual(client.state, .connected, "有线通了该换过去")
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        XCTAssertEqual(recorder.items.last, .wiredEthernet)
        let settled = recorder.items.count
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(client.state, .connected)
        XCTAssertEqual(recorder.items.count, settled, "已经在有线上，不再试")
    }

    /// 键鼠正借着用、开着借来的窗口时不换路：断一下它们就都没了。
    func test_moving_to_the_wire_waits_until_nobody_is_using_the_link() async throws {
        let mac = try await makeMac()
        let isWiredUp = OSAllocatedUnfairLock(initialState: false), recorder = Recorder()
        let client = await makeWiFiClient(mac, isWiredUp: isWiredUp, recorder: recorder)
        var isHeld = true
        client.holdsRoute = { isHeld }
        isWiredUp.withLock { $0 = true }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(client.state, .connected)
        isHeld = false
        try await waitUntil { client.state != .connected }
        XCTAssertNotEqual(client.state, .connected)
    }

    // MARK: - 从公网换回局域网

    /// 连着公网的客户端。`lan` 是局域网地址，开始时不给（像在外面用 4G）。
    private func makeAwayClient(_ mac: Mac) async -> (RemoteMacClient, RemoteMacClient.InternetDialer) {
        let port = mac.port
        let dialer: RemoteMacClient.InternetDialer = { _ in
            RemoteDialedPath(transport: RemoteNWTransport(connection: NWConnection(
                to: .hostPort(host: "127.0.0.1", port: port), using: RemoteLink.parameters())), handshakeKeys: nil, path: .direct)
        }
        let client = RemoteMacClient(macName: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9), identity: mac.phone, expectedPeer: mac.peer)
        addTeardownBlock { @MainActor in client.disconnect() }
        client.localReturnSettle = .milliseconds(50)
        client.localReturnRetry = .milliseconds(100)
        client.updateRoutes(endpoint: nil, internetDialer: dialer)
        await client.connect()
        return (client, dialer)
    }

    private func waitUntil(_ limit: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(limit)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// 2026-12-17 真机：4G 上建的中继连接，回到 Wi-Fi 后一直用着，画面绕公网。
    func test_internet_connection_returns_to_local_network_when_the_mac_reappears() async throws {
        let mac = try await makeMac()
        let (client, dialer) = await makeAwayClient(mac)
        XCTAssertEqual(client.path, .direct)

        client.updateRoutes(endpoint: .hostPort(host: "127.0.0.1", port: mac.port), internetDialer: dialer)
        try await waitUntil { client.state != .connected }
        XCTAssertNotEqual(client.state, .connected, "该断开公网连接，让重连走局域网")
        XCTAssertTrue(client.canAutoReconnect)
        await client.connect()
        XCTAssertEqual(client.path, .localNetwork)
    }

    /// 局域网里看得到、实际连不通（访客网络隔离、Bonjour 记录过期）：公网连接不能被断掉。
    func test_unreachable_local_network_keeps_the_internet_connection() async throws {
        let mac = try await makeMac()
        let (client, dialer) = await makeAwayClient(mac)
        let recorder = Recorder()
        client.localTransportFactory = { _, required in
            recorder.append(required)
            return FailingTransport()
        }
        client.updateRoutes(endpoint: .hostPort(host: "127.0.0.1", port: mac.port), internetDialer: dialer)
        try await waitUntil { recorder.items.count >= 2 }
        XCTAssertGreaterThanOrEqual(recorder.items.count, 2, "试不通要隔一阵再试")
        XCTAssertEqual(client.state, .connected)
        XCTAssertEqual(client.path, .direct)
    }

    /// 正在传文件、跑命令时不断：它们断了不会自己接回去。
    func test_running_file_requests_delay_the_return() async throws {
        let mac = try await makeMac()
        let (client, dialer) = await makeAwayClient(mac)
        let id = UUID()
        let request = Task {
            try await client.fileWaiters.exchange(Data(), id: id, timeout: .seconds(30), peer: "Mac") { _ in }
        }
        try await waitUntil { !client.fileWaiters.isIdle }
        client.updateRoutes(endpoint: .hostPort(host: "127.0.0.1", port: mac.port), internetDialer: dialer)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(client.state, .connected)
        client.fileWaiters.fail(id, RemoteProtocolError.closed)
        _ = try? await request.value
        try await waitUntil { client.state != .connected }
        XCTAssertNotEqual(client.state, .connected, "传完就该换回局域网")
    }
}
