import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 右侧面板的会话总览：怎么分组、什么算未读、已解决什么时候自动取消、出字时不重算、面板摆在哪。
@MainActor
final class AgentOverviewTests: XCTestCase {
    private static let shop = "/srv/shop"
    private let agentd = FakeAgentd()
    private var host: AgentdHost?
    private var defaults: UserDefaults!
    private var suite = ""
    private var window: NSWindow?

    override func setUp() async throws {
        suite = "AgentOverviewTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        window?.contentView = NSView()
        window?.orderOut(nil)
        defaults.removePersistentDomain(forName: suite)
    }

    private func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

    private func makeMarks(host: AgentHistoryPinHost = .local, now: Double = 0) -> AgentOverviewMarks {
        AgentOverviewMarks(host: host, defaults: defaults, now: { [self] in date(now) })
    }

    // MARK: 分组

    private func entry(_ id: String, _ kind: AgentSessionDigest.Kind = .idle, at seconds: Double? = nil, resolved: Bool = false) -> AgentOverviewEntry {
        AgentOverviewEntry(target: .record(id), key: id, title: id, tool: .claude, kind: kind, activity: seconds.map(date), isResolved: resolved)
    }

    private func shape(_ entries: [AgentOverviewEntry]) -> [String] {
        AgentOverviewListing.groups(entries).map { group in
            group.kind.rawValue + ":" + group.ids.map { if case .record(let id) = $0 { id } else { "?" } }.joined(separator: ",")
        }
    }

    func testGroupsByState() {
        XCTAssertEqual(shape([]), [], "空组不出")
        XCTAssertEqual(shape([entry("a", at: 1), entry("b", .running, at: 2), entry("c", .waiting, at: 1), entry("d", .failed, at: 3),
                              entry("e", at: 5), entry("f", at: 9, resolved: true), entry("g")]),
                       ["waiting:d,c", "running:b", "idle:e,a,g", "resolved:f"], "出错归「等你处理」；组里新的在前，没有时间的最后")
        XCTAssertEqual(shape([entry("a", at: 1), entry("b", at: 1)]), ["idle:a,b"], "同一刻的照原来的先后")
        XCTAssertEqual(shape([entry("a", .running, at: 1, resolved: true), entry("b", .waiting, at: 1, resolved: true), entry("c", .failed, at: 1, resolved: true)]),
                       ["waiting:b", "running:a", "resolved:c"], "在跑的、等人的标不成已解决")
    }

    // MARK: 未读、已解决

    func testUpgradingDoesNotTurnEverythingUnread() {
        let marks = makeMarks(now: 100)
        XCTAssertFalse(marks.isUnread("a", resultAt: date(50)), "升级之前的结果都算看过")
        XCTAssertFalse(marks.isUnread("a", resultAt: nil))
        XCTAssertTrue(marks.isUnread("a", resultAt: date(200)))
        marks.markSeen("a", resultAt: date(200))
        XCTAssertFalse(marks.isUnread("a", resultAt: date(200)))
        XCTAssertFalse(marks.isUnread("a", resultAt: date(200.4)), "同一次结果，两边读到的精度不同")
        XCTAssertTrue(marks.isUnread("a", resultAt: date(300)), "又有新的")

        let again = makeMarks(now: 1000)
        XCTAssertEqual(again.since, date(100), "起点只定一次")
        XCTAssertFalse(again.isUnread("a", resultAt: date(200)), "存下来了")
        XCTAssertTrue(makeMarks(host: .server(UUID())).isUnread("a", resultAt: date(200)), "按主机分开记")
    }

    func testResolvedIsUndoneByNewActivity() {
        let marks = makeMarks(now: 100)
        marks.setResolved("a", true, activity: date(50))
        XCTAssertTrue(marks.isResolved("a", activity: date(50)))
        XCTAssertTrue(marks.isResolved("a", activity: nil))
        XCTAssertFalse(marks.isResolved("a", activity: date(160)), "之后又有动静")
        marks.setResolved("a", true, activity: date(5000))
        XCTAssertTrue(marks.isResolved("a", activity: date(5000)), "主机的钟快")
        XCTAssertTrue(makeMarks().isResolved("a", activity: date(5000)))
        marks.setResolved("a", false, activity: nil)
        XCTAssertFalse(makeMarks().isResolved("a", activity: date(50)))
    }

