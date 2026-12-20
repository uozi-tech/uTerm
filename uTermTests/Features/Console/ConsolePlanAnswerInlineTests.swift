import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 计划卡片的「其他」就在卡片里写，不弹窗（2026-12-20 用户提）：展开、拿到焦点、卡片跟着变高；滚远了再回来字还在；
/// 写的时候来了新消息不被顶走；交出去之后收起，没收下的不丢字。
@MainActor
final class ConsolePlanAnswerInlineTests: XCTestCase {
    private var directory: URL!
    private var window: NSWindow?

    override func setUp() async throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-answer-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        window?.contentView = NSView()
        window?.orderOut(nil)
        window = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private struct Stage {
        let hub: ConsoleChatHub
        let feed: ConsoleChatFeed
        let view: MarkdownDocumentView
        let slotID: String
        let cardID: String

        @MainActor var slot: NSView? { view.liveSlotViewForTesting(slotID) }
        @MainActor var field: NSTextField? { slot.flatMap { Self.editable(in: $0) } }
        @MainActor func id(_ key: String) -> ConsolePlanAnswers.ID { .init(itemID: cardID, key: key) }

        /// 正在写的那一块整个在视口里。
        @MainActor var heldIsVisible: Bool {
            guard let held = feed.heldArea, let frame = view.slotFramesForTesting[held.slot] else { return false }
            let top = frame.minY + held.rect.minY, bottom = frame.minY + held.rect.maxY
            return top >= view.scrollOffsetForTesting - 1 && bottom <= view.scrollOffsetForTesting + view.visibleHeight + 1
        }

        @MainActor private static func editable(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap { editable(in: $0) }.first
        }
    }

