import Foundation
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 开屏前能先做的事：热编码器、按上次的画面预建虚拟屏（记在本机，进程重启后还在），以及开流计时。
@MainActor
final class RemoteDesktopPrewarmTests: XCTestCase {
    private typealias Request = RemoteDesktopViewerMemory.Request

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "uTerm.tests.prewarm.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }

    private func request(_ width: Int, _ height: Int = 1000) -> Request {
        Request(width: width, height: height, pointScale: 2, textScale: 1.25, maxFrameRate: 120)
    }

    // MARK: - 记住每台设备要的画面

    func test_memory_survives_a_restart() throws {
        let defaults = try makeDefaults()
        let peer = UUID()
        var memory = RemoteDesktopViewerMemory(defaults: defaults)
        memory.remember(request(2852, 1844), for: peer, persisting: [peer])
        XCTAssertEqual(RemoteDesktopViewerMemory(defaults: defaults).request(for: peer), request(2852, 1844))
    }

    func test_only_paired_devices_are_written_to_disk() throws {
        let defaults = try makeDefaults()
        let paired = UUID(), visitor = UUID()
        var memory = RemoteDesktopViewerMemory(defaults: defaults)
        memory.remember(request(100), for: visitor, persisting: [paired])
        memory.remember(request(200), for: paired, persisting: [paired])
        XCTAssertNotNil(memory.request(for: visitor), "这次运行里仍然记得")
        let reloaded = RemoteDesktopViewerMemory(defaults: defaults)
        XCTAssertNil(reloaded.request(for: visitor))
        XCTAssertNotNil(reloaded.request(for: paired))
    }

    func test_disk_keeps_only_the_most_recent_devices() throws {
        let defaults = try makeDefaults()
        let peers = (0...RemoteDesktopViewerMemory.limit).map { _ in UUID() }
        var memory = RemoteDesktopViewerMemory(defaults: defaults)
        for (index, peer) in peers.enumerated() {
            memory.remember(request(100 + index), for: peer, persisting: Set(peers), now: Date(timeIntervalSince1970: Double(index)))
        }
        let reloaded = RemoteDesktopViewerMemory(defaults: defaults)
        XCTAssertNil(reloaded.request(for: peers[0]), "最久没用的那台丢掉")
        XCTAssertTrue(peers.dropFirst().allSatisfy { reloaded.request(for: $0) != nil })
    }

    func test_damaged_records_are_ignored() throws {
        let defaults = try makeDefaults()
        defaults.set(Data("不是 JSON".utf8), forKey: DefaultsKey.remoteDesktopViewerSizes)
        let peer = UUID()
        var memory = RemoteDesktopViewerMemory(defaults: defaults)
        XCTAssertNil(memory.request(for: peer))
        memory.remember(request(0), for: peer, persisting: [peer])
        XCTAssertNil(RemoteDesktopViewerMemory(defaults: defaults).request(for: peer), "尺寸不像话的不拿去建屏")
    }

    // MARK: - 对着真实服务端

