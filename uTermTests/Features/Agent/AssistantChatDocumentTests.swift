import AgentKit
import AppKit
import SwiftData
import SwiftUI
import XCTest
@testable import uTerm

/// 工作区侧栏的 Agent（`AssistantView`）整段对话画成一个 Metal 文档（`AgentTranscriptMetalMessages` + `AgentChatFeed`）：
/// 几条消息的字一起选、一起拷；流式时停在底上就跟着、往上翻着不被拽回、亮「有新消息」；待确认的命令卡是嵌在文档里的
/// 真卡片（运行、跳过、⌘↵），结束了的命令变成文档里能展开的一行；点你说的话就地编辑、重发；读屏各项；短对话靠上排。
@MainActor
final class AssistantChatDocumentTests: XCTestCase {
    override func setUp() async throws {
        AccessibilityTreeForTests.enable(for: self)
    }

    private var windows: [NSWindow] = []

    private func closeAllWindows() {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows.removeAll()
    }

    private static let size = NSSize(width: 430, height: 680)

    /// 工作区侧栏的 Agent（`AssistantView`）或终端窗口的 Agent 模式（`TerminalAgentView`）：同一份 `AgentChatFeed`。
    private enum Surface { case sidebar, terminal }

    private struct Fixture {
        let host: NSHostingView<AnyView>
        let window: NSWindow
        let model: AssistantModel
        let feed: AgentChatFeed
        let container: ModelContainer
        let executor: MockCommandExecutor
    }

    private func makeFixture(client: any LLMClient = MockLLMClient(deltas: []), history: [(String, String)] = [],
                             toolCalls: [Int: [ToolCallState]] = [:],
                             placement: ProbeWindow.Placement = .offScreen, surface: Surface = .sidebar) throws -> Fixture {
        let container = try ModelContainer(
            for: ChatSession.self, ChatMessageRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let provider = AIProvider(name: "Probe", kind: .anthropic, baseURL: ProviderPreset.anthropicBaseURL,
                                  model: "probe-model")
        let model = AssistantModel(client: client, provider: provider, apiKey: "sk-probe")
        let executor = MockCommandExecutor()
        model.executor = executor
        model.attach(context: context)
        if !history.isEmpty {
            let session = ChatSession(title: "probe")
            context.insert(session)
            var records: [ChatMessageRecord] = []
            for (index, (role, text)) in history.enumerated() {
                let record = ChatMessageRecord(roleRaw: role, text: text,
                                               toolCallsJSON: ChatMessageRecord.encode(toolCalls[index] ?? []),
                                               orderIndex: index)
                record.session = session
                context.insert(record)
                records.append(record)
            }
            session.messages = records
            model.load(session)
        }
        let feed = AgentChatFeed(model: model)
        let content: AnyView
        switch surface {
        case .sidebar:
            content = AnyView(AssistantView(serverContext: "probe", serverName: "node-probe", model: model,
                                            activeProviderIDString: .constant(provider.id.uuidString), chatFeed: feed))
        case .terminal:
            content = AnyView(TerminalAgentView(model: model, host: "node-probe", serverContext: "probe",
                                                safety: .constant(.confirm),
                                                activeProviderIDString: .constant(provider.id.uuidString),
                                                onOpenSettings: {}, chatFeed: feed))
        }
        let root = AnyView(content
            .modelContainer(container)
            .frame(width: Self.size.width, height: Self.size.height))
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: Self.size)
        let window = ProbeWindow.make(contentRect: host.frame, styleMask: [.titled], contentView: host, key: true,
                                      placement: placement)
        windows.append(window)
        ProbeWindow.isolateHostWindows(keeping: windows)
        window.appearance = NSAppearance(named: .aqua)
        host.layoutSubtreeIfNeeded()
        // 测试宿主和正式版共用设置：审批档位按「每条都要确认」，不读用户的。
        model.approvalMode = .confirm
        return Fixture(host: host, window: window, model: model, feed: feed, container: container, executor: executor)
    }

    private func documentView(_ fixture: Fixture) async throws -> MarkdownDocumentView {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            fixture.host.layoutSubtreeIfNeeded()
            if let view = fixture.host.metalDocuments().first, view.hasDocument { return view }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(fixture.host.metalDocuments().first, "对话不是 Metal 文档")
    }

