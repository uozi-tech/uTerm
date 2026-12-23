import XCTest
@preconcurrency import Network
@testable import uTerm

/// 两台 Mac 互相投屏时共用一条硬件会话：同时协商、单方向断开重连都要恢复；远控进程借用主程序的会话池时，
/// 主程序来去不影响文件与命令。
@MainActor
final class RemoteRDMASharedSessionTests: XCTestCase {

    // MARK: - 一条线、两个方向

    /// 两边的被控端同时各开一条会话，每个口只够一条：按 GID 留一条，另一个方向复用它，最后两个方向都是 RDMA。
    func test_simultaneous_negotiation_from_both_macs_ends_with_both_directions_on_rdma() async throws {
        let pair = try await MacPair.make(cable: FakeRDMACable(hostsStartTogether: true))
        defer { pair.tearDown() }
        let bothUp = await waitUntil(8) { pair.aToB.isRDMAActive && pair.bToA.isRDMAActive }
        XCTAssertTrue(bothUp, "A→B \(pair.aToB.isRDMAActive)，B→A \(pair.bToA.isRDMAActive)")
        XCTAssertEqual(pair.cable.sharedID(side: 0), pair.cable.sharedID(side: 1), "两头应当接在同一条硬件会话上")
        XCTAssertNotNil(pair.cable.sharedID(side: 0))
    }

    /// 任一方向断开重连：另一个方向不受影响，重连的那个接回同一条会话。
    func test_either_direction_reconnects_onto_the_session_the_other_one_keeps_using() async throws {
        let pair = try await MacPair.make(cable: FakeRDMACable())
        defer { pair.tearDown() }
        let bothUp = await waitUntil(8) { pair.aToB.isRDMAActive && pair.bToA.isRDMAActive }
        XCTAssertTrue(bothUp)
        let session = try XCTUnwrap(pair.cable.sharedID(side: 0))

        for direction in [\MacPair.aToB, \MacPair.bToA] {
            let other = direction == \MacPair.aToB ? pair.bToA : pair.aToB
            var otherDropped = false
            other.onRDMAStateChange = { active, _ in if !active { otherDropped = true } }
            pair[keyPath: direction].disconnect()
            try? await Task.sleep(for: .milliseconds(300))
            await pair.reconnect(direction)
            let back = await waitUntil(8) { pair[keyPath: direction].isRDMAActive }
            XCTAssertTrue(back, "断开的方向应当接回 RDMA")
            XCTAssertFalse(otherDropped, "另一个方向不该跟着断")
            XCTAssertEqual(pair.cable.sharedID(side: 0), session)
            XCTAssertEqual(pair.cable.sharedID(side: 1), session)
        }
    }

    func test_tie_break_gives_both_macs_the_same_answer() {
        let a = "c86b86136aaa482ba37d414ab734eb46", b = "D86B86136AAA482BA37D414AB734EB46"
        XCTAssertNotEqual(RemoteRDMAPortTie.offerWins(offerGID: a, heldGID: b), RemoteRDMAPortTie.offerWins(offerGID: b, heldGID: a))
        XCTAssertFalse(RemoteRDMAPortTie.offerWins(offerGID: a, heldGID: a.uppercased()))
    }

