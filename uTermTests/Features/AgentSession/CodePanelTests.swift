import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 右侧面板的标签页：在旁边打开任务、子代理，中间不动；记得住、恢复得了；没显示的不画。
@MainActor
final class CodePanelTests: XCTestCase {
    private static let shop = "/srv/shop"
    private static let scope = AgentOverviewScope.project(.directory(shop))
    private let agentd = FakeAgentd()
    private var defaults: UserDefaults!
    private var suite = ""
    private var window: NSWindow?

    override func setUp() async throws {
        suite = "CodePanelTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        window?.contentView = NSView()
        window?.orderOut(nil)
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeCode(states: [[String: Any]]) async -> CodeTabModel {
        let source = AgentHistoryFakeSource(tool: .claude, sessions: [
            .init(id: "main-1", projectID: ClaudeProjectPath.encode(Self.shop), resumeDirectory: Self.shop, title: "主会话", modifiedAt: Date()),
            .init(id: "old", projectID: ClaudeProjectPath.encode(Self.shop), resumeDirectory: Self.shop, title: "旧的", modifiedAt: Date().addingTimeInterval(-900)),
        ])
        let history = AgentHistoryModel(source: source, preferredDirectory: Self.shop, followsCurrentProject: false)
        await history.start()
        let code = CodeTabModel()
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { [agentd] in try agentd.connect() })
        code.chatHost = CodeTabChatHost(isAvailable: { true }, host: host, use: { _ in .free }, defaults: defaults)
        code.install(AgentHistoryConnection(history: history))
        agentd.states = states
        await host.start()
        for _ in 0..<200 where history.isListing || history.phase != AgentHistoryModel.Phase.ready { try? await Task.sleep(for: .milliseconds(10)) }
        return code
    }

    private static func lines(_ name: String, count: Int = 80) -> String { (0..<count).map { "\(name) 第 \($0) 行，说一点改了什么。" }.joined(separator: "\n\n") }

    private static var main: [String: Any] {
        FakeAgentd.state("s1", ["nativeSessionId": "main-1", "turn": ["turnId": "t", "prompt": "分头做", "status": "completed", "startedAt": "2027-06-01T03:00:00Z",
                                                                     "transcript": ["parts": [FakeAgentd.text(lines("主会话"), id: "x")]]]])
    }

    private static func task(_ index: Int, approval: Bool = false) -> [String: Any] {
        var turn: [String: Any] = ["turnId": "k\(index)", "prompt": "查 \(index)", "status": "running", "startedAt": "2027-06-01T03:00:00Z",
                                   "transcript": ["parts": [FakeAgentd.text(lines("任务 \(index)"), id: "p\(index)")]]]
        if approval { turn["approvals"] = [["approvalId": "q", "request": ["kind": "approval", "params": ["tool": "Bash", "details": "git push"]]]] }
        return FakeAgentd.state("w\(index)", provider: "codex", ["task": FakeAgentd.task("\(index)", session: "w\(index)", status: "running"), "turn": turn])
    }

    // MARK: 标签

    func testTabs() {
        var stack = CodePanelStack()
        let a = CodePanelItem.file("/a"), b = CodePanelItem.file("/b"), c = CodePanelItem.file("/c")
        XCTAssertEqual(stack.current, .sessions)
        for item in [a, b, c, a] { stack.open(item) }
        XCTAssertEqual(stack.items, [a, b, c], "再点同一个切过去，不重复开")
        XCTAssertEqual(stack.current, a)
        stack.move(a.id, to: c.id)
        XCTAssertEqual(stack.items, [b, c, a])
        stack.shift(a.id, by: 1)
        stack.shift(a.id, by: -1)
        XCTAssertEqual(stack.items, [b, a, c])
        stack.close(a.id)
        XCTAssertEqual(stack.current, c, "关掉正在看的：看右边那个")
        stack.close(c.id)
        XCTAssertEqual(stack.current, b)
        stack.close(CodePanelItem.sessions.id)
        XCTAssertEqual(stack.all, [.sessions, b], "「会话」关不掉")
        stack.step(1)
        XCTAssertEqual(stack.current, .sessions, "到头绕回去")
        stack.step(-1)
        XCTAssertEqual(stack.current, b)
        for index in 0..<CodePanelStack.limit { stack.open(.file("/\(index)")) }
        XCTAssertEqual(stack.overflow, [b], "太多了先关最早的")
    }

