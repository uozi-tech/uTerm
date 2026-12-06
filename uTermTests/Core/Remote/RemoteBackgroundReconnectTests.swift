import CryptoKit
import Foundation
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
}
