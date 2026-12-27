import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 收起来的过程有多贵：长会话里一轮几百步接着做、几个子代理同时报进展、点开几百步。真的视图、真的文档，`agentd` 是假的。
/// 毫秒只打印（Debug 是 `-Onone`），断言只拦「跟着整篇走」和「展开状态丢了」。
@MainActor
final class AgentProcessCostTests: XCTestCase {
    private let agentd = FakeAgentd()
    private var window: NSWindow?
    private var host: AgentdHost?


    override func tearDown() async throws {
        window?.contentView = NSView()
        window?.orderOut(nil)
    }

    private func milliseconds(_ body: () -> Void) -> Double {
        let start = CACurrentMediaTime()
        body()
        return (CACurrentMediaTime() - start) * 1000
    }

    private func step(_ index: Int) -> [String: Any] {
        FakeAgentd.tool(["id": "s\(index)", "name": index % 3 == 0 ? "Read" : "Bash", "status": "completed", "command": "make test-\(index)",
                         "input": ["file_path": "/src/file\(index).swift"], "output": String(repeating: "line \(index)\n", count: 20),
                         "startedAt": "2026-12-27T03:00:00Z", "completedAt": "2026-12-27T03:00:03Z"], id: "s\(index)")
    }

    private func agent(_ index: Int, steps: Int, tick: Int) -> [String: Any] {
        ["id": "g\(index)", "toolCallId": "c\(index)", "kind": "subagent", "status": "running", "description": "子代理 \(index)", "prompt": "看看",
         "step": "第 \(tick) 次：运行测试", "startedAt": "2026-12-27T03:00:00Z", "steps": (0..<steps).map { step in
             ["id": "g\(index)-\(step)", "name": "Bash", "target": "go test ./pkg\(step)", "status": "completed",
              "startedAt": "2026-12-27T03:00:00Z", "completedAt": "2026-12-27T03:00:02Z"]
         }]
    }

