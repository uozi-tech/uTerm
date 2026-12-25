import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 本机 Code 里点一下要多久：接近真实规模的历史（一千七百份、六十个项目），经 `agentd` 跑着几个会话和任务。
@MainActor
final class CodeTabClickCostTests: XCTestCase {
    private let agentd = FakeAgentd()
    private let suite = "CodeTabClickCostTests-\(UUID().uuidString)"
    private var window: NSWindow?

    override func tearDown() async throws {
        window?.contentView = nil
        window?.orderOut(nil)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func sessions(_ count: Int, projects: Int) -> [AgentHistoryFakeSource.Session] {
        (0..<count).map { index in
            let directory = "/srv/project-\(index % projects)"
            return .init(id: UUID().uuidString.lowercased(), projectID: ClaudeProjectPath.encode(directory), resumeDirectory: directory,
                         title: "会话 \(index)：检查登录接口与连接池的设置", modifiedAt: Date().addingTimeInterval(-Double(index) * 1800),
                         items: (0..<120).map { line in
                             AgentTranscriptItem(id: "\(index)-\(line)", kind: line % 4 == 0 ? .userText("看一下第 \(line) 项")
                                 : .assistantText("第 \(line) 条：`ListOrders` 按 `created_at` 排序，**没有索引**可用。\n\n- 先看执行计划\n- 再加索引\n"))
                         })
        }
    }

    private func open(_ count: Int) async throws -> (CodeTabModel, AgentHistoryModel, NSView) {
        let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: sessions(count, projects: min(count, 60))),
                                        preferredDirectory: "/srv/project-0", followsCurrentProject: false)
        await history.start()
        let code = CodeTabModel(hostName: "Mac", directory: "/srv/project-0") { _ in nil }
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { [agentd] in try agentd.connect() })
        code.chatHost = CodeTabChatHost(isAvailable: { true }, host: host, isOpenInProcess: { _ in false }, defaults: UserDefaults(suiteName: suite)!)
        agentd.states = (1...3).map { index in
            FakeAgentd.state("s\(index)", ["directory": "/srv/project-\(index)", "nativeSessionId": UUID().uuidString.lowercased(),
                                           "turn": ["turnId": "t\(index)", "prompt": "看一下", "status": index == 1 ? "running" : "completed",
                                                    "transcript": ["parts": [FakeAgentd.text("好", id: "a\(index)")]]]])
        } + (1...2).map { FakeAgentd.state("k\($0)", provider: "codex", ["task": FakeAgentd.task("k\($0)", session: "k\($0)", status: "running")]) }
        await code.connectChats()
        code.install(AgentHistoryConnection(history: history))
        for _ in 0..<300 where history.hasMore || history.isListing { try await Task.sleep(for: .milliseconds(10)) }
        let rect = NSRect(x: 0, y: 0, width: 1180, height: 780)
        let view = NSHostingView(rootView: CodeTabView(code: code, makeConnection: { AgentHistoryConnection(history: history) },
                                                       terminal: { _, _ in Color.black }))
        view.frame = rect
        window = ProbeWindow.make(contentRect: rect, contentView: view, placement: .transparentOnScreen, keepsDrawing: true)
        return (code, history, view)
    }

    private func editors(in view: NSView) -> [NSView] {
        let isEditor = (view as? NSTextView)?.isEditable == true || (view as? NSTextField)?.isEditable == true
        return (isEditor ? [view] : []) + view.subviews.flatMap(editors)
    }

    /// 换一份记录，下面的输入框接着用，不整个重建；没发的字跟着清掉。
    func testSwitchingRecordsKeepsTheComposer() async throws {
        let (_, history, view) = try await open(8)
        let files = Array(history.visibleFiles.prefix(3))
        // 侧栏的搜索框窄得多。
        func composer() -> NSView? { editors(in: view).first { $0.bounds.width > 400 } }
        func text() -> String? { (composer() as? NSTextView)?.string ?? (composer() as? NSTextField)?.stringValue }
        history.select(files[0])
        await waitFor("输入框") { composer() != nil }
        let first = try XCTUnwrap(composer())
        window?.makeFirstResponder(first)
        (window?.firstResponder as? NSTextView)?.insertText("没发的字", replacementRange: NSRange(location: 0, length: 0))
        await waitFor("打进去了") { text() == "没发的字" }
        for file in files.dropFirst() {
            history.select(file)
            await waitFor("换过去、清掉") { history.transcript?.file.path == file.path && text() == "" }
            XCTAssertTrue(composer() === first, "点一下列表不该重建输入框")
        }
    }

    /// 量主线程从「状态变了」到「这一帧提交」用了多久，和之后 400 毫秒里一共忙多久（按线程的 CPU 时间算：机器被别的程序占满时，
    /// 按钟表量到的停顿是调度的，不是界面的）。`TEST_RUNNER_CODE_CLICK_COST=1` 打开；跟别的构建比要用同一份机器状态。
    func testClickCost() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CODE_CLICK_COST"] == "1", "量耗时，默认不跑")
        let (code, history, _) = try await open(1700)
        let window = try XCTUnwrap(window)
        try await Task.sleep(for: .seconds(2))
        func measure(_ name: String, _ times: Int = 12, _ action: (Int) -> Void) async throws {
            var response: [Double] = [], busy: [Double] = [], wall: [Double] = []
            for round in 0..<times {
                let cpu = ProbeMetrics.threadCPUSeconds(), start = CFAbsoluteTimeGetCurrent()
                action(round)
                window.displayIfNeeded()
                CATransaction.flush()
                response.append((ProbeMetrics.threadCPUSeconds() - cpu) * 1000)
                wall.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
                try await Task.sleep(for: .milliseconds(400))
                busy.append((ProbeMetrics.threadCPUSeconds() - cpu) * 1000)
            }
            func p(_ values: [Double], _ q: Double) -> Double { ProbeMetrics.percentile(values, q) }
            print(String(format: "[code-click] %@ | 响应 CPU p50 %.1f p95 %.1f ms，钟表 p50 %.1f p95 %.1f ms | 一共忙 p50 %.1f ms",
                         name, p(response, 0.5), p(response, 0.95), p(wall, 0.5), p(wall, 0.95), p(busy, 0.5)))
        }
        // 有会话开始 / 停下干活、读到一份新的记录信息、列表重列，都要在主线程上重建一次列表。
        try await measure("重建列表") { history.hiddenSessionIDs = ["nobody-\($0)"] }
        let files = Array(history.visibleFiles.prefix(40))
        try await measure("点记录") { history.select(files[$0 + 1]) }
        try await measure("起始页↔记录") { round in
            if round % 2 == 0 { code.showNewSessionPage() } else { history.select(files[round]) }
        }
        try await measure("收起/展开侧栏") { _ in code.sidebarHidden.toggle() }
        code.sidebarHidden = false
        let chats = code.topLevelChats
        try await measure("点跑着的会话") { code.selectChat(chats[$0 % chats.count].id) }
        let text = String(repeating: "第一段：`ListOrders` 没有索引。\n\n", count: 60)
        var count = 0
        let stream = Task { @MainActor in
            while !Task.isCancelled {
                count += 1
                agentd.send("turn.updated", session: "s1", turn: "t1", data: ["parts": [FakeAgentd.text(text + String(repeating: "字", count: count), id: "a1")]])
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { stream.cancel() }
        code.selectChat(chats[1].id)
        try await measure("别的会话在出字，什么都不做", 6) { _ in }
        code.selectChat(chats[0].id)
        try await measure("看着的会话在出字，什么都不做", 6) { _ in }
    }
}
