import XCTest
@testable import uTerm

/// 点卡片、改消息时交给会话的那段给模型看的话，界面上换成人话。用真正写它的代码（`BotPrompt`、`ConsoleWire`）造原文，格式改了这里会知道。
@MainActor
final class AgentSentTextTests: XCTestCase {
    private func press(_ action: String, _ key: String, option: String? = nil, text: String? = nil, plan: String = "20261227T0902Z-f1") -> ConsoleEvent {
        ConsoleEvent(seq: 1, kind: ConsoleWire.EventKind.planAction, text: text, planID: plan, itemKey: key, action: action, option: option)
    }

    private func pieces(_ events: [ConsoleEvent], files: [String] = []) throws -> [AgentSentText.Piece] {
        try XCTUnwrap(AgentSentText.parse(try XCTUnwrap(BotPrompt.text(for: events, files: files))))
    }

    private func rows(_ piece: AgentSentText.Piece?) throws -> [AgentSentNote.Row] {
        guard case .note(let rows)? = piece else { throw XCTSkip("不是一次点击") }
        return rows
    }

    func testPressesTogetherAreOneNote() throws {
        let all = try pieces([press("approve", "ghsa:GHSA-vm25-xp7v-4m5m"), press("skip", "pr#2341"), press("choose", "fix:a/b_c.d@e", option: "o1")])
        XCTAssertEqual(all.count, 1)
        let found = try rows(all.first)
        XCTAssertEqual(found.map(\.verb), [.approve, .skip, .choose])
        XCTAssertEqual(found.map(\.key), ["ghsa:GHSA-vm25-xp7v-4m5m", "pr#2341", "fix:a/b_c.d@e"])
        XCTAssertEqual(found[2].option, "o1")
        XCTAssertEqual(found.map(\.text), ["已批准：1 项", "已跳过：PR #2341", "已选择：1 项修复"], "没有卡片：认得出的写出来，编号和时间不露")
    }

    func testCardGivesTheTitleAndTheButton() {
        var row = AgentSentNote.Row(verb: .choose, key: "pr#1", option: "o1", plan: "p")
        row.card = .init(summary: "回复 @kats1123", label: "批准 CI，通过就合并", itemID: "m1")
        XCTAssertEqual(row.text, "选了「批准 CI，通过就合并」：回复 @kats1123")
        row.verb = .approve
        XCTAssertEqual(row.text, "已批准：回复 @kats1123")
    }

    func testWhatTheUserWroteIsShownInFull() throws {
        let wording = "Thanks!\n\nSecond line ` with ```code``` inside"
        let edited = try pieces([press("edit", "pr#7", text: wording)])
        XCTAssertEqual(try rows(edited.first).first?.verb, .edit)
        XCTAssertEqual(edited.last, .user(wording.replacingOccurrences(of: "```", with: "'''")))
        for choice in [true, false] {
            let text = ConsoleWire.planAnswerText(key: "issue#9", planID: "p1", answer: "先等等\n再说", choice: choice)
            let answer = try XCTUnwrap(AgentSentText.parse(text))
            XCTAssertEqual(try rows(answer.first).first?.text, "写了答复：Issue #9")
            XCTAssertEqual(answer.last, .user("先等等\n再说"))
            XCTAssertEqual(AgentSentText.headline(text.replacingOccurrences(of: "\n", with: " ")), "写了答复：Issue #9", "标题行里换行都成了空格")
        }
    }

    func testEditedAndRecalledMessages() throws {
        let edit = ConsoleEvent(seq: 1, kind: ConsoleWire.EventKind.messageRevision, text: "新的\n两行", action: ConsoleWire.MessageRevision.edit, original: "旧的")
        XCTAssertEqual(try pieces([edit]), [.note([.init(verb: .messageEdited)]), .user("新的\n两行")])
        let recall = ConsoleEvent(seq: 1, kind: ConsoleWire.EventKind.messageRevision, action: "recall", original: "旧的")
        XCTAssertEqual(try pieces([recall]), [.note([.init(verb: .messageRecalled)])])
    }

