import AppKit
import XCTest
@testable import uTerm

/// 对话记录排成行：连续的工具调用折成一组（同 Claude Code Desktop），换了说话的一方才多空一截（纯函数）。
final class AgentTranscriptLayoutTests: XCTestCase {
    private func call(_ id: String, _ name: String = "Bash", error: Bool = false) -> AgentTranscriptItem {
        let result = AgentToolResult(toolUseID: id, content: AgentClippedText("ok", limit: 100), isError: error, imageCount: 0)
        return AgentTranscriptItem(id: id, kind: .toolCall(AgentToolCall(toolUseID: id, name: name, summary: "ls", result: result)))
    }

    private func user(_ id: String) -> AgentTranscriptItem { AgentTranscriptItem(id: id, kind: .userText("hi")) }
    private func answer(_ id: String, text: String = "ok") -> AgentTranscriptItem {
        AgentTranscriptItem(id: id, kind: .assistantText(text))
    }

    private func group(_ row: AgentTranscriptLayout.Row) -> AgentToolGroup? {
        if case .tools(let group) = row.entry { return group }
        return nil
    }

    func testConsecutiveToolCallsFoldIntoOneRow() throws {
        let layout = AgentTranscriptLayout(items: [user("u"), answer("a1"), call("t1"), call("t2", "Read"), call("t3"), answer("a2")])
        XCTAssertEqual(layout.rows.map(\.id), ["u", "a1", "t1", "a2"])
        let tools = try XCTUnwrap(group(layout.rows[2]), "应折成一组")
        XCTAssertEqual(tools.items.map(\.id), ["t1", "t2", "t3"])
        XCTAssertEqual(tools.names, ["Bash", "Read"])
        XCTAssertEqual(tools.expansionKey, "t1.group")
    }

    func testSingleToolCallStaysItsOwnRow() {
        let layout = AgentTranscriptLayout(items: [answer("a1"), call("t1"), answer("a2")])
        XCTAssertEqual(layout.rows.map(\.id), ["a1", "t1", "a2"])
        XCTAssertNil(group(layout.rows[1]), "只有一次调用不折")
        var expanded: Set<String> = []
        XCTAssertEqual(layout.reveal("t1", expanding: &expanded), "t1")
        XCTAssertTrue(expanded.isEmpty)
    }

    /// 派出了子代理的调用单独一行，把前后两段隔开。
    func testUngroupableCallSplitsTheRun() {
        let items = [call("t1"), call("t2"), call("agent", "Agent"), call("t3"), call("t4")]
        let layout = AgentTranscriptLayout(items: items) { $0.name != "Agent" }
        XCTAssertEqual(layout.rows.map(\.id), ["t1", "agent", "t3"])
    }

    /// 搜索命中、往前加页时按消息找它所在的那一行；命中在折起来的组里就展开那一组。
    func testRowLookupForItemsInsideGroup() {
        let layout = AgentTranscriptLayout(items: [answer("a"), call("t1"), call("t2"), call("t3")])
        XCTAssertEqual(layout.rowID(for: "t3"), "t1")
        XCTAssertEqual(layout.rowID(for: "a"), "a")
        XCTAssertEqual(layout.rowID(for: "unknown"), "unknown")
        var expanded: Set<String> = []
        XCTAssertEqual(layout.reveal("t2", expanding: &expanded), "t1")
        XCTAssertEqual(expanded, ["t1.group"])
    }

    /// 工具调用算回答那一方：「回答 → 一组调用 → 回答」是同一方，中间不多空；第一行上面不空。
    /// 末尾整段排的那一段：从打开时那一页的第一条所在的行起；那一条并进了更早的组里就从那一组起。
    func testRunStartsTreatToolGroupsAsAssistant() {
        let layout = AgentTranscriptLayout(items: [user("u1"), answer("a1"), call("t1"), call("t2"), answer("a2"), user("u2")])
        XCTAssertEqual(layout.rows.filter(\.startsRun).map(\.id), ["u1", "a1", "u2"])
        XCTAssertEqual(layout.rows.filter(\.hasGapAbove).map(\.id), ["a1", "u2"])
    }

    func testGroupReportsErrors() {
        XCTAssertTrue(AgentToolGroup(items: [call("t1"), call("t2", error: true)]).hasError)
        XCTAssertFalse(AgentToolGroup(items: [call("t1"), call("t2")]).hasError)
    }

    /// 折起来那一行的摘要：第一行非空的字，最多 200 字。
    func testFirstLineSkipsBlankLinesAndCaps() {
        XCTAssertEqual(AgentClippedText("\n\nfirst\nsecond", limit: 100).firstLine, "first")
        XCTAssertEqual(AgentClippedText(String(repeating: "x", count: 5000), limit: 10_000).firstLine.count, 200)
    }

    func testToolSymbols() {
        XCTAssertEqual(AgentToolSymbol.systemImage(for: "Bash"), "terminal")
        XCTAssertEqual(AgentToolSymbol.systemImage(for: "shell"), "terminal")
        XCTAssertEqual(AgentToolSymbol.systemImage(for: "Read"), "doc.text")
        XCTAssertEqual(AgentToolSymbol.systemImage(for: "apply_patch"), "pencil")
        XCTAssertEqual(AgentToolSymbol.systemImage(for: "Grep"), "magnifyingglass")
        XCTAssertEqual(AgentToolSymbol.systemImage(for: "mcp__github__get_issue"), "puzzlepiece.extension")
        XCTAssertEqual(AgentToolSymbol.systemImage(for: "Whatever"), "wrench.and.screwdriver")
    }

    /// 增量重排（`updated`）和整份重排一样：末尾长了字、接上一条、接上的工具调用并进前一组、中间改了一条。
    func testIncrementalUpdateMatchesFullLayout() {
        let base = [user("u1"), answer("a1"), call("t1"), call("t2"), user("u2"), answer("a2")]
        let cases: [([AgentTranscriptItem], Int)] = [
            (base.dropLast() + [answer("a2", text: "ok, longer")], 5),
            (base + [call("t3")], 6),
            (Array(base.prefix(4)) + [call("t3")], 4),
            ([user("u1"), answer("a1", text: "changed")] + Array(base.dropFirst(2)), 1),
            (Array(base.prefix(3)), 3),
        ]
        let old = AgentTranscriptLayout(items: base)
        for (items, changedFrom) in cases {
            let full = AgentTranscriptLayout(items: items)
            let updated = old.updated(items: items, changedFrom: changedFrom)
            XCTAssertEqual(updated.layout.rows, full.rows, "\(items.map(\.id))")
            XCTAssertLessThanOrEqual(updated.firstRow, full.rows.count)
            XCTAssertEqual(Array(updated.layout.rows.prefix(updated.firstRow)), Array(old.rows.prefix(updated.firstRow)),
                           "重排之前的那些行不该变")
        }
    }
}
