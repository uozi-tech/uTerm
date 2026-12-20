import AppKit
import Darwin
@preconcurrency import Network
import SwiftUI
import XCTest
@testable import uTerm

/// 系统监控：采样、协议，以及「我的 Mac」详情经真服务端收数据、断线重连、放手的整条路。
@MainActor
final class RemoteSystemStatsTests: XCTestCase {
    // MARK: - 采样

    func test_sampler_reads_this_mac() async throws {
        var sampler = RemoteSystemSampler()
        let first = sampler.sample()
        XCTAssertNil(first.cpu, "要两次才算得出来")
        XCTAssertNil(first.received)
        try await Task.sleep(for: .milliseconds(200))
        let stats = sampler.sample()
        XCTAssertTrue((0...1).contains(try XCTUnwrap(stats.cpu)))
        XCTAssertGreaterThan(stats.cores, 0)
        XCTAssertNotNil(stats.load)
        XCTAssertTrue((0.01...1).contains(try XCTUnwrap(stats.memoryFraction)))
        XCTAssertEqual(stats.memoryTotal, ProcessInfo.processInfo.physicalMemory)
        XCTAssertTrue((0.001...1).contains(try XCTUnwrap(stats.diskUsedFraction)))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(stats.received), 0)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(stats.sent), 0)
        XCTAssertGreaterThanOrEqual(stats.uptime, ProcessInfo.processInfo.systemUptime - 1)
    }

    func test_cpu_usage_survives_counter_wraparound() {
        let old = host_cpu_load_info(cpu_ticks: (UInt32.max - 9, 100, UInt32.max - 49, 0))
        let new = host_cpu_load_info(cpu_ticks: (10, 110, 20, 0))
        // user 20 + system 10，idle 70。
        XCTAssertEqual(RemoteSystemSampler.cpuUsage(from: old, to: new) ?? -1, 0.3, accuracy: 0.0001)
        XCTAssertNil(RemoteSystemSampler.cpuUsage(from: new, to: new), "没走字不能除以 0")
    }

    func test_wire_numbers() {
        XCTAssertEqual(RemoteMessage.Kind.systemStatsSubscribe.rawValue, 92)
        XCTAssertEqual(RemoteMessage.Kind.systemStats.rawValue, 93)
        XCTAssertEqual(RemoteFeature.systemStats, "system-stats")
        XCTAssertTrue(RemoteConstants.localFeatures.contains(RemoteFeature.systemStats))
    }

    // MARK: - 端到端

    func test_monitor_connects_receives_reconnects_and_lets_go() async throws {
        let rig = try await makeRig()
        defer { rig.server.stop() }
        let monitor = RemoteSystemMonitor()
        let run = Task { await monitor.run(rig.mac, directory: rig.directory) }
        defer { run.cancel() }

        let arrived = await waitUntil { monitor.stats != nil }
        XCTAssertTrue(arrived, "\(monitor.failure ?? "没有失败原因")")
        XCTAssertNotNil(monitor.stats?.cpu, "第一份就是全的")
        XCTAssertNotNil(monitor.stats?.received)
        XCTAssertEqual(monitor.cpuHistory.count, 1)
        let more = await waitUntil { monitor.cpuHistory.count >= 2 }
        XCTAssertTrue(more, "订阅期间一直推")

        for connection in rig.server.connections.values { connection.close() }
        let cleared = await waitUntil { monitor.stats == nil }
        XCTAssertTrue(cleared, "断了不留旧数")
        let back = await waitUntil { monitor.stats != nil }
        XCTAssertTrue(back, "重连后自动重新订阅：\(monitor.failure ?? "")")

        run.cancel()
        await run.value
        let released = await waitUntil { rig.server.authorizedConnectionCount == 0 }
        XCTAssertTrue(released, "没有别的窗口在用，详情关掉就断开")
    }

    func test_monitor_leaves_a_connection_other_windows_hold() async throws {
        let rig = try await makeRig()
        defer { rig.server.stop() }
        let client = rig.directory.acquireClient(for: rig.mac)
        let monitor = RemoteSystemMonitor()
        let run = Task { await monitor.run(rig.mac, directory: rig.directory) }
        let arrived = await waitUntil { monitor.stats != nil }
        XCTAssertTrue(arrived, monitor.failure ?? "")
        run.cancel()
        await run.value
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(client.state, .connected)
    }

    func test_old_mac_is_never_asked() async throws {
        let rig = try await makeRig(features: RemoteConstants.localFeatures.filter { $0 != RemoteFeature.systemStats })
        defer { rig.server.stop() }
        let monitor = RemoteSystemMonitor()
        let run = Task { await monitor.run(rig.mac, directory: rig.directory) }
        defer { run.cancel() }
        let connected = await waitUntil { rig.directory.existingClient(macID: rig.mac.id)?.state == .connected }
        XCTAssertTrue(connected)
        let client = try XCTUnwrap(rig.directory.existingClient(macID: rig.mac.id))
        XCTAssertFalse(client.supportsSystemStats)
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(monitor.stats)
        XCTAssertTrue(monitor.macNeedsUpdate)
        XCTAssertEqual(client.state, .connected, "没发出去，老 Mac 不会断开连接")
    }

    /// 窗口被盖住、最小化时不占着连接，也不让那台 Mac 采样；看得见了再接上。
    func test_section_lets_go_while_the_window_is_hidden() async throws {
        let rig = try await makeRig()
        defer { rig.server.stop() }
        let window = OcclusionWindow(contentRect: NSRect(x: -20_000, y: 0, width: 320, height: 300), styleMask: [.borderless],
                                     backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RemoteSystemStatsSection(mac: rig.mac).environment(rig.directory))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let connected = await waitUntil { rig.server.authorizedConnectionCount == 1 }
        XCTAssertTrue(connected)
        window.setUncovered(false)
        let released = await waitUntil { rig.server.authorizedConnectionCount == 0 }
        XCTAssertTrue(released)
        window.setUncovered(true)
        let back = await waitUntil { rig.server.authorizedConnectionCount == 1 }
        XCTAssertTrue(back)
    }

    /// 那台 Mac 撤销过本机：只是看一眼详情，不能在那边挂一个审批框。
    func test_monitor_does_not_leave_an_approval_prompt_on_the_mac() async throws {
        let rig = try await makeRig(trusted: false)
        defer { rig.server.stop() }
        let monitor = RemoteSystemMonitor()
        let run = Task { await monitor.run(rig.mac, directory: rig.directory) }
        defer { run.cancel() }
        let failed = await waitUntil { monitor.failure != nil }
        XCTAssertTrue(failed)
        let cleared = await waitUntil { rig.server.pairingRequests.isEmpty && rig.server.connections.isEmpty }
        XCTAssertTrue(cleared, "审批框要撤掉")
        let client = try XCTUnwrap(rig.directory.existingClient(macID: rig.mac.id))
        XCTAssertFalse(client.canAutoReconnect, "不反复去弹")
    }

    /// 监控正在悄悄连的时候用户点了打开：照常等那台 Mac 上的人点允许。
    func test_user_connect_takes_over_a_quiet_one() async throws {
        let rig = try await makeRig(trusted: false)
        defer { rig.server.stop() }
        let client = rig.directory.client(for: rig.mac)
        defer { client.disconnect() }
        let quiet = Task { await client.connect(quietly: true) }
        let user = Task { await client.connect() }
        let asked = await waitUntil { !rig.server.pairingRequests.isEmpty }
        XCTAssertTrue(asked)
        rig.server.resolvePairing(try XCTUnwrap(rig.server.pairingRequests.first).id, approved: true)
        await quiet.value
        await user.value
        XCTAssertEqual(client.state, .connected)
    }

    // MARK: - 夹具

    /// 可见性由测试说了算。
    private final class OcclusionWindow: NSWindow {
        private var isUncovered = true
        override var occlusionState: NSWindow.OcclusionState { isUncovered ? .visible : [] }

        func setUncovered(_ uncovered: Bool) {
            isUncovered = uncovered
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    private struct Rig {
        let server: RemoteHostServer
        let directory: RemoteMacDirectory
        let mac: RemoteMacDirectory.Mac
    }

    private func makeRig(features: [String] = RemoteConstants.localFeatures, trusted: Bool = true) async throws -> Rig {
        let macID = UUID()
        let controllers = RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage())
        let server = RemoteHostServer(registry: TerminalSessionRegistry(), identity: controllers, localName: "测试 Mac",
                                      localID: macID, advertises: false, localFeatures: features)
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready, "服务端没起来：\(server.status)")
        let hosts = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        if trusted {
            try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "这台 Mac",
                                        publicKey: try hosts.localIdentity().publicKey.rawRepresentation, pairedAt: .now))
        }
        try hosts.trust(RemotePeer(id: macID, name: "测试 Mac",
                                   publicKey: try controllers.localIdentity().publicKey.rawRepresentation, pairedAt: .now))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RemoteSystemStatsTests.\(macID.uuidString)"))
        let directory = RemoteMacDirectory(identity: hosts, defaults: defaults, adoptsRelayAsDefault: false,
                                           accountDevices: nil, readLocalRDMAGbps: nil)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: try XCTUnwrap(server.port)))
        directory.setDiscovered([macID: ("测试 Mac", .hostPort(host: "127.0.0.1", port: port))])
        return Rig(server: server, directory: directory, mac: try XCTUnwrap(directory.mac(id: macID.uuidString)))
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}