    private func wheel(_ delta: Int) -> NSEvent {
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0, wheel3: 0)!
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta))
        return NSEvent(cgEvent: cg)!
    }

    private static func longAnswer(_ index: Int) -> String {
        (0..<5).map { "第 \(index) 条回答的第 \($0) 段：先看负载，再看日志与磁盘，写长一些占高度。" }.joined(separator: "\n\n")
    }

    /// 关掉 Agent 之后整份对话放掉（2026-12-19：`slotContent` 的闭包抓着 feed 自己，关一次漏一份）。
    func testClosingReleasesTheFeedAndTheModel() async throws {
        for surface in [Surface.sidebar, .terminal] {
            weak var feed: AgentChatFeed?
            weak var model: AssistantModel?
            do {
                let fixture = try makeFixture(history: [("user", "问题"), ("assistant", "回答。")], surface: surface)
                _ = try await documentView(fixture)
                feed = fixture.feed
                model = fixture.model
                fixture.model.dispose()
                fixture.host.rootView = AnyView(EmptyView())
            }
            closeAllWindows()
            await waitUntil { feed == nil && model == nil }
            XCTAssertNil(feed, "\(surface)：视图拆掉了，聊天的数据源还在")
            XCTAssertNil(model, "\(surface)：视图拆掉了，整份对话还在")
        }
    }

    // MARK: AX

    private func axLabel(_ element: Any) -> String {
        ((element as AnyObject).accessibilityLabel?() as String?) ?? ""
    }

    private func axRole(_ element: Any) -> String {
        ((element as AnyObject).accessibilityRole?()?.rawValue) ?? ""
    }

    private func axElements(in root: Any, where match: (Any) -> Bool) -> [Any] {
        var out: [Any] = []
        var visited = 0
        func walk(_ node: Any) {
            guard visited < 5000 else { return }
            visited += 1
            if match(node) { out.append(node) }
            for child in ((node as AnyObject).accessibilityChildren?() as [Any]?) ?? [] { walk(child) }
        }
        walk(root)
        return out
    }

    private func button(in root: Any, labelPrefix: String) -> Any? {
        axElements(in: root) { axRole($0) == NSAccessibility.Role.button.rawValue && axLabel($0).hasPrefix(labelPrefix) }.first
    }

    // MARK: 用例

    /// 从第一条回答拖到第二条回答：拷出来的是两条消息的字（中间你说的话也在），不带说话人那一行、不带源码标记。
    func testSelectsAndCopiesAcrossMessages() async throws {
        defer { closeAllWindows() }
        let fixture = try makeFixture(history: [("user", "第一个问题"), ("assistant", "第一条回答 Alpha。"),
                                                ("user", "第二个问题"), ("assistant", "第二条回答 Omega。")])
        let view = try await documentView(fixture)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("uterm-assistant-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.pasteboard = pasteboard
        await waitUntil { view.pageRectForTesting(ofText: "Omega") != nil }
        let first = try XCTUnwrap(view.pageRectForTesting(ofText: "第一条回答"))
        let second = try XCTUnwrap(view.pageRectForTesting(ofText: "Omega"))
        let page = try XCTUnwrap(view.firstScrollView()?.documentView)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: page.convert(point, to: nil), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        page.mouseDown(with: event(.leftMouseDown, NSPoint(x: first.minX + 1, y: first.midY)))
        page.mouseDragged(with: event(.leftMouseDragged, NSPoint(x: second.midX, y: second.midY)))
        page.mouseDragged(with: event(.leftMouseDragged, NSPoint(x: second.maxX - 1, y: second.midY)))
        page.mouseUp(with: event(.leftMouseUp, NSPoint(x: second.maxX - 1, y: second.midY)))
        view.copy(nil)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string), "拖选没选上字")
        XCTAssertTrue(copied.contains("第一条回答 Alpha。"), copied)
        XCTAssertTrue(copied.contains("第二个问题"), copied)
        XCTAssertTrue(copied.contains("Omega"), copied)
        XCTAssertFalse(copied.contains("Agent"), "说话人那一行不该拷出来：\(copied)")
        XCTAssertFalse(copied.contains("uterm-"), copied)
    }

    /// 停在底上：流式多出来的字跟着到底。往上翻了：不动、亮「有新消息」；点它（或自己滚回底）跟着走、提示消掉。
    /// 发出一条：滚到底。
    func testStreamingFollowsTailAndNewMessagesPill() async throws {
        defer { closeAllWindows() }
        let client = ManualStreamClient()
        var history: [(String, String)] = []
        for index in 0..<8 { history += [("user", "第 \(index) 个问题"), ("assistant", Self.longAnswer(index))] }
        // 合成的滚轮要窗口在屏上才推得动（同会话记录的周边用例）。
        let fixture = try makeFixture(client: client, history: history, placement: .transparentOnScreen)
        let view = try await documentView(fixture)
        await waitUntil { view.isAtEnd }
        XCTAssertTrue(view.isAtEnd, "打开停在最后一条")

        fixture.model.input = "新问题"
        Task { await fixture.model.send(serverContext: "probe") }
        await waitUntil { client.count == 1 }
        for index in 0..<6 {
            client.yield(0, .text("\n\n流式第 \(index) 段：" + String(repeating: "写长一些让它换行。", count: 6)))
            try await Task.sleep(for: .milliseconds(80))
        }
        await waitUntil { view.sourceText.contains("流式第 5 段") }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(view.isAtEnd, "停在底上的跟着流式到底")
        XCTAssertFalse(fixture.feed.hasNewBelow)

        let scroll = try XCTUnwrap(view.firstScrollView())
        for _ in 0..<6 {
            scroll.scrollWheel(with: wheel(300))
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertFalse(view.isAtEnd)
        XCTAssertFalse(fixture.feed.followsTail, "往上翻了还在跟")
        let top = view.scrollOffsetForTesting
        client.yield(0, .text("\n\n往上翻着时来的一段。"))
        await waitUntil { view.sourceText.contains("往上翻着时来的一段") }
        await waitUntil { fixture.feed.hasNewBelow }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(fixture.feed.hasNewBelow, "没亮「有新消息」")
        XCTAssertEqual(view.scrollOffsetForTesting, top, accuracy: 2, "往上翻着的视口被拽动了")
        let pill = button(in: fixture.host, labelPrefix: AgentHistoryText.newMessages)
        XCTAssertNotNil(pill, "「有新消息」的胶囊没出来")

        // 点胶囊：到底、跟着走、提示消掉。
        if let pill { XCTAssertTrue((pill as AnyObject).accessibilityPerformPress?() ?? false) }
        await waitUntil { view.isAtEnd && !fixture.feed.hasNewBelow }
        XCTAssertTrue(view.isAtEnd)
        XCTAssertTrue(fixture.feed.followsTail)
        client.finish(0)
        await waitUntil { fixture.model.state == .idle }

        // 往上翻着发出一条：滚到底。
        for _ in 0..<6 {
            scroll.scrollWheel(with: wheel(300))
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertFalse(view.isAtEnd)
        fixture.model.input = "再问一句"
        fixture.feed.willSend()
        Task { await fixture.model.send(serverContext: "probe") }
        await waitUntil { client.count == 2 }
        client.yield(1, .text("回答"))
        await waitUntil { view.sourceText.contains("再问一句") && view.isAtEnd }
        XCTAssertTrue(view.isAtEnd, "发出一条后没滚到底")
        client.finish(1)
    }

    /// 待确认的命令卡在文档里（嵌入槽，真按钮）：「运行」跑命令，跑完变成文档里的一行、能展开看命令与输出、右键能拷贝命令；
    /// 「跳过」的那一行划掉、标「已跳过」；⌘↵ 运行最早那张待确认的卡。
    func testApprovalCardRunsSkipsAndBecomesADocumentLine() async throws {
        defer { closeAllWindows() }
        func call(_ id: String, _ command: String) -> LLMEvent {
            .toolCall(LLMToolCall(id: id, name: "run_command",
                                  argumentsJSON: #"{"command":"\#(command)","explanation":"重启服务"}"#))
        }
        let client = MockLLMClient(scripts: [
            [.text("我先重启一下。"), call("c1", "systemctl restart nginx")],
            [.text("再清一下缓存。"), call("c2", "rm -rf /var/cache/app")],
            [.text("再试一次。"), call("c3", "systemctl restart app")],
            [.text("好了。")],
        ])
        let fixture = try makeFixture(client: client, placement: .transparentOnScreen)
        fixture.executor.results["systemctl restart nginx"] = CommandResult(output: "restarted nginx", exitCode: 0)
        fixture.model.input = "nginx 502 了"
        Task { await fixture.model.send(serverContext: "probe") }
        await waitUntil { fixture.model.state == .awaitingApproval }
        let view = try await documentView(fixture)
        await waitUntil { view.liveSlotIDsForTesting.contains("tool:c1") }
        let card = try XCTUnwrap(view.liveSlotViewForTesting("tool:c1"), "待确认的命令卡没嵌进文档")
        let run = try XCTUnwrap(button(in: card, labelPrefix: "运行"), "卡片上没有「运行」按钮")
        XCTAssertNotNil(button(in: card, labelPrefix: "跳过"))
        XCTAssertNotNil(button(in: card, labelPrefix: "拷贝命令"))
        XCTAssertTrue((run as AnyObject).accessibilityPerformPress?() ?? false)
        await waitUntil { fixture.executor.ran.contains("systemctl restart nginx") }
        XCTAssertEqual(fixture.executor.ran, ["systemctl restart nginx"])

        // 第二张：跳过。
        await waitUntil { fixture.model.state == .awaitingApproval && view.liveSlotIDsForTesting.contains("tool:c2") }
        let second = try XCTUnwrap(view.liveSlotViewForTesting("tool:c2"))
        let skip = try XCTUnwrap(button(in: second, labelPrefix: "跳过"))
        XCTAssertTrue((skip as AnyObject).accessibilityPerformPress?() ?? false)

        // 第三张：⌘↵。
        await waitUntil { fixture.model.state == .awaitingApproval && view.liveSlotIDsForTesting.contains("tool:c3") }
        let commandReturn = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: fixture.window.windowNumber, context: nil, characters: "\r",
                                             charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        XCTAssertTrue(fixture.window.performKeyEquivalent(with: commandReturn), "⌘↵ 没被接住")
        await waitUntil { fixture.executor.ran.contains("systemctl restart app") }
        await waitUntil { fixture.model.state == .idle }
        XCTAssertEqual(fixture.executor.ran, ["systemctl restart nginx", "systemctl restart app"], "跳过的那条不该跑")

        // 结束了的都是文档里的一行，槽都没了。
        await waitUntil { view.liveSlotIDsForTesting.isEmpty }
        XCTAssertTrue(view.liveSlotIDsForTesting.isEmpty)
        XCTAssertTrue(view.sourceText.contains("systemctl restart nginx"), "跑完的命令没变成文档里的一行")
        XCTAssertTrue(view.sourceText.contains("已跳过"), "跳过的那一行没标「已跳过」")
        XCTAssertFalse(view.sourceText.contains("uterm-slot"))

        // 展开第一条：命令和输出。
        let entries = view.accessibilityChildrenForTesting
        let line = try XCTUnwrap(entries.first {
            axRole($0) == NSAccessibility.Role.disclosureTriangle.rawValue && axLabel($0).contains("systemctl restart nginx")
        }, "跑完的命令不是能展开的一行")
        XCTAssertTrue((line as AnyObject).accessibilityPerformPress?() ?? false)
        await waitUntil { view.sourceText.contains("restarted nginx") }
        XCTAssertTrue(view.sourceText.contains("$ systemctl restart nginx"), "展开没给命令")
        XCTAssertTrue(view.sourceText.contains("restarted nginx"), "展开没给输出")

        // 右键那一行：「拷贝命令」。
        var copied: String?
        fixture.feed.copyText = { copied = $0 }
        await waitUntil { view.pageRectForTesting(ofText: "systemctl restart app") != nil }
        let rect = try XCTUnwrap(view.pageRectForTesting(ofText: "systemctl restart app"))
        let menu = try XCTUnwrap(view.contextMenuForTesting(at: NSPoint(x: rect.minX + 30, y: rect.midY)))
        let item = try XCTUnwrap(menu.items.first { $0.title == String(localized: "拷贝命令") }, "\(menu.items.map(\.title))")
        _ = item.target?.perform(item.action, with: item)
        XCTAssertEqual(copied, "systemctl restart app")
    }

    /// 点你说的话：就地变成输入框（嵌入槽）；改了按 ✓ 重发：它后面的截掉、重新回答。读屏里它是「点按编辑」的按钮，
    /// 带「编辑」动作；悬停时右上角露铅笔。
    func testEditUserMessageInPlaceAndResend() async throws {
        defer { closeAllWindows() }
        let client = MockLLMClient(scripts: [[.text("新的回答 Zeta。")]])
        let fixture = try makeFixture(client: client, history: [("user", "原来的问题"), ("assistant", "原来的回答"),
                                                                ("user", "第二个问题"), ("assistant", "第二个回答")])
        let view = try await documentView(fixture)
        await waitUntil { view.pageRectForTesting(ofText: "原来的问题") != nil }

        // 读屏：你说的话是按钮，带提示与「编辑」动作。
        let bubble = try XCTUnwrap(view.accessibilityChildrenForTesting.first {
            axRole($0) == NSAccessibility.Role.button.rawValue && axLabel($0) == "原来的问题"
        }, "你说的话在读屏里不是按钮")
        XCTAssertEqual((bubble as? NSAccessibilityElement)?.accessibilityHelp(), String(localized: "点按编辑并重发"))
        let actions = (bubble as? NSAccessibilityElement)?.accessibilityCustomActions() ?? []
        XCTAssertEqual(actions.map(\.name), [String(localized: "编辑")])

        // 悬停露铅笔。
        let rect = try XCTUnwrap(view.pageRectForTesting(ofText: "原来的问题"))
        view.hoverForTesting(at: NSPoint(x: rect.maxX - 20, y: rect.midY))
        XCTAssertNotNil(view.rowAccessoryFrameForTesting, "悬停在你说的话上没露铅笔")
        view.hoverForTesting(at: nil)

        // 点它：进入编辑，那一条换成输入框。
        view.clickForTesting(at: NSPoint(x: rect.maxX - 20, y: rect.midY))
        let id = try XCTUnwrap(fixture.model.messages.first?.id)
        XCTAssertEqual(fixture.model.editingMessageID, id, "点你说的话没进入编辑")
        await waitUntil { view.liveSlotIDsForTesting.contains("edit:\(id.uuidString)") }
        let editor = try XCTUnwrap(view.liveSlotViewForTesting("edit:\(id.uuidString)"), "输入框没嵌进文档")
        XCTAssertEqual(fixture.feed.editDrafts[id], "原来的问题")

        fixture.feed.editDrafts[id] = "改过的问题"
        try await Task.sleep(for: .milliseconds(100))
        let resend = try XCTUnwrap(button(in: editor, labelPrefix: "重发"))
        XCTAssertTrue((resend as AnyObject).accessibilityPerformPress?() ?? false)
        await waitUntil { view.sourceText.contains("Zeta") }
        XCTAssertTrue(view.sourceText.contains("改过的问题"))
        XCTAssertFalse(view.sourceText.contains("第二个问题"), "重发没截掉后面的")
        XCTAssertNil(fixture.model.editingMessageID)
        XCTAssertTrue(view.liveSlotIDsForTesting.isEmpty)
    }

    /// 点你说的话进编辑只认气泡自己的框：点气泡左边的空白、点文档末尾下面的空白（短对话下面一大片）、按下时有选区的那一下
    /// （只为取消选区）都不进编辑；点在气泡里进。悬停铅笔同理，只在气泡里露。
    /// 改前用「离点最近的字」认消息，这几处都会落到某条你说的话上进编辑。
    func testOnlyClicksInsideTheBubbleBeginEditing() async throws {
        defer { closeAllWindows() }
        let fixture = try makeFixture(history: [("user", "原来的问题"), ("assistant", "原来的回答，写得长一些。"),
                                                ("user", "最后一个问题")], placement: .transparentOnScreen)
        let view = try await documentView(fixture)
        await waitUntil { view.pageRectForTesting(ofText: "最后一个问题") != nil }
        let band = try XCTUnwrap(view.pageRectForTesting(ofText: "最后一个问题"))
        let firstBand = try XCTUnwrap(view.pageRectForTesting(ofText: "原来的问题"))
        let answer = try XCTUnwrap(view.pageRectForTesting(ofText: "原来的回答"))
        let bubble = try XCTUnwrap(view.rowBoxFrameForTesting(at: NSPoint(x: band.maxX - 10, y: band.midY)),
                                   "气泡里那一点不在框里")
        XCTAssertLessThan(bubble.width, band.width / 2, "短问题的气泡该是右边窄窄一块：\(bubble) vs \(band)")

        // 气泡左边的空白：不进编辑，也不露铅笔。
        let leftBlank = NSPoint(x: band.minX + 10, y: band.midY)
        view.hoverForTesting(at: leftBlank)
        XCTAssertNil(view.rowAccessoryFrameForTesting, "气泡左边的空白露了铅笔")
        view.clickForTesting(at: leftBlank)
        XCTAssertNil(fixture.model.editingMessageID, "点气泡左边的空白进了编辑")

        // 文档末尾下面的空白（最后一条正是你说的话）。
        let below = NSPoint(x: bubble.midX, y: band.maxY + 120)
        XCTAssertLessThan(below.y, view.pageFrame.maxY, "夹具失效：页面下面没有空白")
        view.hoverForTesting(at: below)
        XCTAssertNil(view.rowAccessoryFrameForTesting, "文档下面的空白露了铅笔")
        view.clickForTesting(at: below)
        XCTAssertNil(fixture.model.editingMessageID, "点文档下面的空白进了编辑")

        // 先在回答里拖出选区，再按一下气泡：只取消选区。用真的鼠标事件（按下时记有没有选区）。
        let page = try XCTUnwrap(view.firstScrollView()?.documentView)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: page.convert(point, to: nil), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        page.mouseDown(with: event(.leftMouseDown, NSPoint(x: answer.minX + 2, y: answer.midY)))
        page.mouseDragged(with: event(.leftMouseDragged, NSPoint(x: answer.minX + 120, y: answer.midY)))
        page.mouseUp(with: event(.leftMouseUp, NSPoint(x: answer.minX + 120, y: answer.midY)))
        XCTAssertTrue(view.hasSelection, "夹具失效：没拖出选区")
        let inFirst = NSPoint(x: firstBand.maxX - 10, y: firstBand.midY)
        page.mouseDown(with: event(.leftMouseDown, inFirst))
        page.mouseUp(with: event(.leftMouseUp, inFirst))
        XCTAssertFalse(view.hasSelection, "那一下没取消选区")
        XCTAssertNil(fixture.model.editingMessageID, "只为取消选区的那一下进了编辑")

        // 气泡里：露铅笔、进编辑。
        view.hoverForTesting(at: inFirst)
        XCTAssertNotNil(view.rowAccessoryFrameForTesting, "气泡里没露铅笔")
        page.mouseDown(with: event(.leftMouseDown, inFirst))
        page.mouseUp(with: event(.leftMouseUp, inFirst))
        XCTAssertEqual(fixture.model.editingMessageID, fixture.model.messages.first?.id, "点气泡里没进编辑")
    }

    /// 框是照核心补丁 #2 的画法在 Swift 里算的：读回画面，框的四条边里面是气泡的底色、外面是页面。
    func testBubbleBoxMatchesTheDrawnBubble() async throws {
        defer { closeAllWindows() }
        let readable = MarkdownDocumentMetalLayer.readableForTests
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = readable }
        let long = "一条长一些的你说的话，写长一些让它折成两行，看看气泡的上下左右是不是都和算出来的框对得上。"
        let marked = "带 `code` 和 **粗体** 的"
        let fixture = try makeFixture(history: [("user", "短的"), ("assistant", "回答。"), ("user", marked), ("assistant", "好。"), ("user", long)],
                                      placement: .transparentOnScreen)
        let view = try await documentView(fixture)
        await waitUntil { view.frameIsCurrent && view.canvasLayer.lastDrawable != nil }
        try await Task.sleep(for: .milliseconds(300))
        for text in ["短的", marked, long] {
            let band = try XCTUnwrap(view.pageRectForTesting(ofText: text))
            let frame = try XCTUnwrap(view.rowBoxFrameForTesting(at: NSPoint(x: band.maxX - 10, y: band.midY)))
            let image = try XCTUnwrap(UICatalogRenderer.metalImage(view))
            let scale = CGFloat(image.width) / view.bounds.width
            let data = try XCTUnwrap(image.dataProvider?.data) as Data
            func alpha(_ x: CGFloat, _ y: CGFloat) -> Int {
                let column = Int(x * scale), row = Int((y - view.scrollOffsetForTesting) * scale)
                return Int(data[row * image.bytesPerRow + column * 4 + 3])
            }
            let mid = (x: frame.midX, y: frame.midY)
            XCTAssertEqual(alpha(frame.minX + 2, mid.y), 255, "\(text)：左边里面不是气泡")
            XCTAssertEqual(alpha(frame.minX - 2, mid.y), 0, "\(text)：左边外面还是气泡")
            XCTAssertEqual(alpha(frame.maxX - 2, mid.y), 255, "\(text)：右边里面不是气泡")
            XCTAssertEqual(alpha(frame.maxX + 2, mid.y), 0, "\(text)：右边外面还是气泡")
            XCTAssertEqual(alpha(mid.x, frame.minY + 2), 255, "\(text)：上边里面不是气泡")
            XCTAssertEqual(alpha(mid.x, frame.minY - 2), 0, "\(text)：上边外面还是气泡")
            XCTAssertEqual(alpha(mid.x, frame.maxY - 2), 255, "\(text)：下边里面不是气泡")
            XCTAssertEqual(alpha(mid.x, frame.maxY + 2), 0, "\(text)：下边外面还是气泡")
        }
    }

    /// 气泡的宽按画出来的字量，不按 Markdown 原文：带标记的一行左右留白差不多，窄字的行内代码、列表不因为量窄了折行。
    /// （2026-12-19：反引号、星号、链接地址都算进了宽；行内代码又按正文的字体量，`iiii` 这种窄字就不够宽。）
    func testBubbleFitsTheDrawnTextNotTheMarkup() async throws {
        defer { closeAllWindows() }
        let readable = MarkdownDocumentMetalLayer.readableForTests
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = readable }
        // 结尾都是贴着字宽的字：全角标点自己右边就空半个字。
        let balanced = ["把 `POOL_SIZE` 调到 20 再看", "先看 **磁盘和内存** 再说",
                        "照 [文档](https://example.com/a/long/path/to/page) 改", "名字 a_b_c 不是标记",
                        "改 snake_case_name 这个", "这是 _斜体_ 的", "a _b_ c"]
        let narrow = ["跑 `iil.l.il.iil.ll` 看", "- 列表里的一项写长一点", "1. 数 `iiiiiiii.iii` 和 **粗一点的几个字**"]
        for text in balanced + narrow {
            let fixture = try makeFixture(history: [("user", text), ("assistant", "好。")], placement: .transparentOnScreen)
            let view = try await documentView(fixture)
            await waitUntil { view.frameIsCurrent && view.canvasLayer.lastDrawable != nil }
            try await Task.sleep(for: .milliseconds(200))
            let band = try XCTUnwrap(view.pageRectForTesting(ofText: text), text)
            let frame = try XCTUnwrap(view.rowBoxFrameForTesting(at: NSPoint(x: band.maxX - 10, y: band.midY)), text)
            XCTAssertLessThan(frame.height, view.bodySize * 1.6 * 2, "\(text)：折行了")
            guard balanced.contains(text) else { closeAllWindows(); continue }
            let shot = try XCTUnwrap(MetalShot(view.canvasLayer))
            let scale = CGFloat(shot.width) / view.bounds.width
            func pixel(_ x: Int, _ y: Int) -> [Int] { (0..<3).map { Int(shot.bytes[(y * shot.width + x) * 4 + $0]) } }
            let rows = Int((frame.midY - 7 - view.scrollOffsetForTesting) * scale)...Int((frame.midY + 7 - view.scrollOffsetForTesting) * scale)
            let columns = Int((frame.minX + 4) * scale)...Int((frame.maxX - 4) * scale)
            let fill = pixel(columns.lowerBound, (rows.lowerBound + rows.upperBound) / 2)
            let inked = columns.filter { x in rows.contains { y in zip(pixel(x, y), fill).contains { abs($0 - $1) > 60 } } }
            let left = CGFloat(try XCTUnwrap(inked.first, text)) / scale - frame.minX
            let right = frame.maxX - CGFloat(try XCTUnwrap(inked.last, text) + 1) / scale
            print(String(format: "[bubble-fit] %@：左 %.1f 右 %.1f", text, left, right))
            XCTAssertLessThanOrEqual(abs(left - right), 3, "\(text)：左右留白不一样，左 \(left) 右 \(right)")
            closeAllWindows()
        }
    }

    /// 气泡贴着字宽，哪种字都不该因此提前折行：表情、拉丁字母、窄字、混排、长一点的一句。
    func testPlainBubblesStayOnOneLine() async throws {
        defer { closeAllWindows() }
        let texts = ["好", "ok", "👍", "看一下 👨‍👩‍👧‍👦 这个", "AVAVA To Wa fifi ffl", "iiiiillll....", "app-3.service 重启了几次？",
                     "const x = 1; // 数一下", "Überprüfung läuft", "ありがとう、確認します", "감사합니다 확인할게요", "¿Qué pasó aquí?",
                     "节点 3 的负载偏高，帮我看看日志"]
        let history = texts.flatMap { [("user", $0), ("assistant", "好。")] }
        let fixture = try makeFixture(history: history, placement: .transparentOnScreen)
        let view = try await documentView(fixture)
        await waitUntil { view.frameIsCurrent }
        for text in texts {
            let band = try XCTUnwrap(view.pageRectForTesting(ofText: text), text)
            let frame = try XCTUnwrap(view.rowBoxFrameForTesting(at: NSPoint(x: band.maxX - 10, y: band.midY)), text)
            XCTAssertLessThan(frame.height, view.bodySize * 1.6 * 2, "\(text)：折行了")
        }
    }

    /// 量宽的几条规则：词中间的 `_` 不是标记、两边不都是字母数字的才是；列表项的续行跟着缩进，隔了空行顶格写的一段不缩。
    func testBubbleWidthRules() {
        func width(_ text: String) -> Int { AgentTranscriptArtDrawing.bubbleWidth(text, bodySize: 13) }
        XCTAssertGreaterThan(width("改 snake_case_name 这个"), width("改 snakecasename 这个"), "下划线画得出来，要算进宽")
        XCTAssertEqual(width("_斜体_"), width("斜体"), accuracy: 3, "当标记的下划线不画")
        XCTAssertEqual(width("a _b_ c"), width("a b c"), accuracy: 3)
        let long = "一段比列表项长得多的普通的话"
        XCTAssertEqual(width("- 短\n\n\(long)"), width(long), accuracy: 1, "隔了空行、顶格写：新的一段，不缩进")
        XCTAssertEqual(width("- 短\n\(long)"), width(long) + 21, accuracy: 2, "紧跟着写的续行跟着缩进")
        XCTAssertEqual(width("- 短\n\n  \(long)"), width("- 短\n\(long)"), accuracy: 10, "隔了空行但缩进着写：还在列表项里")
    }

    /// ⌘↵（两个界面同一份，`agentCommandReturn`）：有待确认的命令就运行它，没有就把输入框里的发出去。
    func testCommandReturnRunsThePendingCommandOrSends() async throws {
        for surface in [Surface.sidebar, .terminal] {
            defer { closeAllWindows() }
            let client = MockLLMClient(scripts: [
                [.toolCall(LLMToolCall(id: "c1", name: "run_command", argumentsJSON: #"{"command":"ls"}"#))],
                [.text("看完了。")], [.text("收到。")],
            ])
            let fixture = try makeFixture(client: client, history: [("user", "你好"), ("assistant", "在。")], surface: surface)
            defer { fixture.model.dispose() }
            _ = try await documentView(fixture)
            fixture.model.input = "列目录"
            await fixture.model.send(serverContext: "")
            XCTAssertEqual(fixture.model.state, .awaitingApproval)
            func commandReturn() throws {
                let event = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                    windowNumber: fixture.window.windowNumber, context: nil, characters: "\r",
                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
                XCTAssertTrue(fixture.window.performKeyEquivalent(with: event), "\(surface) 没接 ⌘↵")
            }
            fixture.model.input = "这句先别发"
            try commandReturn()
            await waitUntil { fixture.executor.ran == ["ls"] && fixture.model.state == .idle }
            XCTAssertEqual(fixture.executor.ran, ["ls"], "\(surface) 没运行待确认的命令")
            XCTAssertEqual(fixture.model.input, "这句先别发", "有待确认的命令时不发输入框里的")
            try commandReturn()
            await waitUntil { fixture.model.messages.last?.text == "收到。" }
            XCTAssertEqual(fixture.model.input, "")
            XCTAssertEqual(fixture.model.messages.last { $0.role == .user }?.text, "这句先别发", "\(surface) 没发出去")
        }
    }

    /// 执行失败（status == .failed）的命令同原来的卡，输出一开始就摊开；退出码不是 0 但跑完了的收成一行。
    /// 用户收起了失败的那条，之后流式换内容也不再弹开。
    func testFailedCommandStartsOpenAndStaysClosedOnceCollapsed() async throws {
        defer { closeAllWindows() }
        let client = ManualStreamClient()
        let calls = [ToolCallState(id: "c1", name: "run_command", command: "systemctl restart api", status: .failed,
                                   output: "Job for api.service failed BOOM"),
                     ToolCallState(id: "c2", name: "run_command", command: "grep -c error app.log", status: .done,
                                   output: "EXIT ONE OUTPUT", exitCode: 1)]
        let fixture = try makeFixture(client: client, history: [("user", "重启一下"), ("assistant", ""), ("assistant", "没起来。")],
                                      toolCalls: [1: calls])
        let view = try await documentView(fixture)
        await waitUntil { view.sourceText.contains("systemctl restart api") }
        XCTAssertTrue(view.sourceText.contains("failed BOOM"), "执行失败的输出没有一开始就摊开")
        XCTAssertFalse(view.sourceText.contains("EXIT ONE OUTPUT"), "退出码不是 0 的那条也摊开了")
        XCTAssertTrue(view.sourceText.contains("退出码 1"))

        // 展开着的那一行不带摘要（命令在展开的内容里）：读屏里是展开着的那个三角。
        let lines = view.accessibilityChildrenForTesting.filter {
            axRole($0) == NSAccessibility.Role.disclosureTriangle.rawValue
        }
        XCTAssertEqual(lines.count, 2, "\(lines.map(axLabel))")
        let line = try XCTUnwrap(lines.first { ($0 as? NSAccessibilityElement)?.isAccessibilityExpanded() == true },
                                 "读屏里失败的那一行该是展开的")
        XCTAssertTrue((line as AnyObject).accessibilityPerformPress?() ?? false)
        await waitUntil { !view.sourceText.contains("failed BOOM") }
        XCTAssertFalse(view.sourceText.contains("failed BOOM"), "收不起来")

        // 流式换内容（新的一问一答）：收起的不再弹开。
        fixture.model.input = "再看看"
        Task { await fixture.model.send(serverContext: "probe") }
        await waitUntil { client.count == 1 }
        for index in 0..<4 {
            client.yield(0, .text("第 \(index) 段。"))
            try await Task.sleep(for: .milliseconds(80))
        }
        await waitUntil { view.sourceText.contains("第 3 段") }
        XCTAssertFalse(view.sourceText.contains("failed BOOM"), "流式换内容后收起的又弹开了")
        client.finish(0)
        await waitUntil { fixture.model.state == .idle }
        XCTAssertFalse(view.sourceText.contains("failed BOOM"), "答完后收起的又弹开了")
    }

    // MARK: 终端窗口的 Agent 模式

    /// 终端 Agent 也是一个文档：几条消息一起选、一起拷；你说的话点了不编辑（原来就不能），读屏里也不是按钮。
    func testTerminalSelectsAcrossMessagesAndDoesNotEdit() async throws {
        defer { closeAllWindows() }
        let fixture = try makeFixture(history: [("user", "第一个问题"), ("assistant", "第一条回答 Alpha。"),
                                                ("user", "第二个问题"), ("assistant", "第二条回答 Omega。")],
                                      surface: .terminal)
        let view = try await documentView(fixture)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("uterm-terminal-agent-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.pasteboard = pasteboard
        await waitUntil { view.pageRectForTesting(ofText: "Omega") != nil }
        let first = try XCTUnwrap(view.pageRectForTesting(ofText: "第一条回答"))
        let second = try XCTUnwrap(view.pageRectForTesting(ofText: "Omega"))
        XCTAssertLessThanOrEqual(first.width, 760, "终端 Agent 的栏宽最多 760")
        let page = try XCTUnwrap(view.firstScrollView()?.documentView)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: page.convert(point, to: nil), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        page.mouseDown(with: event(.leftMouseDown, NSPoint(x: first.minX + 1, y: first.midY)))
        page.mouseDragged(with: event(.leftMouseDragged, NSPoint(x: second.maxX - 1, y: second.midY)))
        page.mouseUp(with: event(.leftMouseUp, NSPoint(x: second.maxX - 1, y: second.midY)))
        view.copy(nil)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string), "拖选没选上字")
        XCTAssertTrue(copied.contains("Alpha") && copied.contains("第二个问题") && copied.contains("Omega"), copied)

        let question = try XCTUnwrap(view.pageRectForTesting(ofText: "第一个问题"))
        view.clickForTesting(at: NSPoint(x: question.maxX - 10, y: question.midY))
        XCTAssertNil(fixture.model.editingMessageID, "终端 Agent 里点你说的话不该进编辑")
        XCTAssertFalse(view.accessibilityChildrenForTesting.contains {
            axRole($0) == NSAccessibility.Role.button.rawValue && axLabel($0) == "第一个问题"
        }, "终端 Agent 里你说的话不是「点按编辑」的按钮")
    }

    /// 终端 Agent 的待确认命令是嵌在文档里的 `UDToolCall`（运行 / 跳过是真按钮）；跑完变成文档里的一行。
    func testTerminalApprovalCardIsASlotAndBecomesALine() async throws {
        defer { closeAllWindows() }
        let client = MockLLMClient(scripts: [
            [.text("我先看一下磁盘。"),
             .toolCall(LLMToolCall(id: "t1", name: "run_command",
                                   argumentsJSON: #"{"command":"df -h /var","explanation":"看磁盘"}"#))],
            [.text("磁盘还够。")],
        ])
        let fixture = try makeFixture(client: client, surface: .terminal)
        fixture.executor.results["df -h /var"] = CommandResult(output: "Filesystem 52% /var", exitCode: 0)
        fixture.model.input = "磁盘满了吗"
        Task { await fixture.model.send(serverContext: "probe") }
        await waitUntil { fixture.model.state == .awaitingApproval }
        let view = try await documentView(fixture)
        await waitUntil { view.liveSlotIDsForTesting.contains("tool:t1") }
        let card = try XCTUnwrap(view.liveSlotViewForTesting("tool:t1"), "待确认的命令卡没嵌进文档")
        let run = try XCTUnwrap(button(in: card, labelPrefix: "运行"), "卡片上没有「运行」按钮")
        XCTAssertNotNil(button(in: card, labelPrefix: "跳过"))
        XCTAssertTrue((run as AnyObject).accessibilityPerformPress?() ?? false)
        await waitUntil { fixture.model.state == .idle }
        XCTAssertEqual(fixture.executor.ran, ["df -h /var"])
        await waitUntil { view.liveSlotIDsForTesting.isEmpty }
        XCTAssertTrue(view.accessibilityChildrenForTesting.contains {
            axRole($0) == NSAccessibility.Role.disclosureTriangle.rawValue && axLabel($0).contains("df -h /var")
        }, "跑完的命令没变成文档里能展开的一行")
        XCTAssertTrue(view.sourceText.contains("磁盘还够"))
    }

    /// 短对话靠上排：页顶就是视口顶，不贴到底下留一大片空。
    func testShortConversationStartsAtTheTop() async throws {
        defer { closeAllWindows() }
        let fixture = try makeFixture(history: [("user", "你好"), ("assistant", "你好，有什么要看的？")])
        let view = try await documentView(fixture)
        await waitUntil { view.pageRectForTesting(ofText: "你好") != nil }
        let first = try XCTUnwrap(view.pageRectForTesting(ofText: "你好"))
        XCTAssertLessThan(first.minY - view.scrollOffsetForTesting, 60, "短对话没靠上排")
        XCTAssertTrue(view.isAtEnd)
    }
}

/// 每次 `stream` 调用开一条由测试手动推进的流：`yield` 推事件，`finish` 收尾。
private final class ManualStreamClient: LLMClient, @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [AsyncThrowingStream<LLMEvent, Error>.Continuation] = []
    var count: Int { lock.withLock { streams.count } }

    func stream(messages: [ChatMessage], system: String,
                config: LLMRequestConfig) -> AsyncThrowingStream<LLMEvent, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock { streams.append(continuation) }
        }
    }

    func yield(_ index: Int, _ events: LLMEvent...) {
        let continuation = lock.withLock { streams[index] }
        for event in events { continuation.yield(event) }
    }

    func finish(_ index: Int, _ events: LLMEvent...) {
        let continuation = lock.withLock { streams[index] }
        for event in events { continuation.yield(event) }
        continuation.finish()
    }
}
