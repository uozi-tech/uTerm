import CoreVideo
import CryptoKit
import Foundation
@preconcurrency import Network
import XCTest
@testable import uTerm

/// 2026-12-05 真机日志里的几件事：
/// - 手机在后台（系统给的后台时间早已用完）被短暂唤醒时照样重连 Mac，刚连上就被挂起、连接随即被系统掐断，
///   手机却以为还连着，几分钟后才发现；
/// - 每次重连都同时给这台 Mac 的全部会话（最多 42 个）发接入，正看着的那个标签排在别的后面才拿到画面；
/// - 接入超时把挂起的时间也算进去，一醒来几十个计时同时到点；
/// - 接入的结果和耗时两端都不落盘，卡住时从日志里看不出停在哪一步。
@MainActor
final class RemoteBackgroundReconnectTests: XCTestCase {

    // MARK: - 后台不重连

    /// 后台时间用完以后：退避到点也不重连，网络变化的叫醒也不算，只有回到前台才放行。
    func test_held_gate_ignores_timeouts_and_kicks_until_released() async {
        let gate = RemoteRetryGate()
        gate.hold()
        var returned = false
        let waiting = Task { @MainActor in
            let woke = await gate.wait(.milliseconds(30))
            returned = true
            return woke
        }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(returned, "后台挂着时退避到点也不该去重连")
        gate.kick()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(returned, "后台时网络变化的叫醒也不该让它去重连")
        gate.release()
        let woke = await waiting.value
        XCTAssertTrue(woke, "回前台放行要报「被叫醒」，调用方据此把退避清零")
    }

    /// 等待开始时已经挂着：同样等到放行。放行之后照旧按时到点。
    func test_gate_held_before_waiting_waits_for_release_then_behaves_normally() async {
        let gate = RemoteRetryGate()
        gate.hold()
        XCTAssertTrue(gate.isHeld)
        let waiting = Task { await gate.wait(.seconds(30)) }
        try? await Task.sleep(for: .milliseconds(50))
        gate.release()
        let woke = await waiting.value
        XCTAssertTrue(woke)
        XCTAssertFalse(gate.isHeld)
        let timedOut = await gate.wait(.milliseconds(20))
        XCTAssertFalse(timedOut, "放行之后到点返回 false，和以前一样")
    }

    /// 挂着的时候关标签：等待立刻结束，不算被叫醒。
    func test_cancelled_wait_returns_promptly_while_held() async {
        let gate = RemoteRetryGate()
        gate.hold()
        let waiting = Task { await gate.wait(.seconds(30)) }
        try? await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now
        waiting.cancel()
        let woke = await waiting.value
        XCTAssertFalse(woke)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
    }