    /// 老版本的 offer 带 QP2 却没有 `bulkLanes`：两边的 QP2 说不到一起，协商时就当没有，文件直接走 TCP。
    func test_offers_from_versions_without_bulk_lanes_do_not_enable_qp2() throws {
        let local = LocalRDMASessionEndpoint(deviceName: "rdma_en2", gidHex: "c86b86136aaa482ba37d414ab734eb46",
                                             controlQPN: 10, controlPSN: 100, pixelQPN: 11, pixelPSN: 101,
                                             stripBytes: RemoteRDMAGeometry.defaultStripBytes,
                                             maxMRBytes: RemoteRDMAGeometry.maxMRBytesSafe, linkGbps: 80,
                                             bulkQPN: 12, bulkPSN: 102, bulkChunkBytes: 1 << 20)
        let ours = local.toOffer(sessionID: UUID())
        XCTAssertTrue(ours.supportsBulk)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ours)) as? [String: Any])
        fields["bulkLanes"] = nil
        let old = try JSONDecoder().decode(RemoteRDMAOffer.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertNotNil(old.bulkQP)
        XCTAssertFalse(old.supportsBulk)
    }

    func test_bridge_errors_survive_the_string_only_xpc_reply() {
        let holder = LocalRDMAPortHolder(sharedID: UUID(), gidHex: "ab", isNegotiating: true, startedByLocalHost: false)
        for error in [LocalRDMABridgeError.portBusy(holder), .bulkSkipped("open(/x) failed"), .failed("RDMA send failed")] {
            XCTAssertEqual(LocalRDMABridgeError(wire: error.wire), error)
        }
    }

    // MARK: - 借用主程序的会话池

    /// 主程序启动（交来端点）、退出（端点失效）时，远控进程自己的文件请求照常跑完，只有 RDMA 换过去再换回来。
    func test_file_requests_survive_the_app_coming_and_going_while_rdma_moves_over_and_back() async throws {
        let own = FakeShellAgent(), app = FakeShellAgent()
        defer { own.stop(); app.stop() }
        let client = HostStyleClient(own: own.endpoint)

        let request = Task { await client.fileRequest(Data("正在传".utf8)) }
        let arrived = await waitUntil { own.pendingFiles == 1 }
        XCTAssertTrue(arrived)

        await client.rdmaCloseSession(id: UUID())
        XCTAssertEqual(own.rdmaCalls, 1, "主程序不在时用自己的会话池")

        client.rdmaConnection.setSharedEndpoint(app.endpoint)
        await client.rdmaCloseSession(id: UUID())
        XCTAssertEqual(app.rdmaCalls, 1, "主程序在时用它的会话池")

        app.stop()
        let backHome = await waitUntil {
            await client.rdmaCloseSession(id: UUID())
            return own.rdmaCalls > 1
        }
        XCTAssertTrue(backHome, "主程序退出后 RDMA 回到自己的会话池")

        XCTAssertEqual(own.pendingFiles, 1, "文件请求的连接不该被打断")
        own.answerFiles()
        let reply = await request.value
        XCTAssertEqual(reply, Data("正在传".utf8))
    }

    /// 主程序的辅助进程没了：它交出去的端点跟着作废，要收到通知重新交；借来的端点断了不算。
    func test_losing_the_own_service_is_reported_but_losing_a_borrowed_endpoint_is_not() async throws {
        let own = FakeShellAgent(), borrowed = FakeShellAgent()
        defer { own.stop(); borrowed.stop() }
        let client = HostStyleClient(own: own.endpoint)
        let losses = Counter()
        client.agentConnection.setServiceLostHandler { losses.add() }
        client.rdmaConnection.setServiceLostHandler { losses.add() }

        client.rdmaConnection.setSharedEndpoint(borrowed.endpoint)
        await client.rdmaCloseSession(id: UUID())
        borrowed.stop()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(losses.value, 0)

        let request = Task { await client.fileRequest(Data()) }
        let arrived = await waitUntil { own.pendingFiles == 1 }
        XCTAssertTrue(arrived)
        own.stop()
        let reported = await waitUntil { losses.value == 1 }
        XCTAssertTrue(reported)
        _ = await request.value
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

/// 两台 Mac 各跑一个被控端、各连对方一条。同一台 Mac 的被控端与主控端共用一个会话池（`cable` 的同一侧）。
@MainActor
private final class MacPair {
    let cable: FakeRDMACable
    private let ids = [UUID(), UUID()]
    private let servers: [RemoteHostServer]
    private let identities: [RemoteIdentityStore]
    fileprivate(set) var aToB: RemoteMacClient
    fileprivate(set) var bToA: RemoteMacClient

    private init(cable: FakeRDMACable) async throws {
        self.cable = cable
        let ids = self.ids
        identities = [RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                      RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())]
        servers = (0...1).map { side in
            RemoteHostServer(registry: TerminalSessionRegistry(),
                             identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                             localName: "测试 Mac \(side)", localID: ids[side], advertises: false)
        }
        for side in 0...1 {
            servers[side].rdmaBridge = cable.bridge(side: side)
            servers[side].start()
            try servers[side].trust(RemotePeer(id: ids[1 - side], name: "对面",
                                               publicKey: try identities[1 - side].localIdentity().publicKey.rawRepresentation,
                                               pairedAt: Date()))
        }
        let deadline = Date().addingTimeInterval(5)
        while servers.contains(where: { $0.port == nil }), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        aToB = try Self.client(from: 0, ids: ids, servers: servers, identities: identities, cable: cable)
        bToA = try Self.client(from: 1, ids: ids, servers: servers, identities: identities, cable: cable)
    }

    static func make(cable: FakeRDMACable) async throws -> MacPair {
        let pair = try await MacPair(cable: cable)
        async let first: Void = pair.aToB.connect()
        async let second: Void = pair.bToA.connect()
        _ = await (first, second)
        XCTAssertEqual(pair.aToB.state, .connected)
        XCTAssertEqual(pair.bToA.state, .connected)
        return pair
    }

    private static func client(from side: Int, ids: [UUID], servers: [RemoteHostServer], identities: [RemoteIdentityStore],
                               cable: FakeRDMACable) throws -> RemoteMacClient {
        let port = try XCTUnwrap(servers[1 - side].port)
        let client = RemoteMacClient(macName: "测试 Mac \(1 - side)",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
                                     identity: identities[side])
        client.localDeviceOverride = (ids[side], "测试 Mac \(side)")
        client.rdmaBridge = cable.bridge(side: side)
        return client
    }

    func reconnect(_ direction: KeyPath<MacPair, RemoteMacClient>) async {
        let isAToB = direction == \MacPair.aToB
        guard let client = try? Self.client(from: isAToB ? 0 : 1, ids: ids, servers: servers, identities: identities, cable: cable)
        else { return XCTFail("服务端没在监听") }
        if isAToB { aToB = client } else { bToA = client }
        await client.connect()
    }

    func tearDown() {
        aToB.disconnect()
        bToA.disconnect()
        for server in servers { server.stop() }
    }
}

