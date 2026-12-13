import XCTest
@testable import uTerm

/// 会话记录拼成一篇 Markdown（Metal 渲染用，`AgentTranscriptDocument`）：每一行在源码里的字节区间对得上、
/// 展开一行只换那一段、其余区间跟着挪，拼出来的 Markdown 不让一行的标记漏到下一行（纯函数）。
final class AgentTranscriptDocumentTests: XCTestCase {
    private func call(_ id: String, _ name: String = "Bash", summary: String = "ls -la", output: String = "file1\nfile2",
                      error: Bool = false) -> AgentTranscriptItem {
        let result = AgentToolResult(toolUseID: id, content: AgentClippedText(output, limit: 10_000), isError: error, imageCount: 0)
        return AgentTranscriptItem(id: id, kind: .toolCall(AgentToolCall(toolUseID: id, name: name, summary: summary, result: result)))
    }

    private func user(_ id: String, _ text: String = "帮我看看") -> AgentTranscriptItem {
        AgentTranscriptItem(id: id, kind: .userText(text))
    }

    private func answer(_ id: String, _ text: String = "好的。") -> AgentTranscriptItem {
        AgentTranscriptItem(id: id, kind: .assistantText(text))
    }

    private func bytes(_ document: AgentTranscriptDocument, _ range: Range<Int>) -> String {
        let utf8 = Array(document.markdown.utf8)
        return String(decoding: utf8[range], as: UTF8.self)
    }

    private func sampleLayout() -> AgentTranscriptLayout {
        AgentTranscriptLayout(items: [
            user("u1", "第一句话\n第二行"),
            answer("a1", "## 标题\n\n正文 **加粗**，含中文与 emoji 🙂。"),
            call("t1"),
            call("t2", "Read", summary: "/tmp/a.swift"),
            answer("a2", "收尾。"),
            AgentTranscriptItem(id: "th", kind: .thinking(AgentClippedText("先想一想\n再想一想", limit: 1000))),
            call("t3", summary: "make test", error: true),
        ])
    }

    func testRangesTileTheDocumentAndMapBackToRows() throws {
        let layout = sampleLayout()
        let document = AgentTranscriptDocument(rows: layout.rows)
        XCTAssertEqual(document.rowIDs, layout.rows.map(\.id))
        XCTAssertEqual(document.byteCount, document.markdown.utf8.count)
        var expectedStart = 0
        for row in layout.rows {
            let range = try XCTUnwrap(document.range(ofRow: row.id))
            XCTAssertEqual(range.lowerBound, expectedStart, "区间首尾相接：\(row.id)")
            XCTAssertEqual(document.rowID(atByte: range.lowerBound), row.id)
            XCTAssertEqual(document.rowID(atByte: range.upperBound - 1), row.id)
            XCTAssertTrue(bytes(document, range).hasSuffix("\n\n"), "每一段后面空一行：\(row.id)")
            expectedStart = range.upperBound
        }
        XCTAssertEqual(expectedStart, document.byteCount)
        XCTAssertNil(document.rowID(atByte: document.byteCount))
        XCTAssertNil(document.rowID(atByte: -1))
    }

    func testRowsAreWrittenAsMarkdown() throws {
        let layout = sampleLayout()
        let document = AgentTranscriptDocument(rows: layout.rows)
        let user = bytes(document, try XCTUnwrap(document.range(ofRow: "u1")))
        XCTAssertEqual(user, "> 第一句话\n> 第二行\n\n", "你说的话放进引用块")
        let prose = bytes(document, try XCTUnwrap(document.range(ofRow: "a1")))
        XCTAssertEqual(prose, "## 标题\n\n正文 **加粗**，含中文与 emoji 🙂。\n\n", "回答原文照放")
        // 工具组、出错的调用、思考：一行一张宿主画的行内图，替代文字是这一行的字，地址查得到画什么。
        let group = bytes(document, try XCTUnwrap(document.range(ofRow: "t1")))
        let groupArt = try art(in: group, of: document)
        XCTAssertEqual(groupArt.key, "t1.group")
        XCTAssertEqual(groupArt.symbol, "square.stack.3d.up")
        XCTAssertTrue(group.hasPrefix("![2 次工具调用"), group)
        let failed = try art(in: bytes(document, try XCTUnwrap(document.range(ofRow: "t3"))), of: document)
        XCTAssertTrue(failed.isError, "出错的调用标出来")
        XCTAssertTrue(failed.plainText.hasSuffix(" · 出错"), failed.plainText)
        let thinking = bytes(document, try XCTUnwrap(document.range(ofRow: "th")))
        XCTAssertTrue(thinking.hasPrefix("![思考 · 先想一想](uterm-art:"), thinking)
        XCTAssertEqual(try art(in: thinking, of: document).key, "th.open")
    }

    /// 一段里第一张行内图画什么。
    private func art(in markdown: String, of document: AgentTranscriptDocument) throws -> AgentTranscriptArt {
        let start = try XCTUnwrap(markdown.range(of: "](uterm-art:"))
        let end = try XCTUnwrap(markdown[start.upperBound...].firstIndex(of: ")"))
        let address = "uterm-art:" + markdown[start.upperBound..<end]
        return try XCTUnwrap(document.art(forAddress: address), address)
    }