    private func startServer(_ mac: FakeDesktopMac, defaults: UserDefaults, identity: RemoteIdentityStore) async throws
        -> (server: RemoteHostServer, client: RemoteMacClient) {
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "远程 Mac", localID: UUID(), advertises: false,
                                      localFeatures: RemoteConstants.localFeatures, desktopEnvironment: mac.environment())
        server.desktopViewerMemory = RemoteDesktopViewerMemory(defaults: defaults)
        server.start()
        addTeardownBlock { @MainActor in server.stop() }
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "这台 Mac",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date(),
                                    platform: RemoteDevicePlatform.mac.rawValue))
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: try XCTUnwrap(server.port)))
        return (server, RemoteMacClient(macName: "远程 Mac", endpoint: .hostPort(host: "127.0.0.1", port: port), identity: identity))
    }

    func test_restarted_host_prewarms_the_display_on_first_connection_and_forgets_revoked_devices() async throws {
        let defaults = try makeDefaults()
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        // 环境里只弱引用它：要自己留着。
        let original = FakeDesktopMac()
        let first = try await startServer(original, defaults: defaults, identity: identity)
        await first.client.connect()
        let session = RemoteDesktopSession(client: first.client, maxWidth: 2560, maxHeight: 1656, displayTextScale: 1.25,
                                           maxFrameRate: 120)
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        session.stop()
        first.client.disconnect()
        first.server.stop()
        XCTAssertTrue(original.prewarmedViewerPixels.isEmpty, "头一次来，不知道要多大")

        let mac = FakeDesktopMac()
        let second = try await startServer(mac, defaults: defaults, identity: identity)
        defer { second.client.disconnect() }
        await second.client.connect()
        XCTAssertEqual(second.client.state, .connected)
        let prewarmed = await waitUntil { !mac.prewarmedViewerPixels.isEmpty }
        XCTAssertTrue(prewarmed, "换了进程也记得这台设备")
        XCTAssertEqual(mac.prewarmedViewerPixels.first?.width, 2560)
        XCTAssertEqual(mac.prewarmedViewerPixels.first?.height, 1656)
        XCTAssertEqual(mac.preferredTextScales, [1.25], "先设好文字缩放，预建的屏才是开流要的那一种")
        XCTAssertEqual(mac.preferredRefreshRates, [120])

        second.server.revoke(RemoteLocalDevice.id())
        XCTAssertNil(RemoteDesktopViewerMemory(defaults: defaults).request(for: RemoteLocalDevice.id()), "撤销配对就一并忘掉")
    }

    func test_encoder_is_prewarmed_once_when_the_server_starts() async throws {
        let mac = FakeDesktopMac()
        let rig = try await startServer(mac, defaults: makeDefaults(), identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        defer { rig.client.disconnect() }
        let warmed = await waitUntil { mac.encoderPrewarms.withLock { $0 } == 1 }
        XCTAssertTrue(warmed, "还没人连就先热好")
        await rig.client.connect()
        XCTAssertEqual(rig.client.state, .connected)
        XCTAssertEqual(mac.encoderPrewarms.withLock { $0 }, 1)
    }

    func test_encoder_prewarm_waits_until_desktop_is_enabled() async throws {
        let mac = FakeDesktopMac()
        mac.enabled = false
        let rig = try await startServer(mac, defaults: makeDefaults(), identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        defer { rig.client.disconnect() }
        XCTAssertEqual(mac.encoderPrewarms.withLock { $0 }, 0, "没开远程桌面就不碰编码器")
        mac.enabled = true
        await rig.client.connect()
        let warmed = await waitUntil { mac.encoderPrewarms.withLock { $0 } == 1 }
        XCTAssertTrue(warmed)
    }

    // MARK: - 编码器与计时

    func test_real_encoder_prewarm_encodes_a_frame_and_runs_once() async throws {
        let first = await RemoteVideoEncoder.prewarm()
        let millis = try XCTUnwrap(first, "这台 Mac 有 HEVC 硬件编码器")
        let clock = ContinuousClock()
        let started = clock.now
        let second = await RemoteVideoEncoder.prewarm()
        XCTAssertEqual(second, millis, "第二次等的是同一次的结果")
        XCTAssertLessThan(clock.now - started, .milliseconds(50))
    }

    func test_open_timing_records_offsets_and_keeps_the_first_mark() {
        var timing = RemoteDesktopOpenTiming(startNanos: 1_000_000_000)
        timing.mark("编码器", at: 1_180_000_000)
        timing.mark("首张画面", at: 1_420_000_000)
        timing.mark("首张画面", at: 9_000_000_000)
        timing.mark("早于开始", at: 5)
        XCTAssertEqual(timing.summary, "编码器 180 ms · 首张画面 420 ms · 早于开始 0 ms")
    }
}