    /// 每个项目、bot 各记各的；重开还在；没有会话 ID 的新会话不存。
    func testTabsAreRememberedPerProject() {
        let bot = AgentOverviewScope.bot(id: UUID(), name: "b", sessionIDs: [])
        let panel = CodePanelModel(defaults: defaults)
        panel.open(.file("/srv/shop/a.md"), in: Self.scope)
        panel.open(CodePanelItem(kind: .chat, ref: "task:1", name: "查日志"), in: Self.scope)
        panel.select(CodePanelItem(kind: .chat, ref: "chat:" + UUID().uuidString, name: "新会话"), in: Self.scope)
        panel.close(CodePanelItem.process.id, in: bot)

        let next = CodePanelModel(defaults: defaults)
        XCTAssertEqual(next.stack(in: Self.scope).items.map(\.name), ["a.md", "查日志"])
        XCTAssertEqual(next.current(in: Self.scope), .sessions, "看着的那个没存下来：回到「会话」")
        XCTAssertEqual(next.stack(in: bot).items, [], "关掉的「过程」不自己回来")
        XCTAssertEqual(CodePanelModel(defaults: defaults, place: "ssh:1").stack(in: Self.scope).items, [], "另一台机器上的同名目录不是一个项目")
        // 两扇窗口：后存的不抹掉先存的。
        next.open(.file("/x"), in: .project(.directory("/srv/web")))
        panel.open(.file("/srv/shop/b.md"), in: Self.scope)
        XCTAssertEqual(CodePanelModel(defaults: defaults).stack(in: .project(.directory("/srv/web"))).items.map(\.ref), ["/x"])
    }

    // MARK: 在右侧打开

    func testTasksOpenBesideTheMainSession() async throws {
        let code = await makeCode(states: [Self.main, Self.task(1, approval: true)])
        let main = try XCTUnwrap(code.chats.first { $0.task == nil }), task = try XCTUnwrap(code.chats.first { $0.task != nil })
        code.selectChat(main.id)
        main.draft = "写到一半"
        // 过程里、任务条里点它。
        let run = try XCTUnwrap(main.backgroundRuns.first)
        code.runActions(for: main, control: nil).record(run)?()
        XCTAssertEqual(code.detail, .chat(main.id), "中间不动")
        XCTAssertEqual(main.draft, "写到一半")
        let item = try XCTUnwrap(code.shownPanelItem)
        XCTAssertEqual(item.ref, "task:1")
        XCTAssertTrue(code.chat(forPanel: item.ref) === task, "和中间打开的是同一个会话：草稿、审批是一份")
        XCTAssertEqual(code.waitingCount(item), 1)
        // 总览里、左侧栏里点它，都是同一个标签。
        code.openBeside(AgentOverviewEntry.Target.chat(task.id))
        code.showTask(task)
        XCTAssertEqual(code.panel.stack(in: Self.scope).items.count, 1)
        XCTAssertTrue(code.isShownBeside(task))

        // 两边各点一次批准：只交一次。
        task.answer("q", allow: true)
        task.answer("q", allow: true)
        await waitFor("交过去") { self.agentd.methods.contains("approval.respond") }
        XCTAssertEqual(agentd.methods.filter { $0 == "approval.respond" }.count, 1)
        XCTAssertEqual(code.waitingCount(item), 0)
        // 两边各按一次发送：第一下清空了，第二下没字可发。
        task.draft = "顺便看看索引"
        task.sendDraft()
        task.sendDraft()
        await waitFor("发过去") { self.agentd.methods.contains("turn.send") }
        XCTAssertEqual(agentd.methods.filter { $0 == "turn.send" }.count, 1)

        code.openInCenter(item)
        XCTAssertEqual(code.detail, .chat(task.id))
        XCTAssertEqual(code.panelScope?.id, Self.scope.id, "换到中间，右边还是这个项目的标签")
        code.showTask(task)
        XCTAssertEqual(code.detail, .chat(main.id), "从左侧栏点：中间切回派它的会话")
        XCTAssertEqual(code.shownPanelItem?.ref, "task:1")
    }