    /// 长输出先给前 6 行，下面「显示全部（N 字）」，点了给全部；命令前面带 `$`。
    func testLongOutputShowsAPreviewThenAll() throws {
        let long = (1...40).map { "line \($0)" }.joined(separator: "\n")
        var document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: [call("t1", summary: "make", output: long)]).rows)
        let open = try XCTUnwrap(document.toggle("t1.open")).text
        XCTAssertTrue(open.contains("```\n$ make\n```"), "命令前面带 $：\(open)")
        XCTAssertTrue(open.contains("line 6\n```"), "先给前 6 行：\(open)")
        XCTAssertFalse(open.contains("line 7"), open)
        let showAll = try art(in: String(open[try XCTUnwrap(open.range(of: "![显示全部")).lowerBound...]), of: document)
        XCTAssertEqual(showAll.key, "t1.full")
        XCTAssertEqual(showAll.kind, .action)
        let all = try XCTUnwrap(document.toggle("t1.full")).text
        XCTAssertTrue(all.contains("line 40\n```"), all)
        XCTAssertFalse(all.contains("![显示全部"), all)
    }

    /// 计划展开成清单（一步一张图），派子代理的调用下面有入口、点了打开那份记录。
    func testPlanChecklistAndSubagentEntry() throws {
        let plan = AgentTranscriptItem(id: "p1", kind: .toolCall(AgentToolCall(
            toolUseID: "p1", name: "update_steps", summary: "1/3 · 部署", result: nil, input: "✓ 改配置\n▸ 部署\n○ 核验")))
        let spawn = call("s1", "Agent", summary: "看看测试")
        // 中间隔一句回答，两次调用不归成一组。
        var document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: [plan, answer("a1"), spawn]).rows,
                                               subagents: ["s1": "general · 12 KB"])
        let open = try XCTUnwrap(document.toggle("p1.open")).text
        let steps = open.components(separatedBy: "](uterm-art:").dropFirst().compactMap { tail -> AgentTranscriptArt? in
            guard let end = tail.firstIndex(of: ")") else { return nil }
            return document.art(forAddress: "uterm-art:" + tail[..<end])
        }.filter { if case .step = $0.kind { true } else { false } }
        XCTAssertEqual(steps.map(\.title), ["改配置", "部署", "核验"])
        XCTAssertEqual(steps.map(\.symbol), ["checkmark.circle.fill", "circle.inset.filled", "circle"])

        let row = bytes(document, try XCTUnwrap(document.range(ofRow: "s1")))
        let entry = try art(in: String(row[try XCTUnwrap(row.range(of: "![查看子代理的记录")).lowerBound...]), of: document)
        XCTAssertEqual(entry.kind, .entry)
        XCTAssertEqual(entry.subtitle, "general · 12 KB")
        XCTAssertEqual(entry.key.flatMap(AgentTranscriptDocument.subagentItemID(fromKey:)), "s1")
        XCTAssertNil(document.toggle(try XCTUnwrap(entry.key)), "入口不是展开")
    }

    func testRowPlainTextForCopy() {
        let document = AgentTranscriptDocument(rows: sampleLayout().rows)
        XCTAssertEqual(document.plainText(ofRow: "u1"), "第一句话\n第二行")
        XCTAssertEqual(document.plainText(ofRow: "t1"), "Bash ls -la\nfile1\nfile2\n\nRead /tmp/a.swift\nfile1\nfile2",
                       "工具组是每次调用的接起来")
        XCTAssertNil(document.plainText(ofRow: "nope"))
    }

    func testSameArtHasTheSameAddress() {
        let a = AgentTranscriptArt(symbol: "terminal", title: "运行命令", subtitle: "ls", key: "t1.open")
        XCTAssertEqual(a.id, AgentTranscriptArt(symbol: "terminal", title: "运行命令", subtitle: "ls", key: "t1.open").id)
        var open = a
        open.isOpen = true
        XCTAssertNotEqual(a.id, open.id, "展开着的箭头不同，是另一张图")
        XCTAssertTrue(a.id.allSatisfy { $0.isHexDigit }, a.id)
    }

    func testToggleReplacesOnlyThatRowAndShiftsTheRest() throws {
        let layout = sampleLayout()
        var document = AgentTranscriptDocument(rows: layout.rows)
        let before = document.markdown
        let groupRange = try XCTUnwrap(document.range(ofRow: "t1"))
        let after = try XCTUnwrap(document.range(ofRow: "a2"))
        let edit = try XCTUnwrap(document.toggle("t1.group"))
        XCTAssertEqual(edit.start, groupRange.lowerBound)
        XCTAssertEqual(edit.end, groupRange.upperBound)
        XCTAssertTrue(try art(in: edit.text, of: document).isOpen, "展开后箭头朝下：\(edit.text)")
        XCTAssertTrue(edit.text.contains("\n- ![读取"), "展开成列表，每次调用一项：\(edit.text)")

        // 把这段换上去，得到的就是展开后的整篇。
        var bytesBefore = Array(before.utf8)
        bytesBefore.replaceSubrange(edit.start..<edit.end, with: Array(edit.text.utf8))
        XCTAssertEqual(String(decoding: bytesBefore, as: UTF8.self), document.markdown)

        let delta = edit.text.utf8.count - (edit.end - edit.start)
        XCTAssertEqual(document.range(ofRow: "a2"), (after.lowerBound + delta)..<(after.upperBound + delta), "后面的行跟着挪")
        XCTAssertEqual(document.range(ofRow: "u1"), AgentTranscriptDocument(rows: layout.rows).range(ofRow: "u1"), "前面的行不动")
        XCTAssertEqual(bytes(document, try XCTUnwrap(document.range(ofRow: "a2"))), "收尾。\n\n")

        // 组里的一次调用还能再展开：还是只换这一组那一段，内容是代码块。
        let inner = try XCTUnwrap(document.toggle("t2.open"))
        XCTAssertEqual(inner.start, groupRange.lowerBound)
        XCTAssertTrue(inner.text.contains("\n  ```\n  /tmp/a.swift"), "列表项里的代码块缩进两格：\(inner.text)")
        XCTAssertEqual(document.expanded, ["t1.group", "t2.open"])

        // 收起来回到原样（组里那一项的展开留着，但看不见）。
        _ = try XCTUnwrap(document.toggle("t1.group"))
        XCTAssertEqual(document.markdown, before)
        XCTAssertNil(document.toggle("nope.open"), "不认识的键")
    }

    func testExpandedToolShowsCommandAndResultInAFence() throws {
        let layout = AgentTranscriptLayout(items: [call("t1", output: "has ``` inside")])
        var document = AgentTranscriptDocument(rows: layout.rows)
        let edit = try XCTUnwrap(document.toggle("t1.open"))
        XCTAssertTrue(edit.text.contains("\n\n```\n$ ls -la\n```"), "命令一块、前面带 $：\(edit.text)")
        XCTAssertTrue(edit.text.contains("\n\n````\nhas ``` inside\n````"), "结果一块，围栏比内容里的反引号长：\(edit.text)")
    }

    func testRebuildKeepsExpansion() {
        let layout = sampleLayout()
        var document = AgentTranscriptDocument(rows: layout.rows)
        _ = document.toggle("th.open")
        let rebuilt = AgentTranscriptDocument(rows: layout.rows, expanded: document.expanded)
        XCTAssertEqual(rebuilt.markdown, document.markdown)
        XCTAssertTrue(rebuilt.markdown.contains("> 先想一想\n> 再想一想"), "展开的思考是引用块")
        XCTAssertEqual(AgentTranscriptMarkup.quote("a\n\nb"), "> a\n> \n> b", "空行也留在引用里")
    }

    func testUnclosedFenceDoesNotSwallowLaterRows() {
        let layout = AgentTranscriptLayout(items: [answer("a1", "看这段：\n```swift\nlet x = 1"), answer("a2", "后面一条")])
        let document = AgentTranscriptDocument(rows: layout.rows)
        XCTAssertTrue(document.markdown.hasPrefix("看这段：\n```swift\nlet x = 1\n```\n\n后面一条"), document.markdown)
        XCTAssertEqual(AgentTranscriptMarkup.closingFences("~~~~\nx\n~~~~"), "~~~~\nx\n~~~~", "关好了的不动")
        XCTAssertEqual(AgentTranscriptMarkup.closingFences("````\nx\n```"), "````\nx\n```\n````", "比开头短的不算收尾")
        XCTAssertEqual(AgentTranscriptMarkup.closingFences("``` not a ` fence"), "``` not a ` fence", "信息串里有反引号的不是围栏")
    }

    func testPlainTextIsEscaped() {
        XCTAssertEqual(AgentTranscriptMarkup.escaped("a*b_[c](d) <e> 1. #"), "a\\*b\\_\\[c\\]\\(d\\) \\<e\\> 1\\. \\#")
        XCTAssertEqual(AgentTranscriptMarkup.escaped("中文，不动"), "中文，不动")
        XCTAssertEqual(AgentTranscriptMarkup.codeSpan("a`b"), "``a`b``")
        XCTAssertEqual(AgentTranscriptMarkup.codeSpan("`x"), "`` `x ``")
    }

    func testExpansionLinksRoundTrip() {
        for key in ["t1.open", "a b/c?.group", "msg_01:2.open"] {
            let link = AgentTranscriptDocument.link(forKey: key)
            XCTAssertTrue(link.hasPrefix("uterm://expand/"))
            XCTAssertFalse(link.contains(" "), link)
            XCTAssertEqual(AgentTranscriptDocument.expansionKey(fromLink: link), key)
        }
        XCTAssertNil(AgentTranscriptDocument.expansionKey(fromLink: "https://example.com"))
    }
}