    private func pairedDirectory() throws -> (RemoteMacDirectory, RemoteMacDirectory.Mac, String) {
        let suite = "RemoteBackgroundReconnectTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try identity.trust(RemotePeer(id: UUID(), name: "Mac", publicKey: Data(repeating: 3, count: 32),
                                      pairedAt: .now, platform: RemoteDevicePlatform.mac.rawValue))
        let directory = RemoteMacDirectory(identity: identity, relayStore: nil, defaults: defaults,
                                           accountDevices: nil)
        return (directory, try XCTUnwrap(directory.macs.first), suite)
    }

    /// 目录：后台时间用完 → 每台 Mac 的重连都挂起，期间新建的客户端也一样；回到前台全部放行。
    func test_directory_holds_reconnects_after_background_time_and_releases_on_foreground() throws {
        let (directory, mac, suite) = try pairedDirectory()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let existing = directory.client(for: mac)
        directory.enteredBackground()
        XCTAssertFalse(existing.retryGate.isHeld, "后台时间还没用完（切出去回个消息）时照常重连，连接才不断")
        directory.backgroundTimeEnded()
        XCTAssertTrue(existing.retryGate.isHeld)
        directory.returnedToForeground()
        XCTAssertFalse(existing.retryGate.isHeld)

        let (fresh, _, suite2) = try pairedDirectory()
        defer { UserDefaults().removePersistentDomain(forName: suite2) }
        fresh.enteredBackground()
        fresh.backgroundTimeEnded()
        let created = fresh.client(for: try XCTUnwrap(fresh.macs.first))
        XCTAssertTrue(created.retryGate.isHeld, "后台里新建的客户端也不该重连")
        fresh.returnedToForeground()
        XCTAssertFalse(created.retryGate.isHeld, "回到前台要放行")
    }

    // MARK: - 正看着的标签先接入

    func test_watched_attach_is_sent_at_once_even_when_unwatched_ones_are_waiting() {
        var scheduler = RemoteAttachScheduler(unwatchedLimit: 2)
        let unwatched = (0..<4).map { _ in UUID() }
        let sent = unwatched.map { scheduler.request($0, sessionID: UUID(), watched: false) }
        XCTAssertEqual(sent, [true, true, false, false], "没人看的同时最多 2 个在途，其余排队")
        let watched = UUID()
        XCTAssertTrue(scheduler.request(watched, sessionID: UUID(), watched: true), "正看着的标签不排队")
        XCTAssertEqual(scheduler.finish(unwatched[0]), [], "有正看着的还没回，没人看的先别发")
        XCTAssertEqual(scheduler.finish(watched), [unwatched[2]], "正看着的回了，排着的按先后补上空位")
        XCTAssertEqual(scheduler.finish(unwatched[1]), [unwatched[3]])
        XCTAssertEqual(scheduler.finish(unwatched[2]), [])
    }

    /// 排着队的标签被切到眼前：马上发，不再等前面的。
    func test_promoted_queued_attach_is_sent_immediately() {
        var scheduler = RemoteAttachScheduler(unwatchedLimit: 1)
        let first = UUID(), queued = UUID(), queuedSession = UUID()
        XCTAssertTrue(scheduler.request(first, sessionID: UUID(), watched: false))
        XCTAssertFalse(scheduler.request(queued, sessionID: queuedSession, watched: false))
        XCTAssertEqual(scheduler.promote(sessionID: queuedSession), [queued])
        XCTAssertEqual(scheduler.finish(first), [], "提上去的那个已经在途，不重复发")
        XCTAssertEqual(scheduler.promote(sessionID: UUID()), [], "不在队里的会话什么也不做")
    }

    /// 连接断了：排着的全部作废交还，在途的计数清零；之后迟到的 finish 不影响新连接上的排队。
    func test_reset_hands_back_queued_attaches_and_ignores_stale_finishes() {
        var scheduler = RemoteAttachScheduler(unwatchedLimit: 1)
        let inFlight = UUID(), queued = UUID()
        XCTAssertTrue(scheduler.request(inFlight, sessionID: UUID(), watched: false))
        XCTAssertFalse(scheduler.request(queued, sessionID: UUID(), watched: false))
        XCTAssertEqual(scheduler.reset(), [queued])
        let next = UUID()
        XCTAssertTrue(scheduler.request(next, sessionID: UUID(), watched: false), "新连接从空开始")
        XCTAssertEqual(scheduler.finish(inFlight), [], "旧连接上那一次迟到的结束不能占新连接的名额")
        XCTAssertFalse(scheduler.request(UUID(), sessionID: UUID(), watched: false), "名额仍被 next 占着")
    }

    // MARK: - 接入超时不算挂起的时间

    /// 假时钟：每次睡多久由脚本决定（模拟挂起时某一次睡了很久）。
    private final class ScriptedClock: @unchecked Sendable {
        var now = ContinuousClock.now
        var overshoot: [Duration] = []
        var sleeps = 0
        func sleep(_ step: Duration) {
            sleeps += 1
            now += step + (overshoot.isEmpty ? .zero : overshoot.removeFirst())
        }
    }

    func test_awake_wait_does_not_count_time_spent_suspended() async throws {
        let clock = ScriptedClock()
        // 第二次睡的时候 App 被挂起了 10 分钟。
        clock.overshoot = [.zero, .seconds(600)]
        try await RemoteAwakeClock.sleep(for: .seconds(20), slice: .seconds(5),
                                         now: { clock.now }, sleeper: { clock.sleep($0) })
        XCTAssertEqual(clock.sleeps, 4, "挂起的那一拍只算原定的 5 秒（不算挂起的 10 分钟），醒着的凑够 20 秒才到点")
    }

    func test_awake_wait_counts_normal_sleeps_fully() async throws {
        let clock = ScriptedClock()
        try await RemoteAwakeClock.sleep(for: .seconds(12), slice: .seconds(5),
                                         now: { clock.now }, sleeper: { clock.sleep($0) })
        XCTAssertEqual(clock.sleeps, 3, "5 + 5 + 2")
    }

    // MARK: - 接入记账（落盘日志）

    func test_attach_tally_reports_one_summary_when_the_batch_drains() {
        var tally = RemoteAttachTally()
        let start = ContinuousClock.now
        let a = UUID(), b = UUID(), c = UUID()
        let slowSession = UUID()
        tally.begin(a, at: start)
        tally.begin(b, at: start)
        XCTAssertNil(tally.end(a, sessionID: UUID(), error: nil, at: start + .milliseconds(40)))
        tally.begin(c, at: start + .milliseconds(50))
        XCTAssertNil(tally.end(c, sessionID: UUID(), error: "终端已关闭", at: start + .milliseconds(90)))
        let summary = tally.end(b, sessionID: slowSession, error: nil, at: start + .milliseconds(2300))
        XCTAssertEqual(summary?.count, 3)
        XCTAssertEqual(summary?.failures, 1)
        XCTAssertEqual(summary?.fastest, .milliseconds(40))
        XCTAssertEqual(summary?.slowest, .milliseconds(2300))
        XCTAssertEqual(summary?.slowestSession, slowSession)
        XCTAssertEqual(summary?.span, .milliseconds(2300), "从这一批第一个发出到最后一个回来")
        XCTAssertTrue(summary?.logLine.contains("3 个") == true)
        XCTAssertNil(tally.end(a, sessionID: UUID(), error: nil, at: start), "没登记过的结束不算")
    }

    func test_attach_tally_drops_unfinished_batch_on_reset() {
        var tally = RemoteAttachTally()
        let start = ContinuousClock.now
        tally.begin(UUID(), at: start)
        tally.begin(UUID(), at: start)
        XCTAssertEqual(tally.reset(), 2, "连接断开时还没回的个数（记进断开那条日志）")
        let fresh = UUID()
        tally.begin(fresh, at: start)
        XCTAssertEqual(tally.end(fresh, sessionID: UUID(), error: nil, at: start + .milliseconds(5))?.count, 1)
    }

    // MARK: - 2026-12-09 真机（iPhone Duo）：回前台重连桌面卡在「正在重新连接」

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private final class FrameCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var countValue = 0
        func record() { lock.withLock { countValue += 1 } }
        var count: Int { lock.withLock { countValue } }
    }

    private struct DesktopReconnectFixture {
        let registry: TerminalSessionRegistry
        let terminal: TerminalSession
        let terminalID: UUID
        let mac: FakeDesktopMac
        let server: RemoteHostServer
        let proxy: RemoteFaultProxy
        let client: RemoteMacClient
        let displayHooks: DisplayInUseHook
    }

    @MainActor
    private final class DisplayInUseHook {
        var onDisplayInUse: ((Bool) -> Void)?
    }

    /// `clientHost` 传 `"::1"`、而 `proxy` 上游连 `"127.0.0.1"` 时，两端伴随 UDP 分别绑在 IPv6-only 与 IPv4 上，
    /// `.pathCheck` 永不互通，`await link.waitForCompanionVideo(limit: 120ms)` 每次建连后都稳定挂起满 120 ms，
    /// 用来精确复现 `2026-12-09 22:25:33`（记录 `7099ff`）在等待伴随 UDP 期间旧连接断开的竞态。
    private func makeDesktopFixture(clientHost: NWEndpoint.Host = "127.0.0.1",
                                    heartbeat: RemoteHeartbeat = .standard) async throws -> DesktopReconnectFixture {
        let registry = TerminalSessionRegistry()
        let terminal = TerminalSession()
        await terminal.connect(using: MockBackend())
        let terminalID = UUID()
        registry.register(TerminalSessionEntry(id: terminalID, serverID: UUID(), serverName: "测试主机",
                                               windowKind: TerminalWindowKind.workspace, title: "zsh",
                                               connectedAt: Date()), session: terminal)
        let mac = FakeDesktopMac()
        let displayHooks = DisplayInUseHook()
        var environment = mac.environment()
        let baseDisplaysInUse = environment.displaysInUse
        environment.displaysInUse = { inUse in
            baseDisplaysInUse(inUse)
            displayHooks.onDisplayInUse?(inUse)
        }
        let server = RemoteHostServer(registry: registry,
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      peerSilenceLimit: heartbeat.peerSilenceLimit,
                                      desktopEnvironment: environment)
        server.start()
        let serverReady = await waitUntil { server.port != nil }
        XCTAssertTrue(serverReady)
        let proxy = try RemoteFaultProxy(targetPort: try XCTUnwrap(server.port))
        let proxyReady = await waitUntil { proxy.port != nil }
        XCTAssertTrue(proxyReady)
        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: clientHost,
                                                         port: NWEndpoint.Port(rawValue: try XCTUnwrap(proxy.port))!),
                                     identity: phoneIdentity,
                                     heartbeat: heartbeat)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        return DesktopReconnectFixture(registry: registry, terminal: terminal, terminalID: terminalID,
                                       mac: mac, server: server, proxy: proxy, client: client,
                                       displayHooks: displayHooks)
    }

    /// 复现 2026-12-09 22:25:33 真机 `7099ff` 现场：
    /// 回前台后桌面流在 `startDesktop` 等待伴随 UDP 探测（`waitForCompanionVideo`）期间旧连接断开并跑完 `linkClosed`，
    /// 紧接着同一客户端上的终端重连建好了新连接 `link_B`。旧实现没在 `await` 之后校验 `self.link === link`，
    /// 把 `continuation` 塞进了已被清空过的 `desktopWaiters` 并往已关闭的旧连接发 `desktopStart`，从此永远卡在「正在重新连接」。
    func test_desktop_reconnect_is_not_stranded_when_link_drops_mid_companion_wait_and_terminal_reconnects() async throws {
        let fixture = try await makeDesktopFixture(clientHost: "::1")
        defer {
            fixture.server.stop()
            fixture.proxy.stop()
            fixture.terminal.dispose()
        }

        let backend = RemoteTerminalBackend(client: fixture.client, sessionID: fixture.terminalID)
        await backend.resize(cols: 64, rows: 20)
        try await backend.connect()
        let drain = Task { for await _ in backend.outputItems {} }
        defer { drain.cancel() }

        let frames = FrameCounter()
        let desktop = RemoteDesktopSession(client: fixture.client, maxWidth: 640, maxHeight: 400)
        desktop.receiver.setHandlers(onImage: { _, _ in frames.record() }, onCursor: { _ in })
        defer { desktop.stop() }
        await desktop.start()
        let firstReady = await waitUntil { desktop.state == .streaming && frames.count >= 1 }
        XCTAssertTrue(firstReady, "首次开流应成功出帧：\(desktop.state)")

        // 模拟退到后台且后台时间耗尽，旧连接被系统掐断。
        desktop.setBackgrounded(true)
        fixture.client.retryGate.hold()
        fixture.client.disconnect()
        let enteredReconnecting = await waitUntil {
            if case .reconnecting = desktop.state { return true }
            return false
        }
        XCTAssertTrue(enteredReconnecting)

        // 模拟回到前台：`release` 唤醒终端与桌面一起连上 `link_A`；随后 `desktop` 卡在 `link_A` 的 120 ms 伴随 UDP 探测里时，
        // `link_A` 在 ~35 ms 处断开，终端立刻把 `client` 重连到 `link_B`。
        fixture.client.retryGate.release()
        desktop.setBackgrounded(false)
        let connectedLinkA = await waitUntil { fixture.client.state == .connected }
        XCTAssertTrue(connectedLinkA)
        try? await Task.sleep(for: .milliseconds(35))
        fixture.client.disconnect()

        let before = frames.count
        let recovered = await waitUntil(8) {
            fixture.terminal.remoteController != nil && desktop.state == .streaming && frames.count > before
        }
        XCTAssertTrue(recovered, "旧连接在 waitForCompanionVideo 期间断开后，桌面流应在新连接上继续重连出画面，实际状态：\(desktop.state)")
        await backend.close()
    }

    /// Mac 端或半开连接迟迟不回 `desktopStarted`：桌面开流必须按 `desktopReplyTimeout` 主动断开假死连接并重连，不能无限挂死。
    func test_desktop_start_without_reply_times_out_and_recovers_when_link_resumes() async throws {
        let slowHeartbeat = RemoteHeartbeat(pingInterval: 60, replyLimit: 600, probeReplyLimit: 5, peerSilenceLimit: 600)
        let fixture = try await makeDesktopFixture(heartbeat: slowHeartbeat)
        defer {
            fixture.server.stop()
            fixture.proxy.stop()
            fixture.terminal.dispose()
        }
        fixture.client.desktopReplyTimeout = .milliseconds(400)

        // 1. 直接调 `startDesktop` 撞上半开假死链路：应在 `desktopReplyTimeout` 内超时并掐断死连接，不等 600s 心跳。
        fixture.proxy.setMode(.stalled)
        let sink = RemoteChannelSink(onOutput: { _ in }, onClosed: { _, _ in })
        let started = ContinuousClock.now
        do {
            _ = try await fixture.client.startDesktop(
                RemoteDesktopStartRequest(requestID: UUID(), maxWidth: 640, maxHeight: 400, codec: .hevc),
                sink: sink)
            XCTFail("链路假死不回 desktopStarted 时 startDesktop 应超时失败")
        } catch {}
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3), "应按 desktopReplyTimeout 放弃，而不是无限等待")
        XCTAssertNotEqual(fixture.client.state, .connected, "开流超时应主动断开假死连接")

        // 2. 链路恢复转发后，`RemoteDesktopSession` 能干净连上并解出首帧。
        fixture.proxy.setMode(.forwarding)
        let frames = FrameCounter()
        let desktop = RemoteDesktopSession(client: fixture.client, maxWidth: 640, maxHeight: 400)
        desktop.receiver.setHandlers(onImage: { _, _ in frames.record() }, onCursor: { _ in })
        defer { desktop.stop() }
        await desktop.start()
        let streaming = await waitUntil(6) { desktop.state == .streaming && frames.count >= 1 }
        XCTAssertTrue(streaming, "超时断死连接后重开桌面流应正常恢复：\(desktop.state)")
    }

    /// 同终端的 `test_link_dropping_right_after_reattach_reply_does_not_strand_the_terminal`：
    /// 重连时 Mac 刚发出 `desktopStarted` 连接就断了，主线程若先处理断开再交回开流结果，`RemoteDesktopSession`
    /// 不能把死连接当成 `.streaming` 收下并退出重连循环。
    func test_link_dropping_right_after_desktop_started_reply_does_not_strand_the_session() async throws {
        let fixture = try await makeDesktopFixture()
        defer {
            fixture.server.stop()
            fixture.proxy.stop()
            fixture.terminal.dispose()
        }
        let frames = FrameCounter()
        let desktop = RemoteDesktopSession(client: fixture.client, maxWidth: 640, maxHeight: 400)
        desktop.receiver.setHandlers(onImage: { _, _ in frames.record() }, onCursor: { _ in })
        defer { desktop.stop() }
        await desktop.start()
        let firstReady = await waitUntil { desktop.state == .streaming && frames.count >= 1 }
        XCTAssertTrue(firstReady)

        fixture.client.disconnect()
        let released = await waitUntil { fixture.server.desktopViewer == nil }
        XCTAssertTrue(released)

        let client = fixture.client
        let server = fixture.server
        var trapped = false
        fixture.displayHooks.onDisplayInUse = { inUse in
            guard inUse, !trapped else { return }
            trapped = true
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Thread.sleep(forTimeInterval: 0.25)
                    client.disconnect()
                    Thread.sleep(forTimeInterval: 0.25)
                }
            }
        }
        let sprung = await waitUntil(8) { trapped }
        XCTAssertTrue(sprung, "桌面重连应走到 Mac 认下开流那一步")
        fixture.displayHooks.onDisplayInUse = nil

        let before = frames.count
        let recovered = await waitUntil(10) {
            server.desktopViewer != nil && desktop.state == .streaming && frames.count > before
        }
        XCTAssertTrue(recovered, "desktopStarted 晚于断开交回时，桌面会话应继续重连并恢复出帧：\(desktop.state)")
    }

    /// 局域网伴随 UDP 心跳的后台挂起豁免：
    /// 定时器隔超 3 拍才醒判定为系统挂起；`noteResumed()` 刷新 `lastHeardNanos` 并补发 `.pathCheck`，
    /// 避免回前台 TCP 先收到 `.pong` 刷新 `lastArrival` 时把活着的连接误判为 UDP 静默断开。
    func test_lan_companion_probe_treats_long_timer_gap_as_suspend_and_resets_silence_on_resume() async throws {
        let second: UInt64 = 1_000_000_000
        XCTAssertFalse(RemoteLANCompanionProbe.wasSuspended(sinceLastBeatNanos: second))
        XCTAssertFalse(RemoteLANCompanionProbe.wasSuspended(sinceLastBeatNanos: 2 * second + second / 2))
        XCTAssertTrue(RemoteLANCompanionProbe.wasSuspended(sinceLastBeatNanos: 3 * second + 1))
        XCTAssertTrue(RemoteLANCompanionProbe.wasSuspended(sinceLastBeatNanos: 10 * second))

        let loopback = NWEndpoint.hostPort(host: "127.0.0.1", port: 9)
        let socketA = try XCTUnwrap(RemoteLANDatagramSocket(localEndpoint: loopback, remoteEndpoint: loopback))
        let socketB = try XCTUnwrap(RemoteLANDatagramSocket(localEndpoint: loopback, remoteEndpoint: loopback))
        let queueA = DispatchQueue(label: "test.lan.probe.a")
        let queueB = DispatchQueue(label: "test.lan.probe.b")
        let sendKey = SymmetricKey(size: .bits256)
        let recvKey = SymmetricKey(size: .bits256)

        var verifiedA = false
        var verifiedB = false
        var transportA: RemoteP2PTransport?
        var transportB: RemoteP2PTransport?

        let probeA = RemoteLANCompanionProbe(
            socket: socketA,
            checkKeys: .lanCheck(sessionSend: sendKey, sessionReceive: recvKey),
            controlKeys: .lanControl(sessionSend: sendKey, sessionReceive: recvKey),
            mediaKeys: .media(sessionSend: sendKey, sessionReceive: recvKey),
            queue: queueA,
            onVerified: { media in transportA = media; verifiedA = true },
            onFailed: {}
        )
        let probeB = RemoteLANCompanionProbe(
            socket: socketB,
            checkKeys: .lanCheck(sessionSend: recvKey, sessionReceive: sendKey),
            controlKeys: .lanControl(sessionSend: recvKey, sessionReceive: sendKey),
            mediaKeys: .media(sessionSend: recvKey, sessionReceive: sendKey),
            queue: queueB,
            onVerified: { media in transportB = media; verifiedB = true },
            onFailed: {}
        )
        defer {
            queueA.sync { probeA.cancel(); transportA?.cancel() }
            queueB.sync { probeB.cancel(); transportB?.cancel() }
        }

        let portA = socketA.localPort
        let portB = socketB.localPort
        queueA.sync { probeA.receivePeerPort(portB) }
        queueB.sync { probeB.receivePeerPort(portA) }

        let ready = await waitUntil(2) {
            queueA.sync { verifiedA } && queueB.sync { verifiedB }
        }
        XCTAssertTrue(ready, "回环伴随 UDP 应完成双向验证")

        let staleHeard = queueA.sync { probeA.lastHeardNanos }
        let beforePeerHeard = queueB.sync { probeB.lastHeardNanos }
        try? await Task.sleep(for: .milliseconds(30))

        // 模拟回前台：`noteResumed()` 立即推进本端 `lastHeardNanos`，并补发 `.pathCheck` 让对端也收到最新心跳。
        queueA.sync { probeA.noteResumed() }
        let resumedHeard = queueA.sync { probeA.lastHeardNanos }
        XCTAssertGreaterThan(resumedHeard, staleHeard)
        let now = DispatchTime.now().uptimeNanoseconds
        XCTAssertFalse(RemoteLANCompanionProbe.wentSilent(lastHeardNanos: resumedHeard,
                                                          lastArrivalNanos: now,
                                                          now: now),
                       "回前台重置后即便 TCP 立刻收到回音也不应误判为 UDP 静默")

        let peerRefreshed = await waitUntil(2) {
            queueB.sync { probeB.lastHeardNanos > beforePeerHeard }
        }
        XCTAssertTrue(peerRefreshed, "回前台补发的 .pathCheck 应刷新对端的 lastHeardNanos")
    }
}