    /// 别的主会话：点是换中间，也能在右侧打开；没跑着的看它的记录。
    func testRecordsOpenBesideToo() async throws {
        let code = await makeCode(states: [Self.main])
        code.selectChat(try XCTUnwrap(code.chats.first).id)
        let old = try XCTUnwrap(code.history?.files.first { $0.sessionID == "old" })
        code.openBeside(.record(old.path))
        let item = try XCTUnwrap(code.shownPanelItem)
        XCTAssertEqual(item.ref, "claude:old")
        XCTAssertNil(code.chat(forPanel: item.ref))
        XCTAssertEqual(code.record(forPanel: item.ref)?.path, old.path)
        XCTAssertEqual(code.panelTitle(item), "旧的")
        XCTAssertFalse(code.isGone(item))
        // 在记录下面接着说一句：开在右侧，中间不动。
        let main = code.detail
        let sent = await code.continueRecord(old, prompt: "接着", options: .init())
        XCTAssertTrue(sent)
        XCTAssertEqual(code.detail, main)
        XCTAssertNotNil(code.chat(forPanel: try XCTUnwrap(code.shownPanelItem).ref))
        code.endChat(try XCTUnwrap(code.chats.last).id)
        // 主会话在 `agentd` 里没了，还有记录：标签还在，换成看记录。
        code.openBeside(try XCTUnwrap(code.chats.first))
        agentd.send("session.closed", session: "s1")
        await waitFor("没了") { code.chats.isEmpty }
        code.prunePanel(in: Self.scope)
        XCTAssertEqual(code.panel.stack(in: Self.scope).items.map(\.ref), ["claude:old", "claude:main-1"])
    }

