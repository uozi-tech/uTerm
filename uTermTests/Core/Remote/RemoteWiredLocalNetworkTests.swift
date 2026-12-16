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
}