    /// 卡片前后各垫几轮问答；一项带选项、一项不带。
    private func open(before: Int = 12, after: Int = 0) async throws -> Stage {
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory))
        func talk(_ range: Range<Int>) throws {
            for index in range {
                try hub.send(text: "问题 \(index)", files: [])
                try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "第 \(index) 条回答。\n\n多一段字。"), files: [])
            }
        }
        try talk(0 ..< before)
        let plan = ConsolePlanCard(planID: "P1", title: "排查", items: [
            ConsolePlanItem(key: "choice", summary: "导出超时怎么处理", options: [
                ConsolePlanOption(id: "stream", label: "流式导出"), ConsolePlanOption(id: "job", label: "后台任务"),
            ]),
            ConsolePlanItem(key: "plain", summary: "关闭：判为重复", draft: "感谢反馈"),
        ])
        let card = try XCTUnwrap(hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan), files: []))
        try talk(before ..< before + after)

        let feed = ConsoleChatFeed(items: { [weak hub] in hub?.items ?? [] })
        let host = NSHostingView(rootView: ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {},
                                                           directory: "/srv/app", chatFeed: feed))
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 620)
        window = ProbeWindow.make(contentRect: host.frame, contentView: host, placement: .transparentOnScreen)
        var found: MarkdownDocumentView?
        await waitUntil {
            host.layoutSubtreeIfNeeded()
            found = host.metalDocuments().first
            return found?.hasDocument == true
        }
        let view = try XCTUnwrap(found)
        let slotID = ConsoleChatFeed.Slot.plan(card.id).id
        if after == 0 {
            await waitUntil { view.liveSlotIDsForTesting.contains(slotID) }
            XCTAssertNotNil(view.liveSlotViewForTesting(slotID), "计划卡片没嵌进文档")
        }
        return Stage(hub: hub, feed: feed, view: view, slotID: slotID, cardID: card.id)
    }

    private func type(_ text: String, in stage: Stage) async throws {
        await waitUntil { stage.field?.currentEditor() != nil }
        let editor = try XCTUnwrap(stage.field?.currentEditor() as? NSTextView, "输入框没拿到焦点")
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    func testOtherOpensInsideTheCardAndSubmits() async throws {
        for key in ["choice", "plain"] {
            let stage = try await open()
            let id = stage.id(key)
            let before = try XCTUnwrap(stage.view.slotSizeForTesting(stage.slotID)).height
            stage.feed.planAnswers.open(id)
            try await type("先只给只读用户关掉", in: stage)
            XCTAssertEqual(window?.sheets.count, 0, "\(key)：还是弹窗")
            await waitUntil { (stage.view.slotSizeForTesting(stage.slotID)?.height ?? 0) > before + 20 }
            XCTAssertGreaterThan(stage.view.slotSizeForTesting(stage.slotID)?.height ?? 0, before + 20, "\(key)：卡片没跟着变高")
            await waitUntil { stage.heldIsVisible }
            XCTAssertTrue(stage.heldIsVisible, "\(key)：输入框没整个露出来")
            XCTAssertEqual(stage.feed.planAnswers.text(id).wrappedValue, "先只给只读用户关掉")

            // ↩ 交出去。
            let editor = try XCTUnwrap(stage.field?.currentEditor() as? NSTextView)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await waitUntil { !stage.feed.planAnswers.isOpen(id) }
            let state = stage.hub.items.first { $0.id == stage.cardID }?.itemStates?[key]
            XCTAssertEqual(state?.answer, "先只给只读用户关掉", "\(key)：答复没交给控制台")
            await waitUntil { stage.field == nil }
            XCTAssertNil(stage.field, "\(key)：交出去之后输入框没收起")
            XCTAssertNil(stage.feed.planAnswers.writing)
            try await tearDown()
            try await setUp()
        }
    }

    /// 槽滚出去就拆掉视图：字和展开状态不在视图里。再滚回来不抢焦点。
    func testDraftSurvivesScrollingAway() async throws {
        let stage = try await open(before: 60)
        let id = stage.id("choice")
        stage.feed.planAnswers.open(id)
        try await type("写到一半", in: stage)
        stage.view.scroll(to: 0)
        await waitUntil { stage.slot == nil }
        XCTAssertNil(stage.slot, "前提：滚远了槽要拆掉")
        await waitUntil { stage.feed.planAnswers.writing == nil }
        XCTAssertNil(stage.feed.planAnswers.writing, "输入框没了，还当作正在写")
        stage.view.scrollToEnd()
        await waitUntil { stage.field != nil }
        XCTAssertEqual(stage.field?.stringValue, "写到一半")
        XCTAssertNil(stage.field?.currentEditor(), "滚回来抢了焦点")
    }

    /// 收起再打开接着写：光标在末尾，不是把写了的全选上（AppKit 给输入框焦点时默认全选，一打字就冲掉）。
    func testReopeningContinuesTheDraft() async throws {
        let stage = try await open()
        let id = stage.id("choice")
        stage.feed.planAnswers.open(id)
        try await type("写到一半", in: stage)
        stage.feed.planAnswers.cancel(id)
        await waitUntil { stage.field == nil }
        stage.feed.planAnswers.open(id)
        await waitUntil { stage.field?.currentEditor()?.selectedRange == NSRange(location: 4, length: 0) }
        XCTAssertEqual(stage.field?.currentEditor()?.selectedRange, NSRange(location: 4, length: 0), "光标不在末尾")
        try await type("，接着写", in: stage)
        await waitUntil { stage.feed.planAnswers.text(id).wrappedValue == "写到一半，接着写" }
        XCTAssertEqual(stage.feed.planAnswers.text(id).wrappedValue, "写到一半，接着写")
    }

    /// 正写着，Claude 又说了几句：输入框留在眼前，不跟着末尾走。
    func testNewMessagesDoNotPushTheFieldAway() async throws {
        let stage = try await open()
        stage.feed.planAnswers.open(stage.id("choice"))
        try await type("还没写完", in: stage)
        await waitUntil { stage.heldIsVisible && !stage.feed.followsTail }
        XCTAssertFalse(stage.feed.followsTail)
        let offset = stage.view.scrollOffsetForTesting
        for index in 0 ..< 12 {
            try stage.hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "插进来的第 \(index) 条。\n\n又一段。"), files: [])
        }
        await waitUntil { stage.view.sourceText.contains("插进来的第 11 条") && stage.feed.hasNewBelow }
        XCTAssertEqual(stage.view.scrollOffsetForTesting, offset, accuracy: 2, "新消息把正在写的输入框顶走了")
        XCTAssertTrue(stage.heldIsVisible)
        XCTAssertTrue(stage.feed.hasNewBelow, "底下该说有新消息")
        XCTAssertNotNil(stage.field?.currentEditor(), "来了新消息丢了焦点")
    }

    func testRefusedAnswerKeepsTheTextAndCancelKeepsTheDraft() async {
        let answers = ConsolePlanAnswers(), id = ConsolePlanAnswers.ID(itemID: "c", key: "k")
        answers.open(id)
        XCTAssertFalse(answers.canSubmit(id), "空的不能交")
        answers.text(id).wrappedValue = "  \n"
        XCTAssertFalse(answers.canSubmit(id), "只有空白不能交")
        answers.text(id).wrappedValue = " 换个做法 "
        var sent: [String] = []
        answers.submit(id) { sent.append($0); return false }
        XCTAssertFalse(answers.canSubmit(id), "还没回话，不能再交一次")
        answers.submit(id) { sent.append($0); return true }
        await waitUntil { !answers.isSending(id) }
        XCTAssertEqual(sent, ["换个做法"])
        XCTAssertTrue(answers.isOpen(id), "没收下的还展开着")
        XCTAssertEqual(answers.text(id).wrappedValue, " 换个做法 ")

        answers.cancel(id)
        XCTAssertFalse(answers.isOpen(id))
        answers.open(id)
        XCTAssertEqual(answers.text(id).wrappedValue, " 换个做法 ", "收起再打开，字还在")
        answers.submit(id) { sent.append($0); return true }
        await waitUntil { !answers.isOpen(id) }
        XCTAssertFalse(answers.isOpen(id))
        XCTAssertEqual(answers.text(id).wrappedValue, "", "收下了就清掉")
    }
}
