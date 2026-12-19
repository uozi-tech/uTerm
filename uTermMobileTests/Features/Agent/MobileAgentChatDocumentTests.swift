import AgentKit
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// iOS 终端标签里的 Agent（`MobileAgentChat`）换成整段一个 Metal 文档之后：几条消息的字能一起选；你说的话点了不编辑、
/// 长按气泡出「拷贝」「放回输入框」（气泡外长按照常选字）；出错在末尾一行；执行失败的命令一开始就摊开；往下拖着滚时
/// 键盘跟着手指收（`keyboardDismissMode = .interactive`，同之前的 `scrollDismissesKeyboard(.interactively)`）。
@MainActor
final class MobileAgentChatDocumentTests: XCTestCase {
    private struct Fixture {
        let model: AssistantModel
        let feed: AgentChatFeed
        let rig: MobileProbeRig
        let container: ModelContainer
    }

    private func makeFixture(history: [(String, String)], toolCalls: [Int: [ToolCallState]] = [:],
                             choosesModel: Bool = true) throws -> Fixture {
        let container = try MobileFixtures.emptyContainer()
        let context = container.mainContext
        context.autosaveEnabled = false
        let provider = MobileFakeAgent.provider()
        if !choosesModel { provider.model = "" }
        context.insert(provider)
        let host = ServerProfile()
        host.name = "doc-node"
        host.host = "10.0.0.13"
        context.insert(host)
        try context.save()

        let model = AssistantModel(client: MobilePacedLLMClient(chunks: []), provider: provider, apiKey: "sk-probe")
        model.attach(context: context)
        if !history.isEmpty {
            let session = ChatSession(title: "doc")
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
            try context.save()
            model.load(session)
        }
        let feed = AgentChatFeed(model: model)
        let rig = MobileProbeRig(label: "agent-doc")
        rig.mount(
            MobileAgentChat(model: model, host: host, tasks: MAgentTaskBag(), chatFeed: feed)
                .modelContainer(container)
                .environment(\.mAccent, M.accent)
                .environment(\.agentCommandExecutorFactory, .none))
        return Fixture(model: model, feed: feed, rig: rig, container: container)
    }

    private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func documentView(_ fixture: Fixture) async throws -> MarkdownDocumentView {
        var found: MarkdownDocumentView?
        await waitUntil {
            fixture.rig.layout()
            found = fixture.rig.hostView.flatMap(Self.firstDocument)
            return found?.hasDocument == true
        }
        return try XCTUnwrap(found, "对话区不是一个 Metal 文档")
    }

    private static func firstDocument(in view: UIView) -> MarkdownDocumentView? {
        if let document = view as? MarkdownDocumentView { return document }
        for child in view.subviews { if let found = firstDocument(in: child) { return found } }
        return nil
    }

    /// 关掉 Agent 之后整份对话放掉（同 Mac 的 `testClosingReleasesTheFeedAndTheModel`）。
    func testClosingReleasesTheFeedAndTheModel() async throws {
        weak var feed: AgentChatFeed?
        weak var model: AssistantModel?
        do {
            let fixture = try makeFixture(history: [("user", "问题"), ("assistant", "回答。")])
            _ = try await documentView(fixture)
            feed = fixture.feed
            model = fixture.model
            fixture.model.dispose()
            await fixture.rig.close()
        }
        MobileProbeWindow.closeAll()
        await waitUntil { feed == nil && model == nil }
        XCTAssertNil(feed, "视图拆掉了，聊天的数据源还在")
        XCTAssertNil(model, "视图拆掉了，整份对话还在")
    }

    func testSelectsAcrossMessagesLongPressMenuAndNoEdit() async throws {
        defer { MobileProbeWindow.closeAll() }
        let fixture = try makeFixture(history: [("user", "第一个问题"), ("assistant", "第一条回答 Alpha。"),
                                                ("user", "第二个问题"), ("assistant", "第二条回答 Omega。")])
        defer { fixture.model.dispose() }
        let view = try await documentView(fixture)
        XCTAssertEqual(view.keyboardDismissMode, .interactive, "往下拖着滚时键盘要跟着手指收")
        await waitUntil { view.pageRectForTesting(ofText: "Omega") != nil }

        // 跨消息选字、拷贝。
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        view.pasteboard = pasteboard
        let first = try XCTUnwrap(view.pageRectForTesting(ofText: "第一条回答"))
        let last = try XCTUnwrap(view.pageRectForTesting(ofText: "Omega"))
        view.dragSelectForTesting(from: CGPoint(x: first.minX + 1, y: first.midY),
                                  to: CGPoint(x: last.maxX - 1, y: last.midY))
        view.copy(nil)
        let copied = try XCTUnwrap(pasteboard.string, "拖选没选上字")
        XCTAssertTrue(copied.contains("Alpha") && copied.contains("第二个问题") && copied.contains("Omega"), copied)
        // 有选区时点一下只取消选区。
        view.tapForTesting(at: CGPoint(x: first.midX, y: first.midY))
        XCTAssertNil(view.selectedText)

        // 长按气泡：只出「拷贝」「放回输入框」，不选字。
        let question = try XCTUnwrap(view.pageRectForTesting(ofText: "第一个问题"))
        let inBubble = view.pressMenuForTesting(at: CGPoint(x: question.maxX - 10, y: question.midY))
        XCTAssertEqual(inBubble.titles, ["拷贝", "放回输入框"])
        XCTAssertTrue(inBubble.only, "长按气泡不该开始选字")
        var copiedMessage: String?
        fixture.feed.copyText = { copiedMessage = $0 }
        inBubble.run("拷贝")
        XCTAssertEqual(copiedMessage, "第一个问题")
        inBubble.run("放回输入框")
        XCTAssertEqual(fixture.model.input, "第一个问题")

        // 气泡左边的空白：照常选字，不追加气泡的菜单。
        let beside = view.pressMenuForTesting(at: CGPoint(x: question.minX + 4, y: question.midY))
        XCTAssertFalse(beside.only)
        XCTAssertEqual(beside.titles, [])
        // 回答上长按：照常选字，没有追加的项。
        XCTAssertEqual(view.pressMenuForTesting(at: CGPoint(x: first.minX + 4, y: first.midY)).titles, [])

        // 点气泡不进编辑（原来就不能编辑）。
        view.tapForTesting(at: CGPoint(x: question.maxX - 10, y: question.midY))
        XCTAssertNil(fixture.model.editingMessageID)
    }