    private func mount(earlierTurns: Int) async throws -> (AgentdSession, AgentdSessionFeed, NSHostingView<AnyView>, AgentTranscriptMetalView) {
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { [agentd] in try agentd.connect() })
        self.host = host
        let turn: (Int) -> [String: Any] = { [self] index in
            ["turnId": "e\(index)", "prompt": "第 \(index) 个问题", "status": "completed", "startedAt": "2026-12-27T02:00:00Z", "finishedAt": "2026-12-27T02:01:42Z",
             "transcript": ["parts": [step(100_000 + index * 2), step(100_001 + index * 2), FakeAgentd.text("第 \(index) 段回答，**写长一点**，好让它折行。\n\n- 一\n- 二", id: "a\(index)")]]]
        }
        agentd.states = [FakeAgentd.state("s1", ["earlierTurns": (0..<earlierTurns).map(turn), "turn": ["turnId": "t", "prompt": "做一件大事", "status": "running"]])]
        await host.start()
        let session = try XCTUnwrap(host.sessions.first)
        let feed = AgentdSessionFeed(session: session)
        feed.slotView = { slot, _ in slot == .live ? AnyView(AgentLiveRows(work: feed.liveWork, state: feed.process)) : AnyView(EmptyView()) }
        let control = AgentTranscriptMetalControl()
        let view = NSHostingView(rootView: AnyView(AgentTranscriptMetalMessages(transcript: feed, style: .console, behavior: .chat(), control: control)
            .frame(width: 820, height: 700)))
        view.frame = NSRect(x: 0, y: 0, width: 820, height: 700)
        window = ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .transparentOnScreen)
        ProbeWindow.isolateHostWindows(keeping: [window!])
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        return (session, feed, view, try XCTUnwrap(control.view))
    }

    private func measure(earlierTurns: Int) async throws -> (steps: Double, agents: Double) {
        let (session, feed, host, view) = try await mount(earlierTurns: earlierTurns)
        // 一轮 300 步，接着一步步做；做完的那几步展开着。
        var parts = (0..<300).map(step)
        agentd.send("turn.updated", turn: "t", data: ["parts": parts])
        await waitFor("300 步") { session.turns.last?.transcript.items.count == 300 }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let slot = MarkdownDocumentSlot.markdown(id: "process:s0.steps")
        let open = milliseconds { view.onKey?("s0.steps"); host.layoutSubtreeIfNeeded() }
        XCTAssertTrue(view.sourceText.contains(slot), "点开了")
        view.updateDurations.removeAll()
        for index in 300..<330 {
            parts.append(step(index))
            agentd.send("turn.updated", turn: "t", data: ["parts": parts])
            await waitFor("第 \(index) 步") { session.turns.last?.transcript.items.count == index + 1 }
            host.layoutSubtreeIfNeeded()
        }
        let steps = view.updateDurations
        XCTAssertTrue(view.sourceText.contains(slot), "接着做，展开的不收回去")

        // 五个子代理各一百步，同时报进展，其中一个展开着。
        parts += (0..<5).map { FakeAgentd.tool(["id": "c\($0)", "name": "Agent", "category": "agent", "itemType": "subagent", "status": "completed",
                                                "input": ["description": "子代理 \($0)", "prompt": "看看"]], id: "c\($0)") }
        agentd.send("turn.updated", turn: "t", data: ["parts": parts])
        feed.process.toggle("run:g0")
        var agents: [Double] = [], pure: [Double] = []
        for tick in 0..<20 {
            agentd.send("background.updated", data: ["tasks": (0..<5).map { agent($0, steps: 100, tick: tick) }])
            await waitFor("进展 \(tick)") { session.background.count == 5 && session.background.allSatisfy { $0.step.hasPrefix("第 \(tick) 次") } }
            pure.append(milliseconds { _ = feed.items })
            // 槽里的视图在下一圈才更新：连同那一圈一起算。
            agents.append(milliseconds {
                host.layoutSubtreeIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(mode: .default, before: Date())
            })
        }
        XCTAssertTrue(feed.process.isOpen("run:g0"))
        func p(_ values: [Double], _ q: Double) -> Double { ProbeMetrics.percentile(values, q) }
        print(String(format: "[process-cost] earlier=%d open300=%.1fms step p50=%.2f p95=%.2fms agents(5x100) layout p50=%.2f p95=%.2fms items p50=%.2fms",
                     earlierTurns, open, p(steps, 0.5), p(steps, 0.95), p(agents, 0.5), p(agents, 0.95), p(pure, 0.5)))
        return (p(steps, 0.5), p(agents, 0.5))
    }

    func testCostDoesNotFollowTheWholeSession() async throws {
        let short = try await measure(earlierTurns: 20)
        await tearDownWindow()
        let long = try await measure(earlierTurns: 1_000)
        XCTAssertLessThan(long.steps, short.steps * 5 + 4, "50 倍长的会话，多做一步不该慢出好几倍")
        XCTAssertLessThan(long.agents, short.agents * 5 + 8)
    }

    private func tearDownWindow() async {
        window?.contentView = NSView()
        window?.orderOut(nil)
        window = nil
        agentd.disconnect()
    }

    /// 收起的一轮有 1000 步：点开只先摆最后一段。
    func testOpeningALongProcess() throws {
        let items = (0..<1_000).map { index in
            AgentTranscriptItem(id: "\(index)", kind: .toolCall(AgentToolCall(toolUseID: "\(index)", name: "Bash", summary: "make \(index)",
                result: AgentToolResult(toolUseID: "\(index)", content: AgentClippedText("ok", limit: 10), isError: index % 50 == 0, imageCount: 0))))
        }
        let state = AgentProcessState()
        let first = milliseconds { _ = NSHostingView(rootView: AgentProcessSteps(items: items, state: state).frame(width: 760)).fittingSize }
        state.toggle("0.earlier")
        let all = milliseconds { _ = NSHostingView(rootView: AgentProcessSteps(items: items, state: state).frame(width: 760)).fittingSize }
        print(String(format: "[process-cost] open 1000 steps: first %d rows %.1fms, all %.1fms", AgentProcessSteps.page, first, all))
        XCTAssertLessThan(first, all)
    }
}