/// 一根雷电线和两头的会话池，按辅助进程里 `RDMASessionManager` 的规则来：每个口只够一条硬件会话，活着的不淘汰，
/// 全部挂着的走光才关；一头没了另一头随即报错。
private final class FakeRDMACable: @unchecked Sendable {
    private struct Session {
        let sharedID: UUID
        let startedByLocalHost: Bool
        var isConnected = false
        var ids: Set<UUID>
        var peer: String?
    }

    private static let gids = ["aa6b86136aaa482ba37d414ab734eb46", "bb6b86136aaa482ba37d414ab734eb46"]
    private let lock = NSLock()
    private var ports: [Session?] = [nil, nil]
    private var hostsToWaitFor: Set<Int>

    /// `hostsStartTogether`：两边的被控端都占好自己的口之后，谁的 offer 才发得出去。
    init(hostsStartTogether: Bool = false) { hostsToWaitFor = hostsStartTogether ? [0, 1] : [] }

    func bridge(side: Int) -> any LocalRDMABridgeClient { Bridge(cable: self, side: side) }
    func sharedID(side: Int) -> UUID? { lock.withLock { ports[side]?.sharedID } }

    private final class Bridge: LocalRDMABridgeClient, @unchecked Sendable {
        private let cable: FakeRDMACable
        private let side: Int

        init(cable: FakeRDMACable, side: Int) {
            self.cable = cable
            self.side = side
        }

        private var endpoint: LocalRDMASessionEndpoint {
            LocalRDMASessionEndpoint(deviceName: "rdma_en2", gidHex: gids[side], controlQPN: 10, controlPSN: 100, pixelQPN: 11,
                                     pixelPSN: 101, stripBytes: RemoteRDMAGeometry.defaultStripBytes,
                                     maxMRBytes: RemoteRDMAGeometry.maxMRBytesSafe, linkGbps: 80)
        }

        func rdmaDiagnostics() async -> LocalRDMADiagnostics? {
            LocalRDMADiagnostics(supported: true, enabled: true,
                                 ports: [LocalRDMAPortInfo(deviceName: "rdma_en2", isActive: true, linkGbps: 80)])
        }

