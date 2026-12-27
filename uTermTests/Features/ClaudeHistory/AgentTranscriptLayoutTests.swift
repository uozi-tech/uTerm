import AppKit
import XCTest
@testable import uTerm

/// 对话记录排成行：连续的工具调用折成一组（同 Claude Code Desktop）（纯函数）。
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
        var expanded: Set<String> = []
        XCTAssertEqual(layout.reveal("a", expanding: &expanded), "a")
        XCTAssertEqual(layout.reveal("unknown", expanding: &expanded), "unknown")
        XCTAssertEqual(expanded, [])
        XCTAssertEqual(layout.reveal("t2", expanding: &expanded), "t1")
        XCTAssertEqual(expanded, ["t1.group"])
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

    /// 增量重排（`update`）和整份重排一样：末尾长了字、接上一条、接上的工具调用并进前一组、中间改了一条。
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
            var updated = old
            let firstRow = updated.update(items: items, changedFrom: changedFrom)
            XCTAssertEqual(updated.rows, full.rows, "\(items.map(\.id))")
            XCTAssertLessThanOrEqual(firstRow, full.rows.count)
            XCTAssertEqual(Array(updated.rows.prefix(firstRow)), Array(old.rows.prefix(firstRow)), "重排之前的那些行不该变")
        }
    }

    // MARK: 收起过程

    private func mark(_ id: String, running: Bool = false, duration: TimeInterval? = 102) -> AgentTranscriptItem {
        AgentTranscriptItem(id: id, kind: .turn(AgentTurnMark(isRunning: running, duration: duration)))
    }

    private func shape(_ layout: AgentTranscriptLayout) -> [String] {
        layout.rows.map { row in
            switch row.entry {
            case .item(let item): item.id
            case .tools(let group): "组:" + group.id
            case .process(let process): (process.isFinished ? "过程(" : "做完(") + process.items.map(\.id).joined(separator: " ") + ")"
            }
        }
    }

    /// 一轮结束：整个过程连同中间说的话收成一行，最后的回答留在外面；出错的数得出来。
    func testFinishedTurnFoldsIntoOneLine() throws {
        let layout = AgentTranscriptLayout(items: [mark("m"), user("u"), answer("a1"), call("t1"), answer("a2"), call("t2", error: true), answer("a3")], folds: true)
        XCTAssertEqual(shape(layout), ["u", "过程(a1 t1 a2 t2)", "a3"])
        guard case .process(let process) = layout.rows[1].entry else { return XCTFail() }
        XCTAssertEqual(process.failed, 1)
        XCTAssertEqual(process.duration, 102)
        XCTAssertTrue(AgentProcessText.title(process).hasPrefix("处理了"))
        var expanded: Set<String> = []
        XCTAssertEqual(layout.reveal("t2", expanding: &expanded), "a1")
        XCTAssertEqual(expanded, [process.key])
        XCTAssertEqual(layout.process(slotID: process.slotID), process)
    }

    /// 进行中：话照常显示，做完的几步并成一句。
    func testRunningTurnFoldsOnlyWhatIsDone() {
        let items = [mark("m", running: true), user("u"), answer("a1"), call("t1"), call("t2", "Read"), answer("a2"), call("t3")]
        XCTAssertEqual(shape(AgentTranscriptLayout(items: items, folds: true)), ["u", "a1", "做完(t1 t2)", "a2", "做完(t3)"])
        XCTAssertEqual(AgentProcessText.summary([call("t1"), call("t2", "Read"), call("t3")]), "运行了 2 条命令，读取了 1 个文件")
    }

    /// 历史记录没有记号：按提问分轮；停在一步上的最后一轮不说「处理了」；最后一步之后没有话时，最后说的那句留在外面。
    func testHistoryFoldsByQuestion() {
        XCTAssertEqual(shape(AgentTranscriptLayout(items: [call("t0"), user("u1"), call("t1"), answer("a1"), user("u2"), answer("a2")], folds: true)),
                       ["过程(t0)", "u1", "过程(t1)", "a1", "u2", "a2"])
        XCTAssertEqual(shape(AgentTranscriptLayout(items: [user("u1"), answer("a1"), call("t1")], folds: true)), ["u1", "a1", "做完(t1)"])
        XCTAssertEqual(shape(AgentTranscriptLayout(items: [user("u1"), call("t0"), answer("a1"), call("t1"), user("u2")], folds: true)),
                       ["u1", "过程(t0 t1)", "a1", "u2"])
    }

    /// 增量重排和整份重排一样，展开的键不变：接着做、结束、接上新的一轮、用户中途插话。
    func testFoldedUpdateMatchesFullLayout() {
        let head = [user("h"), call("h1"), answer("h2")]
        let steps: [[AgentTranscriptItem]] = [
            head + [mark("m", running: true), user("u"), call("t1")],
            head + [mark("m", running: true), user("u"), call("t1"), call("t2")],
            head + [mark("m", running: true), user("u"), call("t1"), call("t2"), user("插话"), answer("a", text: "先说一句"), call("t3")],
            head + [mark("m"), user("u"), call("t1"), call("t2"), user("插话"), answer("a", text: "先说一句"), call("t3"), answer("b")],
            head + [mark("m"), user("u"), call("t1"), call("t2"), user("插话"), answer("a", text: "先说一句"), call("t3"), answer("b"), mark("n", running: true), user("v")],
        ]
        var layout = AgentTranscriptLayout(items: steps[0], folds: true)
        for (old, new) in zip(steps, steps.dropFirst()) {
            let changed = zip(old, new).prefix { $0 == $1 }.count
            let before = layout.rows
            let first = layout.update(items: new, changedFrom: changed)
            XCTAssertEqual(layout.rows, AgentTranscriptLayout(items: new, folds: true).rows)
            XCTAssertEqual(Array(layout.rows.prefix(first)), Array(before.prefix(first)))
        }
        XCTAssertEqual(shape(layout), ["h", "过程(h1)", "h2", "u", "过程(t1 t2 a t3)", "插话", "b", "v"])
    }
}
