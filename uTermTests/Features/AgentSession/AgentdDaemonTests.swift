import XCTest
@testable import uTerm

/// `agentd` 作为后台程序：看状态、停下、意外退出后怎么办，和退出 uTerm 时怎么问。真的起停见 `scripts/agentd-detached-check.sh`。
@MainActor
final class AgentdDaemonTests: XCTestCase {
    private let agentd = FakeAgentd()

    private func makeHost(retries: Int = 1) -> AgentdHost {
        AgentdHost(writers: AgentSessionWriters(), retryDelays: Array(repeating: .milliseconds(5), count: retries), watchesExits: true,
                   connect: { [agentd] in try agentd.connect() })
    }

    private final class Calls { var stops: [Bool] = []; var quits = 0; var running: AgentdDaemon.Status?; var failure: String? }

    private func makeDaemon(_ host: AgentdHost, _ calls: Calls) -> AgentdDaemon {
        AgentdDaemon(host: host, environment: .init(isAvailable: { true }, status: { (calls.running, true) }, stop: { uninstalls in
            calls.stops.append(uninstalls)
            calls.running = nil
            if let failure = calls.failure { throw LocalShellError.stopFailed(failure) }
        }, stopBeforeQuit: { calls.quits += 1 }))
    }

    private static let running: [String: Any] = ["turn": ["turnId": "t1", "prompt": "一", "status": "running"]]

    // MARK: 停下

    func testStoppingInterruptsTheWorkAndDoesNotReconnect() async throws {
        agentd.states = [FakeAgentd.state("s1", Self.running.merging(["nativeSessionId": "n1", "background": [["id": "b", "kind": "command", "status": "running"]]]) { $1 }),
                         FakeAgentd.state("s2", ["task": FakeAgentd.task("k", session: "s2", status: "running")])]
        let host = makeHost(), calls = Calls(), daemon = makeDaemon(host, calls)
        calls.running = .init(pid: 9, isDetached: true, startedAt: Date())
        await daemon.resumeIfRunning()
        XCTAssertTrue(host.isConnected, "上次留下的在跑就接上")
        XCTAssertEqual(host.ongoing, 1, "派出的任务算在主会话上")

        await daemon.stop()
        XCTAssertEqual(calls.stops, [false])
        XCTAssertNil(daemon.status)
        XCTAssertNil(daemon.failure)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(host.isConnected, "用户停的：不自己接回来")
        XCTAssertNil(host.lastUnexpectedExit)
        XCTAssertEqual(host.sessions.count, 1, "任务拿掉，会话留着")
        let session = try XCTUnwrap(host.sessions.first)
        XCTAssertFalse(session.isBusy)
        XCTAssertTrue(session.canSend, "下次说话时接着")
        XCTAssertEqual(session.background.first?.status, .interrupted)
        XCTAssertEqual(host.ongoing, 0)
    }

    func testStopReportsWhatIsLeft() async {
        let calls = Calls(), daemon = makeDaemon(makeHost(), calls)
        calls.failure = "还剩一个"
        await daemon.stop(uninstalls: true)
        XCTAssertEqual(calls.stops, [true])
        XCTAssertEqual(daemon.failure, "还剩一个", "辅助程序给的就是整句，不套别的话")
        XCTAssertTrue(daemon.isInstalled)
    }

    /// 有新的等着换：停下、换新、把原来在跑的接回来，一次做完。
    func testUpdatingNowStopsThenResumes() async throws {
        agentd.states = [FakeAgentd.state("s1", Self.running.merging(["nativeSessionId": "n1", "title": "修登录", "background": [["id": "b", "kind": "command", "status": "running", "description": "跑测试"]]]) { $1 })]
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [.milliseconds(5)], bundledBuild: 99, watchesExits: true, connect: { [agentd] in try agentd.connect() })
        let calls = Calls(), daemon = makeDaemon(host, calls)
        calls.running = .init(pid: 9, isDetached: false, startedAt: Date())
        await daemon.resumeIfRunning()
        XCTAssertTrue(daemon.isUpdateWaiting)
        XCTAssertEqual(host.interruptible.last, "跑测试")
        XCTAssertEqual(host.interruptible.count, 2, "在跑的一轮和它的后台命令")