    /// 重开 App：还在的接上，没有了的安静去掉；还没连上时不急着去。
    func testGoneTabsAreDroppedOnceEverythingIsKnown() async throws {
        let panel = CodePanelModel(defaults: defaults)
        for ref in ["task:1", "task:gone", "claude:old", "claude:gone"] { panel.select(CodePanelItem(kind: .chat, ref: ref, name: ref), in: Self.scope) }
        panel.select(CodePanelItem(kind: .agent, ref: "g", session: "task:gone", name: "子代理"), in: Self.scope)
        let code = await makeCode(states: [Self.main, Self.task(1)])
        code.selectChat(try XCTUnwrap(code.chats.first).id)
        XCTAssertEqual(code.panel.stack(in: Self.scope).items.count, 5)
        XCTAssertEqual(code.panelTitle(CodePanelItem(kind: .chat, ref: "task:gone", name: "旧名字")), "旧名字")
        let ready = CodeTabModel()
        // 不给就读这台 Mac 上真 App 的设置：用户开着面板时会对不上。
        let other = try XCTUnwrap(UserDefaults(suiteName: suite + "-ready"))
        defer { other.removePersistentDomain(forName: suite + "-ready") }
        ready.chatHost = CodeTabChatHost(isAvailable: { false }, host: AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { throw AgentdWire.Failure.notReady }),
                                         use: { _ in .free }, defaults: other)
        ready.prunePanel(in: Self.scope)
        XCTAssertEqual(ready.panel.isShown, false)
        code.prunePanel(in: Self.scope)
        XCTAssertEqual(code.panel.stack(in: Self.scope).items.map(\.ref), ["task:1", "claude:old"])
    }

    /// 没有完整记录的（后台命令、Codex 的子代理）：只有已有的状态和输出；没有了就是没有了。
    func testCommandsShowWhatIsKnown() async throws {
        let code = await makeCode(states: [Self.main])
        let main = try XCTUnwrap(code.chats.first)
        code.selectChat(main.id)
        agentd.send("background.updated", data: ["tasks": [["id": "b", "kind": "command", "status": "running", "description": "跑测试"]]])
        await waitFor("在跑") { main.backgroundRuns.count == 1 }
        code.openBeside(main.backgroundRuns[0], of: main)
        let item = try XCTUnwrap(code.shownPanelItem)
        XCTAssertEqual(item.kind, .agent)
        XCTAssertEqual(code.panelTitle(item), "跑测试")
        agentd.send("background.updated", data: ["tasks": [["id": "b", "kind": "command", "status": "completed", "description": "跑测试", "summary": "exit code 0"]]])
        await waitFor("做完") { main.anyRun("b")?.summary == "exit code 0" }
        XCTAssertFalse(code.isGone(item), "做完了还看得到结果")
    }

    /// ⌘W：焦点在面板里只关标签；「会话」关不掉，也不关窗口。
    func testCloseShortcutClosesOnlyTheTab() async throws {
        let window = TerminalWindowModel(local: LocalShellWindowModel(fileProvider: { MockSFTP() }, startShell: { _ in }), role: .bots)
        defer { window.dispose(registry: nil, windowID: nil) }
        let code = try XCTUnwrap(window.openBots())
        code.chatHost = CodeTabChatHost(isAvailable: { true }, host: AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { [agentd] in try agentd.connect() }),
                                        use: { _ in .free }, defaults: defaults)
        let chat = try XCTUnwrap(code.startChat(tool: .claude, in: Self.shop)), scope = try XCTUnwrap(code.panelScope)
        code.openBeside(chat)
        var closes = 0
        code.panel.isFocused = { true }
        window.handleBotCloseShortcut(window: nil) { closes += 1 }
        XCTAssertEqual(code.panel.stack(in: scope).items, [])
        window.handleBotCloseShortcut(window: nil) { closes += 1 }
        XCTAssertEqual(closes, 0)
        code.panel.isFocused = { false }
        window.handleBotCloseShortcut(window: nil) { closes += 1 }
        XCTAssertEqual(closes, 1, "焦点不在面板里：照旧关窗口")
    }

    // MARK: 画出来

    private func show(_ code: CodeTabModel, width: CGFloat = 1500) -> NSHostingView<some View> {
        let view = NSHostingView(rootView: BotBrowser(code: code, bots: try! ConsoleCatalogFixture(empty: true).bots, makeConnection: { AgentHistoryConnection(history: code.history!) }).frame(width: width, height: 800))
        view.frame = NSRect(x: 0, y: 0, width: width, height: 800)
        window = ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .transparentOnScreen)
        ProbeWindow.isolateHostWindows(keeping: [window!])
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func settle(_ view: NSView) async throws {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
    }

    /// 右边开、切、关标签，中间那份读到哪还在哪；切走的标签不画，切回来在原处。
    func testTheMiddleStaysPutAndTabsKeepTheirPlace() async throws {
        let code = await makeCode(states: [Self.main, Self.task(1), Self.task(2)])
        let main = try XCTUnwrap(code.chats.first { $0.task == nil }), tasks = code.chats.filter { $0.task != nil }
        code.selectChat(main.id)
        code.openBeside(tasks[0])
        let view = show(code)
        try await settle(view)
        XCTAssertEqual(view.metalDocuments().count, 2)
        func document(left: Bool) throws -> AgentTranscriptMetalView {
            try XCTUnwrap(view.metalDocuments().compactMap { $0 as? AgentTranscriptMetalView }.sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }[left ? 0 : 1])
        }
        let middle = try document(left: true)
        // 同用户往上翻：不再跟着末尾。
        middle.scroll(to: 600)
        middle.onUserScroll?(false)
        let frame = middle.convert(middle.bounds, to: nil), beside = try document(left: false)
        beside.scroll(to: 900)
        beside.onUserScroll?(false)
        try await settle(view)
        code.openBeside(tasks[1])
        try await settle(view)
        XCTAssertEqual(view.metalDocuments().count, 2, "没显示的标签不画")
        XCTAssertTrue(try document(left: true) === middle, "中间没重建")
        XCTAssertEqual(middle.scrollOffsetForTesting, 600, accuracy: 1)
        XCTAssertEqual(middle.convert(middle.bounds, to: nil), frame)
        code.openBeside(tasks[0])
        try await settle(view)
        XCTAssertEqual(try document(left: false).scrollOffsetForTesting, 900, accuracy: 2, "切回来在原处")
        code.panel.select(.sessions, in: Self.scope)
        try await settle(view)
        XCTAssertEqual(view.metalDocuments().count, 1)
        XCTAssertEqual(middle.scrollOffsetForTesting, 600, accuracy: 1)
    }

    /// 开 10 个标签和开 1 个：切换、出字的开销。毫秒只打印（Debug 是 `-Onone`），断言只拦明显变慢。
    func testTenTabsCostNoMoreThanOne() async throws {
        let code = await makeCode(states: [Self.main] + (0..<10).map { Self.task($0) })
        let main = try XCTUnwrap(code.chats.first { $0.task == nil }), tasks = code.chats.filter { $0.task != nil }
        code.selectChat(main.id)
        code.openBeside(tasks[0])
        let view = show(code)
        try await settle(view)
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        /// 中间那个会话出字（标签都没在看它），主线程忙多久。
        func streaming(_ turn: String) async throws -> Double {
            agentd.send("turn.started", session: "s1", turn: turn, data: ["prompt": "接着", "startedAt": "2027-06-01T04:00:00Z"])
            var costs: [Double] = []
            for index in 0..<40 {
                let before = ProbeMetrics.threadCPUSeconds()
                // 每个任务也都在出字。
                for (at, task) in tasks.enumerated() {
                    agentd.send("turn.updated", session: task.remoteID!, turn: "k\(at)", data: ["parts": [FakeAgentd.text(Self.lines("任务 \(at)") + " \(index)", id: "p\(at)")]])
                }
                agentd.send("turn.updated", session: "s1", turn: turn, data: ["parts": [FakeAgentd.text(Self.lines("出字", count: index + 1), id: "y")]])
                try await Task.sleep(for: .milliseconds(30))
                view.layoutSubtreeIfNeeded()
                costs.append((ProbeMetrics.threadCPUSeconds() - before) * 1000)
            }
            agentd.send("turn.finished", session: "s1", turn: turn, data: ["status": "completed", "transcript": ["parts": [FakeAgentd.text("好", id: "y")]]])
            try await settle(view)
            return median(Array(costs.dropFirst(5)))
        }
        func switching(_ ids: [AgentdSession?]) async throws -> Double {
            var costs: [Double] = []
            for index in 0..<24 {
                let next = ids[index % ids.count], start = CACurrentMediaTime()
                if let next { code.openBeside(next) } else { code.panel.select(.sessions, in: Self.scope) }
                view.layoutSubtreeIfNeeded()
                costs.append((CACurrentMediaTime() - start) * 1000)
                try await Task.sleep(for: .milliseconds(30))
            }
            return median(Array(costs.dropFirst(6)))
        }
        let oneSwitch = try await switching([nil, tasks[0]]), oneStream = try await streaming("a1")
        for task in tasks { code.openBeside(task) }
        code.openBeside(tasks[0])
        try await settle(view)
        XCTAssertEqual(code.panel.stack(in: Self.scope).items.count, 10)
        XCTAssertEqual(view.metalDocuments().count, 2, "只画选中的那一个")
        let tenSwitch = try await switching([nil, tasks[0]]), tenStream = try await streaming("a2"), around = try await switching(tasks)
        print(String(format: "PANEL 切换：1 个标签 %.1f ms，10 个 %.1f ms（轮着看 %.1f ms）；出字主线程每批：1 个 %.1f ms，10 个 %.1f ms", oneSwitch, tenSwitch, around, oneStream, tenStream))
        XCTAssertLessThan(tenSwitch, oneSwitch * 1.5 + 10)
        XCTAssertLessThan(tenStream, oneStream * 1.3 + 5)
    }
}