        func rdmaPrepareSession(id: UUID, preferredDevice: String?, isSender: Bool,
                                stripBytes: Int) async throws -> LocalRDMASessionEndpoint {
            let isFirstHost = try cable.lock.withLock { () -> Bool in
                if let held = cable.ports[side] {
                    throw LocalRDMABridgeError.portBusy(LocalRDMAPortHolder(
                        sharedID: held.sharedID, gidHex: gids[side], isNegotiating: !held.isConnected,
                        startedByLocalHost: held.startedByLocalHost))
                }
                cable.ports[side] = Session(sharedID: id, startedByLocalHost: isSender, ids: [id])
                return isSender && cable.hostsToWaitFor.remove(side) != nil
            }
            if isFirstHost {
                let deadline = ContinuousClock.now + .seconds(5)
                while cable.lock.withLock({ !cable.hostsToWaitFor.isEmpty }), ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            return endpoint
        }

        func rdmaConnectSession(id: UUID, peerEndpoint: LocalRDMASessionEndpoint, probeTimeoutMillis: Int) async throws {
            try cable.lock.withLock {
                guard cable.ports[side]?.sharedID == id else { throw LocalRDMABridgeError.failed("RDMA session not found") }
                if probeTimeoutMillis > 0 {
                    guard let peer = cable.ports[1 - side], peer.sharedID == id, peer.isConnected else {
                        throw LocalRDMABridgeError.failed("probe timed out")
                    }
                }
                cable.ports[side]?.isConnected = true
            }
        }

        func rdmaBindPeerDevice(id: UUID, peerDeviceID: String) async -> Bool {
            cable.lock.withLock {
                guard cable.ports[side]?.ids.contains(id) == true else { return false }
                cable.ports[side]?.peer = peerDeviceID
                return true
            }
        }

        func rdmaAttachDuplexSession(aliasID: UUID, peerDeviceID: String, reuseSessionID: UUID?) async -> LocalRDMADuplexAttachment? {
            cable.lock.withLock {
                guard let held = cable.ports[side], held.isConnected,
                      reuseSessionID.map({ $0 == held.sharedID }) ?? (held.peer == peerDeviceID) else { return nil }
                cable.ports[side]?.ids.insert(aliasID)
                return LocalRDMADuplexAttachment(primarySessionID: held.sharedID, localEndpoint: endpoint)
            }
        }

        func rdmaSendFrame(id: UUID, surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader) async throws -> LocalRDMASendResult {
            try check(id)
            return LocalRDMASendResult(rxMicros: 50, transferredBytes: header.totalBytes)
        }

        func rdmaReceiveNextFrame(id: UUID, timeoutMillis: Int) async throws -> (surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader)? {
            try await idle(id)
            return nil
        }

        func rdmaReceiveNextInput(id: UUID, timeoutMillis: Int) async throws -> LocalRDMAInputEvent? {
            try await idle(id)
            return nil
        }

        func rdmaMeasureRTT(id: UUID, timeoutMillis: Int) async throws -> UInt32 { 10 }
        func rdmaWakeSession(id: UUID) {}

        func rdmaCloseSession(id: UUID) async {
            cable.lock.withLock {
                cable.ports[side]?.ids.remove(id)
                if cable.ports[side]?.ids.isEmpty == true { cable.ports[side] = nil }
            }
        }

        private func idle(_ id: UUID) async throws {
            try? await Task.sleep(for: .milliseconds(50))
            try check(id)
        }

        private func check(_ id: UUID) throws {
            let isAlive = cable.lock.withLock {
                guard let held = cable.ports[side], held.ids.contains(id) else { return false }
                return cable.ports[1 - side]?.sharedID == held.sharedID
            }
            guard isAlive else { throw LocalRDMABridgeError.failed("RDMA peer heartbeat lost") }
        }
    }
}

/// 和远控进程里的 `RemoteHostFileClient` 一样持有两条连接（那个类不在本 target 里）。
private nonisolated final class HostStyleClient: LocalShellAgentXPCClient, @unchecked Sendable {
    let agentConnection: LocalShellAgentXPCConnection
    let rdmaConnection: LocalShellAgentXPCConnection

    init(own endpoint: NSXPCListenerEndpoint) {
        nonisolated(unsafe) let endpoint = endpoint
        agentConnection = LocalShellAgentXPCConnection(makeServiceConnection: { NSXPCConnection(listenerEndpoint: endpoint) })
        rdmaConnection = LocalShellAgentXPCConnection(makeServiceConnection: { NSXPCConnection(listenerEndpoint: endpoint) })
    }

    func fileRequest(_ payload: Data) async -> Data? {
        try? await agentConnection.call { agent, once in agent.fileRequest(payload) { once.resume(returning: $0) } }
    }
}

private nonisolated final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// 只实现用得到的两个方法，签名与 `LocalShellAgentProtocol` 里的相同。
@objc private protocol FakeShellAgentProtocol {
    func fileRequest(_ payload: Data, reply: @escaping @Sendable (Data) -> Void)
    func rdmaCloseSession(id: String, reply: @escaping @Sendable () -> Void)
}

private nonisolated final class FakeShellAgent: NSObject, NSXPCListenerDelegate, FakeShellAgentProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let listener = NSXPCListener.anonymous()
    private var connections: [NSXPCConnection] = []
    private var files: [(Data, @Sendable (Data) -> Void)] = []
    private var _rdmaCalls = 0

    override init() {
        super.init()
        listener.delegate = self
        listener.resume()
    }

    var endpoint: NSXPCListenerEndpoint { listener.endpoint }
    var rdmaCalls: Int { lock.withLock { _rdmaCalls } }
    var pendingFiles: Int { lock.withLock { files.count } }

    func answerFiles() {
        let waiting = lock.withLock { () -> [(Data, @Sendable (Data) -> Void)] in
            defer { files = [] }
            return files
        }
        for (payload, reply) in waiting { reply(payload) }
    }

    /// 进程退出。
    func stop() {
        listener.invalidate()
        for connection in lock.withLock({ connections }) { connection.invalidate() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: FakeShellAgentProtocol.self)
        connection.exportedObject = self
        lock.withLock { connections.append(connection) }
        connection.resume()
        return true
    }

    func fileRequest(_ payload: Data, reply: @escaping @Sendable (Data) -> Void) {
        lock.withLock { files.append((payload, reply)) }
    }

    func rdmaCloseSession(id: String, reply: @escaping @Sendable () -> Void) {
        lock.withLock { _rdmaCalls += 1 }
        reply()
    }
}