        var order: [String] = []
        calls.failure = "还剩一个"
        await daemon.update {
            order.append("停 bot \(calls.stops.count)")
            return { order.append("启动 bot \(calls.stops.count)") }
        }
        XCTAssertEqual(order, ["停 bot 0", "启动 bot 1"], "没停干净也把 bot 接回来")
        XCTAssertEqual(daemon.failure, "还剩一个")
        XCTAssertFalse(daemon.isUpdateWaiting)
        XCTAssertFalse(daemon.isUpdating)
    }

    func testInterruptionsAreListedByName() {
        XCTAssertEqual(AgentdDaemon.interruptions([], bots: []), "")
        XCTAssertEqual(AgentdDaemon.interruptions(["甲", "乙", "丙"], bots: ["b1"], limit: 2).split(separator: "\n").count, 5, "一行标题、两件、还有几个、bot")
    }

    func testNothingIsStartedJustToLook() async {
        let host = makeHost(), daemon = makeDaemon(host, Calls())
        await daemon.resumeIfRunning()
        daemon.stopBeforeQuit()
        XCTAssertEqual(agentd.connections, 0)
    }

    // MARK: 意外退出

    func testAnUnexpectedExitIsReconnectedAndRemembered() async throws {
        agentd.states = [FakeAgentd.state("s1", Self.running)]
        let host = makeHost()
        await host.start()
        agentd.states = []
        agentd.disconnect()
        await waitFor("接回来") { self.agentd.connections == 2 && host.isConnected }
        XCTAssertNotNil(host.lastUnexpectedExit)
        XCTAssertEqual(host.sessions.first?.isBusy, false)
    }

    /// 一接上就又没的：不反复起，等用户点。
    func testItStopsReconnectingWhenItKeepsExiting() async throws {
        agentd.states = [FakeAgentd.state("s1")]
        let host = makeHost()
        await host.start()
        for round in 1..<AgentdHost.exitLimit {
            agentd.disconnect()
            await waitFor("第 \(round) 次接回来") { self.agentd.connections == round + 1 && host.isConnected }
        }
        agentd.disconnect()
        await waitFor("断开") { !host.isConnected }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(agentd.connections, AgentdHost.exitLimit, "不再自己接")
        guard case .ended(let reason) = host.sessions.first?.phase else { return XCTFail("要说明原因") }
        XCTAssertEqual(reason, AgentSessionText.message(for: AgentdWire.Failure.keepsExiting))
        await host.reconnect()
        XCTAssertTrue(host.isConnected, "用户点了就再试")
        agentd.disconnect()
        await waitFor("重新数") { self.agentd.connections == AgentdHost.exitLimit + 2 && host.isConnected }
    }

    /// 请旧的一份让位也会断开，不算意外。
    func testRetiringIsNotAnUnexpectedExit() async {
        agentd.build = 2
        agentd.capabilities += [AgentdWire.retireCapability, AgentdWire.autoRunCapability]
        agentd.states = [FakeAgentd.state("s1", Self.running)]
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [.milliseconds(5)], bundledBuild: 3, watchesExits: true,
                              connect: { [agentd] in try agentd.connect() })
        host.replaceDelay = .milliseconds(5)
        await host.start()
        agentd.onRetire = { $0.build = 3; $0.states = [] }
        agentd.send("turn.finished", data: ["status": "completed"])
        await waitFor("换掉") { self.agentd.connections >= 2 && host.isConnected && !host.isUpdateWaiting }
        XCTAssertNil(host.lastUnexpectedExit)
    }

    // MARK: 退出 uTerm

    func testOngoingCountsScheduledSessionsOnly() async {
        let later = ISO8601DateFormatter().string(from: Date().addingTimeInterval(7200))
        agentd.states = [FakeAgentd.state("s1", ["auto": ["enabled": true, "nextRunAt": later]]), FakeAgentd.state("s2", ["auto": ["enabled": true]]),
                         FakeAgentd.state("s3")]
        let host = makeHost()
        await host.start()
        XCTAssertEqual(host.ongoing, 1, "等着定时的要算，空着的不算")
    }

    func testQuitDecisions() {
        typealias Policy = TerminalQuitPolicy
        XCTAssertEqual(Policy.decision(.ask, terminals: 0, chats: 0), .keep)
        XCTAssertNil(Policy.decision(.ask, terminals: 0, chats: 1), "只有会话在跑也要问")
        XCTAssertNil(Policy.decision(.ask, terminals: 1, chats: 0))
        XCTAssertEqual(Policy.decision(.keep, terminals: 2, chats: 2), .keep)
        XCTAssertEqual(Policy.decision(.endAll, terminals: 0, chats: 2), .end)
        XCTAssertEqual(Policy.decision(.endAll, terminals: 0, chats: 0), .end, "空闲的后台程序也结束")
        XCTAssertEqual(Policy.decision(.end, terminals: 2, chats: 0), .end)
        XCTAssertNil(Policy.decision(.end, terminals: 2, chats: 1), "旧版选的时候只管终端：不替用户结束会话")
    }

    func testQuitQuestionNamesWhatIsRunning() {
        let terminals = TerminalQuitPolicy.question(terminals: 2, chats: 0), chats = TerminalQuitPolicy.question(terminals: 0, chats: 1)
        let both = TerminalQuitPolicy.question(terminals: 2, chats: 1)
        XCTAssertTrue(both.title.contains("2") && both.title.contains("1"), both.title)
        XCTAssertNotEqual(terminals.text, both.text)
        XCTAssertEqual(chats.text, both.text)
    }
}