    func testMarksAreBoundedAndKeepOtherHosts() {
        let other = AgentHistoryPinHost.server(UUID())
        makeMarks(host: other).setResolved("x", true, activity: nil)
        let marks = makeMarks()
        for index in 0...AgentOverviewMarks.limit { marks.markSeen("k\(index)", resultAt: date(Double(100 + index * 10))) }
        XCTAssertEqual(marks.marks.count, AgentOverviewMarks.limit)
        XCTAssertNil(marks.marks["k0"], "丢最久没动过的")
        XCTAssertTrue(makeMarks(host: other).isResolved("x", activity: nil))
    }

    // MARK: 行不乱跳

    func testRowsWaitWhileThePointerIsOverTheList() async throws {
        let model = AgentOverviewModel(delay: .milliseconds(30))
        let first = AgentOverviewListing.groups([entry("a", at: 1), entry("b", .running, at: 2)])
        let second = AgentOverviewListing.groups([entry("a", at: 1), entry("b", at: 3)])
        model.update(first, scope: "p")
        XCTAssertEqual(model.groups, first, "第一次、换了范围马上出")
        model.update(second, scope: "p")
        XCTAssertEqual(model.groups, first)
        model.update(first, scope: "p")
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(model.groups, first, "一闪而过的不挪")

        model.isHovering = true
        model.update(second, scope: "p")
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(model.groups, first, "鼠标停在上面不挪")
        model.isHovering = false
        XCTAssertEqual(model.groups, second)

        model.isHovering = true
        model.moveAtOnce {}
        model.update(first, scope: "p")
        XCTAssertEqual(model.groups, first, "自己标的马上挪")
        model.update(second, scope: "q")
        XCTAssertEqual(model.groups, second)
    }

    // MARK: 列哪些

