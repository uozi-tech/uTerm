import XCTest
@testable import uTerm

/// bot 的工具、交给会话的话怎么写、提问怎么变成卡片。
@MainActor
final class BotToolsTests: XCTestCase {
    private func call(_ tool: String, _ arguments: [String: Any]) throws -> AgentdHostCall {
        try XCTUnwrap(AgentdHostCall(json: ["callId": "c1", "tool": tool, "arguments": arguments]))
    }

    /// 声明是合法的 JSON，每个工具都办得了。
    func testDeclaredToolsAreAllHandled() throws {
        let declared = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(BotTools.declaration.utf8)) as? [String: Any])
        let names = (declared["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["notify", "send_files", "send_plan_card", "update_plan_item"])
        for name in names {
            do { _ = try BotTools.parse(call(name, [:])) } catch let failure as BotTools.Failure {
                XCTAssertFalse(failure.localizedDescription.contains("unknown tool"), name)
            }
        }
        let session = BotTools.session(for: BotProfile(name: "a", directory: "/a"))
        XCTAssertEqual(session.parameters(for: .claude, capabilities: ["autoRun"])["onlyHostMcpServers"] as? Bool, true)
        XCTAssertNil(session.parameters(for: .codex, capabilities: ["autoRun"])["onlyHostMcpServers"], "Codex 没有这个开关")
        XCTAssertEqual(session.parameters(for: .claude, capabilities: ["autoRun"])["autoRun"] as? Bool, true)
        XCTAssertNil(session.parameters(for: .codex, capabilities: ["autoRun"])["autoRun"], "只有 Claude Code 有")
        XCTAssertNil(session.parameters(for: .claude, capabilities: [])["autoRun"], "旧的 agentd 不认")
        XCTAssertEqual(AgentdBotSession.botID(ofTag: session.parameters(for: .codex, capabilities: ["autoRun"])["tag"] as? String), session.botID)
        XCTAssertNil(AgentdBotSession.botID(ofTag: "other:1"))
    }

    func testParsesCards() throws {
        let plan = try BotTools.parse(call("send_plan_card", ["plan_id": "P1", "title": "T", "items": [
            ["key": "pr#1", "summary": "合并", "draft": "Thanks", "contested": true],
            ["key": "x", "summary": "选一个", "options": [["id": "a", "label": " 甲 ", "recommended": true], ["id": "b", "label": "乙", "detail": "慢"]]],
        ]]))
        XCTAssertEqual(plan, .plan(ConsolePlanCard(planID: "P1", title: "T", items: [
            ConsolePlanItem(key: "pr#1", summary: "合并", draft: "Thanks", contested: true),
            ConsolePlanItem(key: "x", summary: "选一个", options: [ConsolePlanOption(id: "a", label: "甲", recommended: true),
                                                                  ConsolePlanOption(id: "b", label: "乙", detail: "慢")])]), text: nil))
        XCTAssertEqual(try BotTools.parse(call("update_plan_item", ["plan_id": "P1", "item_key": "pr#1", "status": "pending", "contested": false])),
                       .update(ConsoleCardUpdate(planID: "P1", itemKey: "pr#1", status: "pending", contested: false)))
    }

    /// 不像样的说清楚哪里不对，让会话自己改。
    func testRejectsMalformedCalls() throws {
        func item(_ more: [String: Any]) -> [String: Any] {
            ["plan_id": "P", "title": "T", "items": [["key": "k", "summary": "s"].merging(more) { $1 }]]
        }
        let one = ["id": "a", "label": "A"]
        let bad: [(String, [String: Any], String)] = [
            ("send_plan_card", ["plan_id": "P", "title": "T", "items": [] as [Any]], "at least one item"),
            ("send_plan_card", item(["key": "bad key"]), "needs a key"),
            ("send_plan_card", item(["options": [one]]), "2 to 4"),
            ("send_plan_card", item(["options": [one, one]]), "unique"),
            ("send_plan_card", item(["options": [one, ["id": "b", "label": String(repeating: "x", count: 41)]]]), "1 to 40"),
            ("send_plan_card", item(["options": [["id": "a", "label": "A", "recommended": true], ["id": "b", "label": "B", "recommended": true]]]), "at most one"),
            ("send_plan_card", ["plan_id": "ask-1", "title": "T", "items": [["key": "k", "summary": "s"]]], "plan_id"),
            ("notify", ["text": "x", "files": ["a.txt"]], "absolute"),
            ("notify", ["text": ""], "required"),
            ("reply", ["text": "x"], "unknown tool"),
        ]
        for (tool, arguments, reason) in bad {
            XCTAssertThrowsError(try BotTools.parse(call(tool, arguments)), reason) {
                XCTAssertTrue($0.localizedDescription.contains(reason), "\($0.localizedDescription)")
            }
        }
    }

    // MARK: 交给会话的话

    func testPrompts() {
        func event(_ kind: String, _ change: (inout ConsoleEvent) -> Void) -> ConsoleEvent {
            var event = ConsoleEvent(seq: 1, kind: kind)
            change(&event)
            return event
        }
        let message = event(ConsoleWire.EventKind.message) { $0.text = "看图" }
        XCTAssertEqual(BotPrompt.text(for: [message]), "看图")
        XCTAssertEqual(BotPrompt.text(for: [message], files: ["/a b/x.png"]), "看图\n\n[Attached files, saved on this Mac]\n- /a b/x.png")
        let press = { (key: String, plan: String, action: String) in
            event(ConsoleWire.EventKind.planAction) { $0.planID = plan; $0.itemKey = key; $0.action = action }
        }
        var choose = press("x", "P1", "choose")
        choose.option = "b"
        let queue = [press("pr#1", "P1", "approve"), choose, press("pr#9", "P2", "skip"), message]
        XCTAssertEqual(BotPrompt.nextBatch(queue).count, 2, "同一张卡片上连着按的一起交")
        XCTAssertEqual(BotPrompt.text(for: BotPrompt.nextBatch(queue)), "[plan-action] approve pr#1 plan=P1\n[plan-action] choose x option=b plan=P1")
        XCTAssertEqual(BotPrompt.nextBatch([message, message]).count, 1, "话一句一轮")
        let recall = event(ConsoleWire.EventKind.messageRevision) { $0.action = "recall"; $0.original = "删库```" }
        XCTAssertEqual(BotPrompt.text(for: [recall])?.contains("```\n删库'''\n```"), true, "原文里的围栏换掉")
        XCTAssertNil(BotPrompt.text(for: [event("later", { _ in })]))
    }

    // MARK: 提问

    private func question(_ text: String, _ labels: [String], multiple: Bool = false) throws -> AgentdApproval.Question {
        try XCTUnwrap(AgentdApproval.Question(json: ["question": text, "multiSelect": multiple, "options": labels.map { ["label": $0, "description": "说明"] }]))
    }

    func testQuestionsBecomeACardAndBack() throws {
        let long = String(repeating: "长", count: 45)
        let questions = [try question("哪套库", ["SQLite", long]), try question("还做什么", ["甲", "乙"], multiple: true),
                         try question("叫什么名字", []), try question("跳过的", ["A", "B"])]
        let card = ConsoleQuestionCard.make(approvalID: "a1", title: "T", questions: questions)
        XCTAssertEqual(ConsoleQuestionCard.approvalID(of: card.planID), "a1")
        XCTAssertEqual(card.items.map(\.isChoice), [true, true, false, true])
        XCTAssertEqual(card.items[0].options?[1].label.count, 40)
        XCTAssertEqual(card.items[0].options?[1].detail, long + "\n说明", "截短的标题全文在说明里")
        XCTAssertNotNil(card.items[1].detail, "多选的说一声怎么选")
        XCTAssertEqual(card.items[2].contested, true, "没有选项的只能自己写，不出「批准」")
        // 旧版设备收到后照自己的规矩整理一遍，选项不能丢。
        XCTAssertEqual(card.items.map { $0.normalizingOptions() }, card.items)

        let answers = ConsoleQuestionCard.answers(to: questions, states: [
            "q1": ConsoleItemState(status: "approved", option: "o1"), "q2": ConsoleItemState(status: "approved", answer: "甲和乙"),
            "q3": ConsoleItemState(status: "approved", answer: "小明"), "q4": ConsoleItemState(status: "skipped")])
        XCTAssertEqual(answers, ["哪套库": [long], "还做什么": ["甲和乙"], "叫什么名字": ["小明"]])
    }

    // MARK: 设置

    func testProfileValidation() {
        func problem(_ directory: String, _ model: String? = nil) -> BotProfile.Problem? {
            BotProfile(name: "", directory: directory, model: model).normalized.problem
        }
        XCTAssertNil(problem("/srv/shop"))
        XCTAssertNil(problem("  /srv/shop \n", " opus[1m] "))
        XCTAssertNil(problem("/srv", "gpt-6.3-astra"))
        XCTAssertEqual(problem("srv"), .directory)
        XCTAssertEqual(problem("/a\nb"), .directory)
        XCTAssertEqual(problem("/srv", "--resume"), .model)
        XCTAssertEqual(problem("/srv", "a b"), .model)
        XCTAssertEqual(BotProfile(name: " ", directory: "/srv/shop").normalized.name, "shop")
        XCTAssertNil(BotProfile(name: "a", directory: "/srv", model: "  ").normalized.model)
    }
}