    func testAttachmentsAndEarlierChat() throws {
        let message = ConsoleEvent(seq: 1, kind: ConsoleWire.EventKind.message, text: "看图")
        XCTAssertEqual(try pieces([message], files: ["/x/inbox/0123abcd45-a b.png"]), [.user("看图"), .note([.init(verb: .file, key: "a b.png")])])
        let carried = try XCTUnwrap(BotPrompt.carried([ConsoleChatItem(role: .user, kind: .message, text: "之前")], carry: .init(from: "Claude"))).text
        XCTAssertEqual(AgentSentText.parse(carried + "\n\n接着"), [.note([.init(verb: .carried)]), .user("接着")])
        let both = carried + "\n\n" + (try XCTUnwrap(BotPrompt.text(for: [press("approve", "pr#1")])))
        XCTAssertEqual(AgentSentText.parse(both)?.count, 2)
    }

    func testCardContextIsLeftOut() throws {
        let text = try XCTUnwrap(BotPrompt.text(for: [press("approve", "pr#1", plan: "p")]))
        let card = ConsolePlanCard(planID: "p", title: "计划", items: [ConsolePlanItem(key: "pr#1", summary: "合并")])
        let item = ConsoleChatItem(role: .claude, kind: .plan, text: "计划", plan: card, itemStates: [:])
        let context = try XCTUnwrap(BotPrompt.cardContext(for: [press("approve", "pr#1", plan: "p")], in: [item], joinedAt: .distantFuture))
        XCTAssertEqual(AgentSentText.parse(text + "\n\n" + context), AgentSentText.parse(text))
    }

    /// 差一点都当成用户自己打的。
    func testOrdinaryTextIsLeftAlone() {
        for text in ["[plan-action] 是什么意思？", "[plan-action] approve pr#1", "[plan-action] approve pr#1 plan=p\n顺便看看日志", "[plan-action] delete pr#1 plan=p",
                     " [plan-action] approve pr#1 plan=p", "请解释：\n[plan-action] approve pr#1 plan=p", "[plan-action] approve pr 1 plan=p", "[plan-answer] pr#1 plan=p",
                     "[message-recalled] 什么", "[Attached files, saved on this Mac]\n- 不是路径", "[TODO] 修一下", "普通的话", "",
                     "[plan-action] edit pr#1 plan=p\n\nNew wording for pr#2:\n```\nx\n```"] {
            XCTAssertNil(AgentSentText.parse(text), text)
            XCTAssertEqual(AgentSentText.headline(text), text)
        }
    }

    func testRecordsKeepTheOriginal() throws {
        let text = "[plan-action] approve pr#1 plan=p"
        let items = AgentTranscriptAssembler.attachResults([AgentTranscriptItem(id: "1", kind: .userText(text))])
        guard case .sent(let note)? = items.first?.kind else { return XCTFail("记录里也要换") }
        XCTAssertEqual(note.original, text)
        XCTAssertEqual(items.first?.plainText, "已批准：PR #1", "拷贝、读屏是看得懂的")
        XCTAssertEqual(items.first?.role, .user)
        XCTAssertTrue(try XCTUnwrap(items.first).isPrompt(text, files: []), "续接时照样对得上是哪一轮")
        XCTAssertEqual(AgentHistorySearchMatcher.searchableText(try XCTUnwrap(items.first)), "已批准：PR #1")
    }

    func testInterruptionsAreAStatus() {
        for (text, isStatus) in [("[Request interrupted by user]", true), ("[Request interrupted by user for tool use]", true), ("[Request interrupted by user] 为什么？", false)] {
            let kind = AgentTranscriptAssembler.attachResults([AgentTranscriptItem(id: "1", kind: .userText(text))]).first?.kind
            if case .status = kind { XCTAssertTrue(isStatus, text) } else { XCTAssertFalse(isStatus, text) }
        }
    }

    func testOneRowPerPressAndTheCardOpens() throws {
        var note = AgentSentNote(rows: [.init(verb: .approve, key: "a", plan: "p"), .init(verb: .skip, key: "b", plan: "p")], original: "原文")
        note.rows[0].card = .init(summary: "合并 #1", itemID: "m1")
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: [AgentTranscriptItem(id: "1", kind: .sent(note))]).rows, labels: .plain)
        let art = document.art.values.filter { $0.title.contains("已") }
        XCTAssertEqual(Set(art.compactMap(\.key)), ["card:m1", AgentTranscriptDocument.openKey("1")], "有卡片的点了跳过去，没有的展开原文")
        XCTAssertTrue(art.allSatisfy { $0.hint == "原文" })
        XCTAssertFalse(document.markdown.contains("plan-action"))
    }
}