    private func makeCode(_ sessions: [AgentHistoryFakeSource.Session] = [], states: [[String: Any]] = []) async -> CodeTabModel {
        let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: sessions), preferredDirectory: Self.shop, followsCurrentProject: false)
        history.overviewMarks = makeMarks(now: 0)
        await history.start()
        let code = CodeTabModel()
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { [agentd] in try agentd.connect() })
        self.host = host
        code.chatHost = CodeTabChatHost(isAvailable: { true }, host: host, use: { _ in .free }, defaults: defaults)
        code.install(AgentHistoryConnection(history: history))
        agentd.states = states
        await host.start()
        for _ in 0..<200 where history.hasMore && history.visibleFiles.count < 24 || history.isListing { try? await Task.sleep(for: .milliseconds(10)) }
        return code
    }

    private func record(_ id: String, in directory: String = shop, ago: Double = 60) -> AgentHistoryFakeSource.Session {
        .init(id: id, projectID: ClaudeProjectPath.encode(directory), resumeDirectory: directory, title: "会话 \(id)", modifiedAt: Date().addingTimeInterval(-ago))
    }

    private static let finished = "2027-06-01T03:01:42Z"
    private func done(_ text: String, prompt: String = "做") -> [String: Any] {
        ["turnId": "t", "prompt": prompt, "status": "completed", "startedAt": "2027-06-01T03:00:00Z", "finishedAt": Self.finished,
         "transcript": ["parts": [FakeAgentd.tool(["id": "w", "name": "Edit", "status": "completed", "fileChanges": [["path": "a.go"], ["path": "b.go"]]], id: "w"),
                                  FakeAgentd.text(text, id: "x")]]]
    }

    func testListsTheProjectAndWhatItDispatched() async throws {
        let code = await makeCode([record("a"), record("main-1", ago: 30), record("other", in: "/srv/web")], states: [
            FakeAgentd.state("s1", ["nativeSessionId": "main-1", "turn": done("## 改好了\n\n**两处**都改了")]),
            FakeAgentd.state("s2", provider: "codex", ["nativeSessionId": "t-1", "task": FakeAgentd.task("1", session: "s2", status: "running", ["branch": "agent/x"]),
                                                       "turn": ["turnId": "t2", "prompt": "查", "status": "running", "approvals": [
                                                           ["approvalId": "q", "request": ["kind": "approval", "params": ["tool": "Bash", "details": "git push"]]]]]]),
            FakeAgentd.state("s9", ["directory": "/srv/web", "turn": done("别的项目")]),
        ])
        let main = try XCTUnwrap(code.chats.first { $0.remoteID == "s1" }), task = try XCTUnwrap(code.chats.first { $0.remoteID == "s2" })
        code.selectChat(main.id)
        let scope = try XCTUnwrap(code.overviewScope(bots: nil))
        XCTAssertEqual(scope.id, "project:" + Self.shop)
        let entries = code.overviewEntries(in: scope)
        XCTAssertEqual(Set(entries.map(\.title)), ["会话 main-1", "任务 1", "会话 a"], "别的项目的不列，开着的会话不和它的记录重复")

        let shown = try XCTUnwrap(entries.first { $0.target == .chat(main.id) })
        XCTAssertTrue(shown.isUnread)
        XCTAssertNil(shown.parent)
        XCTAssertEqual(main.digest.progress, "改好了")
        XCTAssertEqual(main.digest.changedFiles, 2)
        let dispatched = try XCTUnwrap(entries.first { $0.target == .chat(task.id) })
        XCTAssertEqual(dispatched.parent, "会话 main-1")
        XCTAssertEqual(dispatched.kind, .waiting)
        XCTAssertFalse(dispatched.canResolve)
        XCTAssertEqual(task.digest.progress, "等审批：运行命令 git push")

        // 历史里的也归同一个项目。
        XCTAssertEqual(code.overviewScope(of: try XCTUnwrap(code.history?.files.first { $0.sessionID == "a" })).id, scope.id)

        // 标了已解决，它又开始跑就回来。
        let key = try XCTUnwrap(shown.key)
        code.overviewMarks?.setResolved(key, true, activity: shown.activity)
        func state() -> AgentOverviewGroup.Kind? { code.overviewEntries(in: scope).first { $0.target == .chat(main.id) }.map(AgentOverviewListing.kind) }
        XCTAssertEqual(state(), .resolved)
        agentd.send("turn.started", turn: "t5", data: ["prompt": "再改", "startedAt": "2027-06-02T03:00:00Z"])
        await waitFor("又在跑") { state() == .running }
        agentd.send("turn.finished", turn: "t5", data: ["status": "completed", "finishedAt": "2027-06-02T03:00:09Z", "transcript": ["parts": [FakeAgentd.text("好")]]])
        await waitFor("空闲，不再是已解决") { state() == .idle }
        agentd.send("turn.started", turn: "t6", data: ["prompt": "再来", "startedAt": "2027-06-02T04:00:00Z"])
        agentd.send("turn.finished", turn: "t6", data: ["status": "failed", "finishedAt": "2027-06-02T04:00:09Z", "error": ["code": "x", "message": "连不上"], "transcript": ["parts": []]])
        await waitFor("出错归等你处理") { state() == .waiting }
        XCTAssertEqual(main.digest.progress, "出错：连不上")
    }

    /// 看着 bot 派出的任务时，范围还是那个 bot。
    func testTasksOfABotStayWithTheBot() async throws {
        let bot = UUID()
        let code = await makeCode([record("a")], states: [
            FakeAgentd.state("b1", ["nativeSessionId": "bot-1", "tag": "uterm-bot:" + bot.uuidString]),
            FakeAgentd.state("s2", provider: "codex", ["task": FakeAgentd.task("1", session: "s2", status: "completed", parent: "b1", ["finishedAt": Self.finished])]),
            FakeAgentd.state("s3", provider: "codex", ["task": FakeAgentd.task("2", session: "s3", status: "failed", parent: "gone",
                                                                                 ["parentNativeSessionId": "bot-0", "error": "没装"])]),
        ])
        code.botSessionIDs = ["bot-0", "bot-1"]
        let known = [(id: bot, name: "发布助手", sessionIDs: Set(["bot-0", "bot-1"]))]
        let task = try XCTUnwrap(code.chats.first { $0.remoteID == "s2" })
        let scope = try XCTUnwrap(code.overviewScope(of: task, bots: known))
        XCTAssertEqual(scope.id, "bot:" + bot.uuidString)
        let entries = code.overviewEntries(in: scope)
        XCTAssertEqual(entries.map(\.title), ["任务 1", "任务 2"], "`agentd` 重启过的按会话 ID 认")
        XCTAssertEqual(entries.map(\.kind), [.idle, .failed])
        XCTAssertEqual(entries.map(\.parent), [nil, nil], "bot 里不用写是谁派的")
        XCTAssertEqual(code.overviewEntries(in: .project(.directory(Self.shop))).map(\.title), ["会话 a"], "bot 和它的任务不进项目")
    }

    /// 出字时列表不重算，进展至多每秒换一次。
    func testStreamingOnlyTouchesTheProgress() async throws {
        let code = await makeCode(states: [FakeAgentd.state("s1", ["turn": ["turnId": "t", "prompt": "做", "status": "running", "startedAt": "2027-06-01T03:00:00Z"]])])
        let chat = try XCTUnwrap(code.chats.first)
        let list = ChangeCounter { _ = code.overviewEntries(in: .project(.directory(Self.shop))) }, progress = ChangeCounter { _ = chat.digest.progress }
        for index in 0..<60 {
            agentd.send("turn.updated", turn: "t", data: ["parts": [FakeAgentd.tool(["id": "c", "name": "Bash", "status": "running", "command": "make \(index)"])]])
            try await Task.sleep(for: .milliseconds(20))
        }
        await waitFor("最后的样子也换上") { chat.digest.progress.contains("make 59") }
        print("OVERVIEW 60 次输出：列表重算 \(list.count) 次，进展换了 \(progress.count) 次")
        XCTAssertEqual(list.count, 0)
        XCTAssertLessThanOrEqual(progress.count, 5)
    }

    // MARK: 面板

    func testPanelNeverSqueezesTheConversation() {
        XCTAssertEqual(CodePanelLayout.placement(available: 1200, wanted: 330), .inline(330))
        XCTAssertEqual(CodePanelLayout.placement(available: 800, wanted: 520), .inline(419), "先压面板，对话留 380")
        XCTAssertEqual(CodePanelLayout.placement(available: 1200, wanted: 100), .inline(280))
        XCTAssertEqual(CodePanelLayout.placement(available: 660, wanted: 330), .overlay(330), "两边都放不下最小的：浮着")
        XCTAssertEqual(CodePanelLayout.placement(available: 460, wanted: 520), .overlay(420))
    }

    func testPanelRemembersWidthsAndTabs() {
        let panel = CodePanelModel(defaults: defaults), project = AgentOverviewScope.project(.directory("/srv/shop")), bot = AgentOverviewScope.bot(id: UUID(), name: "b", sessionIDs: [])
        XCTAssertFalse(panel.isShown)
        XCTAssertEqual(panel.width(of: .sessions), 330)
        panel.toggle()
        XCTAssertTrue(panel.isShown)
        panel.setWidth(700, of: .file)
        panel.saveWidth(of: .file)
        XCTAssertEqual(panel.stack(in: bot).items, [.process], "bot 先带着「过程」")
        XCTAssertEqual(panel.stack(in: project).items, [])
        panel.open(.process, in: bot)
        XCTAssertEqual(panel.current(in: bot), .process)
        XCTAssertEqual(panel.current(in: project), .sessions, "各归各的")
        panel.toggle()
        XCTAssertFalse(panel.isShown)
        panel.toggle()
        XCTAssertEqual(panel.current(in: bot), .process, "收起再打开还是那个标签")

        let next = CodePanelModel(defaults: defaults)
        XCTAssertTrue(next.isShown)
        XCTAssertEqual(next.width(of: .file), 700)
        XCTAssertEqual(next.width(of: .sessions), 330, "各记各的")
        next.setCompact(true)
        XCTAssertFalse(next.isShown, "窗口窄了不自己盖上来")
        next.toggle()
        XCTAssertTrue(next.isShown)
        next.close()
        XCTAssertTrue(CodePanelModel(defaults: defaults).isShown, "浮层的开关不改记住的")
    }

    /// 窄窗口：面板浮在对话上面，对话一点不动；点得到的是面板，Esc 收起。
    func testOverlayCoversTheConversationWithoutMovingIt() async throws {
        let code = await makeCode([record("a")], states: [FakeAgentd.state("s1", ["nativeSessionId": "main-1", "turn": done("好")])])
        code.selectChat(try XCTUnwrap(code.chats.first).id)
        let view = NSHostingView(rootView: BotBrowser(code: code, bots: try ConsoleCatalogFixture(empty: true).bots, makeConnection: { AgentHistoryConnection(history: code.history!) }).frame(width: 820, height: 700))
        view.frame = NSRect(x: 0, y: 0, width: 820, height: 700)
        window = ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .transparentOnScreen)
        ProbeWindow.isolateHostWindows(keeping: [window!])
        func settle() async throws {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
        }
        try await settle()
        let document = try XCTUnwrap(view.metalDocuments().first)
        let before = document.convert(document.bounds, to: nil), point = NSPoint(x: before.maxX - 60, y: before.midY)
        XCTAssertTrue(view.hitTest(point)?.isDescendant(of: document) == true)
        XCTAssertTrue(code.panel.isCompact)
        code.panel.toggle()
        try await settle()
        XCTAssertTrue(code.panel.isShown)
        XCTAssertEqual(document.convert(document.bounds, to: nil), before, "对话、输入框不挤")
        XCTAssertFalse(view.hitTest(point)?.isDescendant(of: document) == true, "面板盖在对话上面")

        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window!.windowNumber, context: nil,
                                                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(view.performKeyEquivalent(with: escape))
        await waitFor("Esc 收起") { !code.panel.isShown }
    }

    /// 读到的东西变了几次。
    @MainActor private final class ChangeCounter {
        private(set) var count = 0
        private let read: () -> Void

        init(_ read: @escaping () -> Void) {
            self.read = read
            watch()
        }

        private func watch() {
            withObservationTracking(read) { [weak self] in
                Task { @MainActor in
                    self?.count += 1
                    self?.watch()
                }
            }
        }
    }

    // MARK: 性能

    /// 400 条历史：算一次总览、切换会话。毫秒只打印（Debug 是 `-Onone`），断言只拦面板让切换明显变慢。
    func testFourHundredSessions() async throws {
        let sessions = (0..<400).map { index -> AgentHistoryFakeSource.Session in
            let directory = index % 4 == 0 ? "/srv/web" : Self.shop, ago = 60 + Double(index) * 600
            return record("r\(index)", in: directory, ago: ago)
        }
        let running: [[String: Any]] = (0..<8).map { index -> [String: Any] in
            let more: [String: Any] = ["nativeSessionId": "r\(index * 4 + 1)", "turn": done("好 \(index)")]
            return FakeAgentd.state("s\(index)", more)
        }
        let code = await makeCode(sessions, states: running)
        let history = try XCTUnwrap(code.history)
        history.readMetadata(of: history.files)
        await waitFor("400 条都读到", within: 30) { history.metadata.count == 400 }
        let scope = AgentOverviewScope.project(.directory(Self.shop))
        func milliseconds(_ body: () -> Void) -> Double {
            let start = CACurrentMediaTime()
            body()
            return (CACurrentMediaTime() - start) * 1000
        }
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        var listings: [Double] = []
        for _ in 0..<20 { listings.append(milliseconds { _ = AgentOverviewListing.groups(code.overviewEntries(in: scope)) }) }
        let listing = median(listings)
        XCTAssertEqual(code.overviewEntries(in: scope).count, 300)

        let view = NSHostingView(rootView: BotBrowser(code: code, bots: try ConsoleCatalogFixture(empty: true).bots, makeConnection: { AgentHistoryConnection(history: code.history!) }).frame(width: 1240, height: 800))
        view.frame = NSRect(x: 0, y: 0, width: 1240, height: 800)
        window = ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .transparentOnScreen)
        ProbeWindow.isolateHostWindows(keeping: [window!])
        view.layoutSubtreeIfNeeded()
        func switching() async throws -> Double {
            var costs: [Double] = []
            for index in 0..<24 {
                let chat = code.chats[index % 8]
                costs.append(milliseconds {
                    code.selectChat(chat.id)
                    view.layoutSubtreeIfNeeded()
                })
                try await Task.sleep(for: .milliseconds(30))
            }
            return median(Array(costs.dropFirst(8)))
        }
        let closed = try await switching()
        code.panel.show()
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let open = try await switching()
        code.panel.overview.collapsed = Set(AgentOverviewGroup.Kind.allCases)
        try await Task.sleep(for: .milliseconds(200))
        print(String(format: "OVERVIEW 都折起来 %.2f ms", try await switching()))
        window?.setContentSize(NSSize(width: 900, height: 800))
        view.frame.size.width = 900
        code.panel.close()
        try await Task.sleep(for: .milliseconds(200))
        print(String(format: "OVERVIEW 窄、面板关 %.2f ms", try await switching()))
        print(String(format: "OVERVIEW 400 条：算一次 %.2f ms；切换会话 面板关 %.2f ms，面板开 %.2f ms", listing, closed, open))
        XCTAssertLessThan(open, closed + 40)
    }
}
