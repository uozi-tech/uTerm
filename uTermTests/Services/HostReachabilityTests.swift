import os
import SwiftData
import XCTest
@testable import uTerm

@MainActor
final class HostReachabilityTests: XCTestCase {

    /// 可控的探测：记下每次调用，`release()` 之前一律挂起；结果按端点查表（缺省 = 握得上）。
    private actor ProbeGate {
        private(set) var calls: [HostEndpointKey] = []
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        private var results: [HostEndpointKey: Bool] = [:]

        init(open: Bool = false, results: [HostEndpointKey: Bool] = [:]) {
            self.isOpen = open
            self.results = results
        }

        func probe(_ key: HostEndpointKey) async -> Bool {
            calls.append(key)
            if !isOpen { await withCheckedContinuation { waiters.append($0) } }
            return results[key] ?? true
        }

        func setResult(_ value: Bool, for key: HostEndpointKey) { results[key] = value }

        func release() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000_000)
    }

    private let a = HostEndpointKey(host: "10.0.0.1", port: 22)
    private let b = HostEndpointKey(host: "10.0.0.2", port: 22)

    private func waitUntil(_ condition: @MainActor () async -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("条件在 1 秒内没有满足", file: file, line: line)
    }

    func testProbeResultLandsOnEntry() async {
        let gate = ProbeGate(open: true, results: [b: false])
        let monitor = HostReachabilityMonitor(probe: { await gate.probe($0) })
        let ta = Task { await monitor.watch(a) }
        let tb = Task { await monitor.watch(b) }

        await waitUntil { monitor.entry(for: a).status != .unknown && monitor.entry(for: b).status != .unknown }
        XCTAssertEqual(monitor.entry(for: a).status, .online)
        XCTAssertEqual(monitor.entry(for: b).status, .offline)
        ta.cancel(); tb.cancel()
    }

    /// 多台主机指向同一端点（或同一行重复出现）只握一次手。
    func testSameEndpointIsProbedOnce() async {
        let gate = ProbeGate()
        let monitor = HostReachabilityMonitor(probe: { await gate.probe($0) })
        let t1 = Task { await monitor.watch(a) }
        let t2 = Task { await monitor.watch(a) }
        await waitUntil { await gate.calls.count == 1 }
        await gate.release()
        await waitUntil { monitor.entry(for: a).status == .online }

        let calls = await gate.calls
        XCTAssertEqual(calls, [a])
        t1.cancel(); t2.cancel()
    }

    /// 排队期间滚出屏幕的行不再探测 —— 快速滚过长列表不会排出一长串握手。
    func testQueuedEndpointIsSkippedOnceNobodyWatches() async {
        let gate = ProbeGate()
        let monitor = HostReachabilityMonitor(probe: { await gate.probe($0) }, maxConcurrent: 1)
        let ta = Task { await monitor.watch(a) }
        await waitUntil { await gate.calls.count == 1 }
        let tb = Task { await monitor.watch(b) }
        await Task.yield()
        tb.cancel()
        await tb.value

        await gate.release()
        await waitUntil { monitor.entry(for: a).status == .online }
        try? await Task.sleep(for: .milliseconds(30))

        let calls = await gate.calls
        XCTAssertEqual(calls, [a])
        XCTAssertEqual(monitor.entry(for: b).status, .unknown)
        ta.cancel()
    }

    /// 刚探过的端点重新出现不补探；超过 `staleAfter` 才补。
    func testReappearingRowOnlyReprobesWhenStale() async {
        let gate = ProbeGate(open: true)
        let clock = Clock()
        let monitor = HostReachabilityMonitor(probe: { await gate.probe($0) },
                                              staleAfter: 120,
                                              now: { clock.now })
        let first = Task { await monitor.watch(a) }
        await waitUntil { monitor.entry(for: a).status == .online }
        first.cancel()
        await first.value

        clock.now += 60
        let fresh = Task { await monitor.watch(a) }
        try? await Task.sleep(for: .milliseconds(30))
        var calls = await gate.calls
        XCTAssertEqual(calls.count, 1, "两分钟内重新出现不该再握手")
        fresh.cancel()
        await fresh.value

        clock.now += 120
        let stale = Task { await monitor.watch(a) }
        await waitUntil { await gate.calls.count == 2 }
        calls = await gate.calls
        XCTAssertEqual(calls, [a, a])
        stale.cancel()
    }

    /// 可见期间按 `refreshInterval` 周期重探。
    func testVisibleRowIsReprobedPeriodically() async {
        let gate = ProbeGate(open: true)
        let clock = Clock()
        let monitor = HostReachabilityMonitor(probe: { await gate.probe($0) },
                                              refreshInterval: .milliseconds(40),
                                              now: { clock.now })
        let t = Task { await monitor.watch(a) }
        await waitUntil { await gate.calls.count == 1 }
        clock.now += 300
        await waitUntil { await gate.calls.count >= 2 }
        t.cancel()
    }

    /// 用户报过：iPhone 上 VPN 主机连得上，圆点却一直是红的。真连上了就该是在线，不等下一次探测。
    func testSuccessfulConnectionTurnsTheDotOnline() async {
        let gate = ProbeGate(open: true, results: [a: false])
        let monitor = HostReachabilityMonitor(probe: { await gate.probe($0) })
        let t = Task { await monitor.watch(a) }
        await waitUntil { monitor.entry(for: a).status == .offline }

        monitor.connectionSucceeded(a)
        XCTAssertEqual(monitor.entry(for: a).status, .online)
        t.cancel()
    }

    /// 连上之前就开始的探测，失败得再晚也不把圆点改回离线。
    func testProbeStartedBeforeConnectingCannotTurnTheDotOffline() async {
        let gate = ProbeGate(results: [a: false])
        let monitor = HostReachabilityMonitor(probe: { await gate.probe($0) }, maxConcurrent: 1)
        let ta = Task { await monitor.watch(a) }
        await waitUntil { await gate.calls.count == 1 }
        monitor.connectionSucceeded(a)
        let tb = Task { await monitor.watch(b) }
        await gate.release()
        // b 排在 a 后面：b 有结果时 a 的那次一定已经落定。
        await waitUntil { monitor.entry(for: b).status == .online }
        XCTAssertEqual(monitor.entry(for: a).status, .online)
        ta.cancel(); tb.cancel()
    }

    /// 从后台回来：先丢掉没人用的隧道再探；离线的马上重探，刚探过的在线主机不多挨一次握手。
    func testResumeDropsIdleTunnelsThenReprobesOfflineRows() async {
        let gate = ProbeGate(open: true, results: [a: false])
        let monitor = HostReachabilityMonitor(probe: { await gate.probe($0) })
        let ta = Task { await monitor.watch(a) }
        let tb = Task { await monitor.watch(b) }
        await waitUntil { monitor.entry(for: a).status == .offline && monitor.entry(for: b).status == .online }

        let callsWhenDropped = OSAllocatedUnfairLock<Int?>(initialState: nil)
        await gate.setResult(true, for: a)
        monitor.resumed(settleDelay: .milliseconds(10)) {
            let count = await gate.calls.count
            callsWhenDropped.withLock { $0 = count }
        }
        await waitUntil { monitor.entry(for: a).status == .online }

        XCTAssertEqual(callsWhenDropped.withLock { $0 }, 2, "丢隧道要在重探之前")
        let calls = await gate.calls
        XCTAssertEqual(calls.filter { $0 == a }.count, 2)
        XCTAssertEqual(calls.filter { $0 == b }.count, 1)
        ta.cancel(); tb.cancel()
    }

    /// 回到前台时正好有一次探测在途（网络还没恢复）：它失败后马上再探，不等 5 分钟。
    func testProbeInFlightDuringResumeIsRepeatedWhenItFails() async {
        let gate = ProbeGate(results: [a: false])
        let monitor = HostReachabilityMonitor(probe: { await gate.probe($0) })
        let t = Task { await monitor.watch(a) }
        await waitUntil { await gate.calls.count == 1 }
        monitor.refreshVisible()
        await gate.release()
        await waitUntil { await gate.calls.count == 2 }
        await waitUntil { monitor.entry(for: a).status == .offline }
        try? await Task.sleep(for: .milliseconds(30))
        let calls = await gate.calls
        XCTAssertEqual(calls.count, 2, "只补一次，不连环重探")
        t.cancel()
    }

    /// 建连快照与列表行是同一个端点（否则回写会落到别的格子里）；经跳板机的没有。
    func testConnectionSnapshotMapsToTheRowsEndpoint() {
        let vpn = VPNSnapshot(name: "机房", kind: .ikev2Password, server: "vpn.example.com")
        let snapshot = SSHConnection.ProfileSnapshot(host: " DB.corp ", port: 22, jumpHost: nil, vpn: vpn)
        XCTAssertEqual(HostEndpointKey(snapshot), HostEndpointKey(host: "db.corp", port: 22, vpn: vpn))
        XCTAssertNil(HostEndpointKey(SSHConnection.ProfileSnapshot(
            host: "db.corp", port: 22, jumpHost: .init(host: "jump", port: 22), vpn: nil)))
    }

    // MARK: 经 VPN 的一次探测

    private struct Unreachable: Error {}

    private actor FakeTunnel {
        private(set) var dials = 0
        private(set) var drops = 0
        private(set) var logged = 0
        private var isUp: Bool
        private let isDead: Bool
        private let isInUse: Bool
        private let hostIsUp: Bool

        init(up: Bool, dead: Bool = false, inUse: Bool = false, hostIsUp: Bool = true) {
            isUp = up; isDead = dead; isInUse = inUse; self.hostIsUp = hostIsUp
        }

        var up: Bool { isUp }
        func dial() throws {
            dials += 1
            let throughDeadTunnel = isUp && isDead && drops == 0
            isUp = true
            if throughDeadTunnel || !hostIsUp { throw Unreachable() }
        }
        func dropIfIdle() -> Bool {
            guard !isInUse else { return false }
            drops += 1; isUp = false
            return true
        }
        func log() { logged += 1 }

        nonisolated func probe() -> VPNReachabilityProbe {
            VPNReachabilityProbe(dial: { try await self.dial() }, hasTunnel: { await self.up },
                                 dropIdleTunnel: { await self.dropIfIdle() },
                                 log: { _ in Task { await self.log() } })
        }
    }

    /// 复用的隧道已经死了：换一条新的再试，判在线；失败原因留在日志里。
    func testDeadReusedTunnelIsReplacedBeforeDeclaringOffline() async {
        let tunnel = FakeTunnel(up: true, dead: true)
        let online = await tunnel.probe().run()
        XCTAssertTrue(online)
        let dials = await tunnel.dials
        XCTAssertEqual(dials, 2)
        await waitUntil { await tunnel.logged == 1 }
    }

    /// 新建的隧道也握不上：主机确实不在，不再多登录一次网关。
    func testFreshTunnelFailureIsNotRetried() async {
        let tunnel = FakeTunnel(up: false, hostIsUp: false)
        let online = await tunnel.probe().run()
        XCTAssertFalse(online)
        let (dials, drops) = (await tunnel.dials, await tunnel.drops)
        XCTAssertEqual(dials, 1)
        XCTAssertEqual(drops, 0)
    }

    /// 隧道上还有用户的连接：不为了一个圆点把它断掉。
    func testTunnelInUseIsNeverDropped() async {
        let tunnel = FakeTunnel(up: true, inUse: true, hostIsUp: false)
        let online = await tunnel.probe().run()
        XCTAssertFalse(online)
        let (dials, up) = (await tunnel.dials, await tunnel.up)
        XCTAssertEqual(dials, 1)
        XCTAssertTrue(up)
    }

    /// 探测关闭（XCTest 宿主里的 `shared`）时什么都不发，状态保持未知。
    func testDisabledProbeKeepsUnknown() async {
        let monitor = HostReachabilityMonitor(probe: nil)
        let t = Task { await monitor.watch(a) }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(monitor.entry(for: a).status, .unknown)
        t.cancel()
    }

    /// 经前置 VPN 的主机：端点带上那个 VPN，经隧道探（用户报过：VPN 主机一直没有在线圆点）；
    /// 同一个地址直连与经 VPN 是两个端点；引用的 VPN 不存在、或还经跳板机时不探。
    func testVPNHostIsProbedThroughItsTunnel() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let context = ModelContext(try ModelContainer(for: Schema(ModelRegistry.types), configurations: config))
        let vpn = VPNProfile()
        vpn.name = "机房"
        vpn.server = "vpn.example.com"
        context.insert(vpn)
        let host = ServerProfile()
        host.host = "192.168.100.11"
        host.port = 22
        host.vpnID = vpn.id
        context.insert(host)
        try context.save()

        let key = try XCTUnwrap(HostEndpointKey(host))
        XCTAssertEqual(key.host, "192.168.100.11")
        XCTAssertEqual(key.vpn?.id, vpn.id)
        XCTAssertNotEqual(key, HostEndpointKey(host: "192.168.100.11", port: 22), "直连与经 VPN 不共用结果")

        host.vpnID = UUID()
        XCTAssertNil(HostEndpointKey(host), "引用的 VPN 不存在：不探")

        host.vpnID = vpn.id
        let jump = ServerProfile()
        context.insert(jump)
        host.jumpHost = jump
        XCTAssertNil(HostEndpointKey(host), "还经跳板机：不探")
    }

    func testMonogram() {
        XCTAssertEqual(ServerProfile.monogram(for: "web-01"), "W")
        XCTAssertEqual(ServerProfile.monogram(for: "  db"), "D")
        XCTAssertEqual(ServerProfile.monogram(for: "生产库"), "生")
        XCTAssertEqual(ServerProfile.monogram(for: "   "), "?")
        XCTAssertEqual(ServerProfile.monogram(for: ""), "?")
    }
}