    /// 出错（错误没写进回答里）在末尾加一行红字；改好了再发出去这一行就没了。
    /// 停在底上时最后一条紧挨着输入区：页面在垫底的那一点的顶上收尾（`trimsLastBlock`），下面只剩一段的段距。
    /// 改之前这里空着约 120pt（垫底那一点连同文档末尾的空行、核心在页面最后留的一个栏边距）。
    func testLastMessageSitsRightAboveTheInputArea() async throws {
        defer { MobileProbeWindow.closeAll() }
        var history: [(String, String)] = []
        for index in 0 ..< 20 { history += [("user", "问题 \(index)"), ("assistant", "最后一条回答 \(index)。")] }
        let fixture = try makeFixture(history: history)
        defer { fixture.model.dispose() }
        let view = try await documentView(fixture)
        await waitUntil { view.pageRectForTesting(ofText: "最后一条回答 19") != nil }
        try await Task.sleep(for: .milliseconds(500))
        let scroll = try XCTUnwrap(view.firstScrollView())
        let last = try XCTUnwrap(view.pageRectForTesting(ofText: "最后一条回答 19"))
        let bottom = scroll.contentOffset.y + scroll.bounds.height - scroll.adjustedContentInset.bottom
        let gap = bottom - last.maxY
        print(String(format: "[agent-gap] 最后一行到视口底 %.1fpt", gap))
        XCTAssertGreaterThanOrEqual(gap, 0, "最后一行被视口底边切掉了")
        XCTAssertLessThan(gap, 20, "最后一条下面空了一大截")
    }

    /// 改了「文字大小」，气泡的宽按新字号重量：宽写在文档里，不重拼的话字大了、气泡还是原来那么宽，一行折成两行。
    func testBubbleFollowsTheTextSize() async throws {
        defer { MobileProbeWindow.closeAll() }
        let fixture = try makeFixture(history: [("user", "看一下磁盘"), ("assistant", "好。")])
        defer { fixture.model.dispose() }
        let view = try await documentView(fixture)
        func written() -> Int? {
            view.sourceText.firstMatch(of: /uterm-you-(\d+)/).flatMap { Int($0.1) }
        }
        let size = view.bodySize, before = try XCTUnwrap(written())
        XCTAssertEqual(before, AgentTranscriptArtDrawing.bubbleWidth("看一下磁盘", bodySize: size))
        let window = try XCTUnwrap(fixture.rig.window)
        window.traitOverrides.preferredContentSizeCategory = .accessibilityLarge
        defer { window.traitOverrides.remove(UITraitPreferredContentSizeCategory.self) }
        await waitUntil { fixture.rig.layout(); return view.bodySize > size && written() != before }
        XCTAssertGreaterThan(view.bodySize, size, "前提：字号跟着变大")
        XCTAssertEqual(written(), AgentTranscriptArtDrawing.bubbleWidth("看一下磁盘", bodySize: view.bodySize))
    }

    func testErrorLineAppearsAtTheEnd() async throws {
        defer { MobileProbeWindow.closeAll() }
        let fixture = try makeFixture(history: [("user", "你好"), ("assistant", "你好，有什么要做的？")], choosesModel: false)
        defer { fixture.model.dispose() }
        let view = try await documentView(fixture)
        fixture.model.input = "看一下磁盘"
        await fixture.model.send(serverContext: "probe")
        let error = try XCTUnwrap(fixture.model.bannerError, "前提：没选模型时有错误条")
        await waitUntil { view.accessibilityChildrenForTesting.contains { ($0 as? NSObject)?.accessibilityLabel?.contains(error) == true } }
        XCTAssertTrue(view.accessibilityChildrenForTesting.contains {
            ($0 as? NSObject)?.accessibilityLabel?.contains(error) == true
        }, "错误没有出现在对话末尾")
        XCTAssertEqual(fixture.feed.items.last?.id, "chat-error")
    }

    /// 执行失败的命令同原来的卡，输出一开始就摊开；退出码不是 0 但跑完了的收成一行。
    func testFailedCommandStartsOpen() async throws {
        defer { MobileProbeWindow.closeAll() }
        let calls = [ToolCallState(id: "c1", name: "run_command", command: "systemctl restart api", status: .failed,
                                   output: "Job for api.service failed BOOM"),
                     ToolCallState(id: "c2", name: "run_command", command: "grep -c error app.log", status: .done,
                                   output: "EXIT ONE OUTPUT", exitCode: 1)]
        let fixture = try makeFixture(history: [("user", "重启一下"), ("assistant", ""), ("assistant", "没起来。")],
                                      toolCalls: [1: calls])
        defer { fixture.model.dispose() }
        let view = try await documentView(fixture)
        await waitUntil { view.sourceText.contains("systemctl restart api") }
        XCTAssertTrue(view.sourceText.contains("failed BOOM"), "执行失败的输出没有一开始就摊开")
        XCTAssertFalse(view.sourceText.contains("EXIT ONE OUTPUT"), "退出码非 0 的应收成一行")
    }
}
