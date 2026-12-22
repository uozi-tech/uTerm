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

    /// 记录最上、最下那一行（读取中、加载更早 / 更晚）：在所有行的前后，不算任何一行；换它们只换那一段，行的区间跟着挪。
    func testEdgesSitAroundTheRowsAndChangeOnTheirOwn() throws {
        let layout = sampleLayout()
        let earlier = AgentTranscriptArt(kind: .edge, symbol: "arrow.up", title: "加载更早的消息",
                                         key: AgentTranscriptDocument.earlierKey)
        var document = AgentTranscriptDocument(rows: layout.rows, edges: .init(top: earlier))
        XCTAssertTrue(document.markdown.hasPrefix("![加载更早的消息](uterm-art:\(earlier.id))\n\n"), document.markdown)
        XCTAssertEqual(document.art(forAddress: "uterm-art:\(earlier.id)"), earlier)
        XCTAssertEqual(document.byteCount, document.markdown.utf8.count)
        let first = try XCTUnwrap(document.range(ofRow: "u1"))
        XCTAssertGreaterThan(first.lowerBound, 0, "第一行排在顶上那一行后面")
        XCTAssertNil(document.rowID(atByte: 0), "顶上那一行不是哪一条消息")
        XCTAssertEqual(document.rowID(atByte: first.lowerBound), "u1")
        XCTAssertEqual(bytes(document, try XCTUnwrap(document.range(ofRow: "a2"))), "收尾。\n\n")

        // 读取中 → 顶上换成省略号、底下加「加载更晚」：按给的顺序换上去，得到的就是新的整篇。
        let loading = AgentTranscriptArt(kind: .edge, symbol: "", title: "")
        let later = AgentTranscriptArt(kind: .edge, symbol: "arrow.down", title: "加载更晚的消息",
                                       key: AgentTranscriptDocument.laterKey)
        var source = Array(document.markdown.utf8)
        let edits = document.setEdges(.init(top: loading, bottom: later))
        XCTAssertEqual(edits.count, 2)
        for edit in edits { source.replaceSubrange(edit.start..<edit.end, with: Array(edit.text.utf8)) }
        XCTAssertEqual(String(decoding: source, as: UTF8.self), document.markdown)
        XCTAssertEqual(document.markdown,
                       AgentTranscriptDocument(rows: layout.rows, edges: .init(top: loading, bottom: later)).markdown)
        XCTAssertEqual(bytes(document, try XCTUnwrap(document.range(ofRow: "a2"))), "收尾。\n\n", "行的区间跟着挪")
        XCTAssertTrue(document.setEdges(.init(top: loading, bottom: later)).isEmpty, "没变不换")

        // 展开一行照旧只换那一行（位置算上顶上那一行）。
        let edit = try XCTUnwrap(document.toggle("t1.group"))
        source.replaceSubrange(edit.start..<edit.end, with: Array(edit.text.utf8))
        XCTAssertEqual(String(decoding: source, as: UTF8.self), document.markdown)

        // 读到头了：顶上那一行没了。
        for edit in document.setEdges(.init(bottom: later)) {
            source.replaceSubrange(edit.start..<edit.end, with: Array(edit.text.utf8))
        }
        XCTAssertEqual(String(decoding: source, as: UTF8.self), document.markdown)
        XCTAssertEqual(document.range(ofRow: "u1")?.lowerBound, 0)
    }

    /// 搜索命中的那一条：单条的是它那一行；在工具组里的，组展开后是它那一项（收着时是整组那一行）。
    func testItemRangesForHighlighting() throws {
        let layout = sampleLayout()
        var document = AgentTranscriptDocument(rows: layout.rows)
        XCTAssertEqual(document.range(ofItem: "a1"), document.range(ofRow: "a1"))
        XCTAssertEqual(document.range(ofItem: "t2"), document.range(ofRow: "t1"), "组收着：整组那一行")
        XCTAssertNil(document.range(ofItem: "nope"))

        _ = try XCTUnwrap(document.toggle("t1.group"))
        let row = try XCTUnwrap(document.range(ofRow: "t1"))
        let second = try XCTUnwrap(document.range(ofItem: "t2"))
        XCTAssertTrue(row.contains(second.lowerBound) && second.upperBound <= row.upperBound)
        XCTAssertTrue(bytes(document, second).hasPrefix("- ![读取"), "是第二项那一行：\(bytes(document, second))")
        let first = try XCTUnwrap(document.range(ofItem: "t1"))
        XCTAssertLessThan(first.upperBound, second.lowerBound)
        XCTAssertTrue(bytes(document, first).hasPrefix("- !["))
    }

    /// 读屏（VoiceOver）的各项：按文档顺序；你说的话带「你」、消息去掉 Markdown 标记；工具行是展开三角，
    /// 展开后多出它的内容、三角报已展开，前后各项的编号不变（读屏焦点留在原处）；顶上、底下那一行是按钮。
    func testAccessibilityEntriesFollowTheDocument() throws {
        let layout = sampleLayout()
        let earlier = AgentTranscriptArt(kind: .edge, symbol: "arrow.up", title: "加载更早的消息",
                                         key: AgentTranscriptDocument.earlierKey)
        var document = AgentTranscriptDocument(rows: layout.rows, edges: .init(top: earlier))
        let before = document.accessibilityEntries()
        XCTAssertEqual(before.first?.role, .button)
        XCTAssertEqual(before.first?.key, AgentTranscriptDocument.earlierKey)
        let you = try XCTUnwrap(before.first { $0.label == "你" })
        XCTAssertEqual(you.role, .text)
        XCTAssertEqual(you.text, "第一句话\n第二行")
        XCTAssertEqual(you.range, document.range(ofRow: "u1"))
        let answer = try XCTUnwrap(before.first { $0.text.contains("加粗") })
        XCTAssertFalse(answer.text.contains("**"), "消息去掉了 Markdown 标记：\(answer.text)")
        let group = try XCTUnwrap(before.first { $0.key == "t1.group" })
        XCTAssertEqual(group.role, .disclosure(isOpen: false))
        XCTAssertEqual(before.filter { $0.range == document.range(ofRow: "t1") }.count, 1, "组收着只有一行")
        let failed = try XCTUnwrap(before.last { $0.key == "t3.open" })
        XCTAssertTrue(failed.text.contains("出错"), "出错的工具行念出「出错」：\(failed.text)")
        // 每一项都落在文档里，按顺序。
        for (earlierEntry, later) in zip(before, before.dropFirst()) {
            XCTAssertLessThanOrEqual(earlierEntry.range.lowerBound, later.range.lowerBound)
        }

        _ = try XCTUnwrap(document.toggle("t1.group"))
        let opened = document.accessibilityEntries()
        XCTAssertEqual(opened.first { $0.key == "t1.group" }?.role, .disclosure(isOpen: true))
        XCTAssertEqual(opened.first { $0.key == "t1.group" }?.id, group.id, "同一行还是同一个编号")
        XCTAssertEqual(opened.first { $0.label == "你" }?.id, you.id)
        let second = try XCTUnwrap(opened.first { $0.key == "t2.open" })
        XCTAssertEqual(second.range, document.range(ofItem: "t2"), "组里的一项定位到它那一项")
        _ = try XCTUnwrap(document.toggle("t2.open"))
        let detail = document.accessibilityEntries()
        XCTAssertTrue(detail.contains { $0.role == .text && $0.text.contains("file1") && $0.range == document.range(ofItem: "t2") },
                      "展开的结果念得到：\(detail.map(\.text))")
    }

    /// 命令（`/review`）同你说的话放进气泡：一行的是行内代码、按它量的贴身宽；几行的是代码块、一栏宽；
    /// 没有量字的地方（宽度 0）照旧放进引用块。
    func testCommandSitsInTheBubble() {
        let rows = AgentTranscriptLayout(items: [
            AgentTranscriptItem(id: "c1", kind: .command("/review")),
            AgentTranscriptItem(id: "c2", kind: .command("make\ntest")),
        ]).rows
        var labels = AgentTranscriptDocument.Labels.plain
        labels.codeBubbleWidth = { _ in 72 }
        labels.bubbleWidth = { _ in 4000 }
        let markdown = AgentTranscriptDocument(rows: rows, labels: labels).markdown
        XCTAssertTrue(markdown.contains("> [!uterm-you-72]\n> `/review`\n\n"), markdown)
        XCTAssertTrue(markdown.contains("> [!uterm-you-4000]\n> ```\n> make\n> test\n> ```"), markdown)
        let plain = AgentTranscriptDocument(rows: rows).markdown
        XCTAssertTrue(plain.hasPrefix("> ```\n> /review\n> ```"), plain)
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

    /// 往前接一页时按哪里留住读者：开头和新的一页一样的那一截（同一行说话人、一样的话）不能用，要到第一处不同；
    /// 不是往前接的（末尾接了一条、一条都没变）没有。
    func testPrependAnchorSkipsTheOpeningBothPagesShare() throws {
        func document(_ items: [AgentTranscriptItem]) -> AgentTranscriptDocument {
            AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items).rows, labels: .plain)
        }
        func turn(_ id: String, _ text: String) -> [AgentTranscriptItem] {
            [AgentTranscriptItem(id: id + ".speaker", kind: .speaker(.init(text: "Claude  10:00", symbol: "sparkles"))),
             AgentTranscriptItem(id: id, kind: .assistantText(text))]
        }
        let shown = document(turn("b", "第二条") + turn("c", "第三条"))
        let longer = document(turn("a", "第一条") + turn("b", "第二条") + turn("c", "第三条"))
        let anchor = try XCTUnwrap(shown.anchor(whenBecoming: longer))
        XCTAssertEqual(shown.rowID(atByte: anchor), "b", "说话人那一行两页一样，要落在后面的正文上")
        XCTAssertNil(shown.anchor(whenBecoming: shown))
        XCTAssertNil(shown.anchor(whenBecoming: document(turn("b", "第二条") + turn("c", "第三条") + turn("d", "第四条"))))
    }

    /// 往前接一页：末尾一样的那些行照搬旧的一篇，和整篇重写的一样（原文、位置、键、读屏项、行内图）；接上来的工具调用并进了
    /// 原来的第一组、展开状态变了的照写新的。
    func testPrependReusesRowsAndMatchesARewrite() {
        let shown = [call("t1"), call("t2"), user("u1"), answer("a1", "第一段\n\n- 项"), call("t3"), user("u2"), answer("a2", "末尾")]
        let edges = AgentTranscriptDocument.Edges(top: AgentTranscriptArt(kind: .edge, symbol: "arrow.up", title: "更早",
                                                                          key: AgentTranscriptDocument.earlierKey))
        var labels = AgentTranscriptDocument.Labels.plain
        labels.bubbleWidth = { $0.utf8.count * 7 }
        func document(_ items: [AgentTranscriptItem], expanded: Set<String>, reusing old: AgentTranscriptDocument? = nil) -> AgentTranscriptDocument {
            AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items).rows, expanded: expanded, labels: labels,
                                    edges: edges, reusing: old)
        }
        let earlier = [user("u0"), answer("a0", "更早的"), call("t0")]
        for expanded: Set<String> in [[], ["t3.open", "t1.group", "t0.group"]] {
            for items in [earlier + shown, Array(shown.dropFirst(3)), shown, [answer("x", "全换了")]] {
                let old = document(shown, expanded: ["t3.open", "t1.group", "t0.group"])
                var reused = document(items, expanded: expanded, reusing: old)
                var rewritten = document(items, expanded: expanded)
                XCTAssertEqual(reused.markdown, rewritten.markdown)
                XCTAssertEqual(reused.byteCount, rewritten.byteCount)
                XCTAssertEqual(reused.accessibilityEntries(), rewritten.accessibilityEntries())
                for item in items {
                    XCTAssertEqual(reused.range(ofItem: item.id), rewritten.range(ofItem: item.id), item.id)
                    XCTAssertEqual(reused.bubbleBox(ofItem: item.id)?.frame(CGRect(x: 0, y: 0, width: 600, height: 40)),
                                   rewritten.bubbleBox(ofItem: item.id)?.frame(CGRect(x: 0, y: 0, width: 600, height: 40)))
                }
                for (id, art) in rewritten.art { XCTAssertEqual(reused.art[id], art) }
                XCTAssertEqual(reused.toggle("t3.open"), rewritten.toggle("t3.open"), "照搬的行也收得起、展得开")
                XCTAssertEqual(reused.markdown, rewritten.markdown)
            }
        }
    }

    /// 增量：接上一条、末尾那条长了字、末尾那条换了样子，都只换从第一处不同那一行到最后；换完和整篇重拼一样，
    /// 位置、键、读屏项都对得上。一样的条目不换。
    func testUpdateRewritesOnlyFromTheFirstChangedRow() throws {
        let edges = AgentTranscriptDocument.Edges(top: AgentTranscriptArt(kind: .edge, symbol: "arrow.up", title: "更早",
                                                                          key: AgentTranscriptDocument.earlierKey))
        var items = [user("u1"), answer("a1", "第一段"), call("t1"), user("u2"), answer("a2", "流")]
        var document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items).rows, expanded: ["t1.open"], edges: edges)
        var source = document.markdown
        func apply(_ items: [AgentTranscriptItem]) throws -> (edit: AgentTranscriptDocument.Edit, firstRow: Int) {
            let change = try XCTUnwrap(document.update(rows: AgentTranscriptLayout(items: items).rows))
            var bytes = Array(source.utf8)
            bytes.replaceSubrange(change.edit.start..<change.edit.end, with: Array(change.edit.text.utf8))
            source = String(decoding: bytes, as: UTF8.self)
            var rebuilt = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items).rows, expanded: ["t1.open"],
                                                  edges: edges)
            XCTAssertEqual(source, rebuilt.markdown, "换完和整篇重拼的不一样")
            XCTAssertEqual(document.markdown, rebuilt.markdown)
            XCTAssertEqual(document.accessibilityEntries(), rebuilt.accessibilityEntries())
            for item in items { XCTAssertEqual(document.range(ofItem: item.id), rebuilt.range(ofItem: item.id), item.id) }
            return change
        }

        // 末尾那条长了字：只换最后一行。
        items[4] = answer("a2", "流式多了几个字")
        var change = try apply(items)
        XCTAssertEqual(change.firstRow, 4)
        XCTAssertEqual(change.edit.start + change.edit.text.utf8.count, source.utf8.count, "最后一行一直换到末尾")
        // 长到第二段：前面没变的几行不再交给核心。
        items[4] = answer("a2", "流式多了几个字\n\n第二段")
        change = try apply(items)
        XCTAssertFalse(change.edit.text.contains("流式"), "没变的那一行又交了一遍：\(change.edit.text)")
        // 接上一条：从新的那一行起。
        items.append(call("t2"))
        change = try apply(items)
        XCTAssertEqual(change.firstRow, 5)
        XCTAssertEqual(change.edit.start, change.edit.end, "只是接在后面")
        // 展开状态照旧（t1 还展开着）、后面那条换了样子之后还能展开收起。
        XCTAssertTrue(document.expanded.contains("t1.open"))
        let toggled = try XCTUnwrap(document.toggle("t2.open"))
        var bytes = Array(source.utf8)
        bytes.replaceSubrange(toggled.start..<toggled.end, with: Array(toggled.text.utf8))
        source = String(decoding: bytes, as: UTF8.self)
        XCTAssertEqual(source, document.markdown)
        XCTAssertNil(document.update(rows: AgentTranscriptLayout(items: items).rows), "没变的不换")
    }

    /// 槽（`.slot`）写成一段占位；单独成段、替代文字是空的（拷不出东西）。
    func testSlotIsAPlaceholderParagraph() {
        let layout = AgentTranscriptLayout(items: [answer("a1", "上面"), AgentTranscriptItem(id: "s", kind: .slot("tool:1")),
                                                   answer("a2", "下面")])
        var document = AgentTranscriptDocument(rows: layout.rows)
        XCTAssertTrue(document.markdown.contains("\n\n![](uterm-slot:tool%3A1)\n\n"), document.markdown)
        XCTAssertEqual(MarkdownSlotIndex(source: document.markdown).entries.map(\.id), ["tool:1"])
        XCTAssertFalse(document.accessibilityEntries().contains { $0.text.contains("uterm-slot") })
    }

    /// 一条的槽换成另一个编号、地址开头一样：换上去的是整条地址（切在地址中间的话，宿主认不出换上来的是哪个槽）。
    func testEditNeverSplitsASlotAddress() throws {
        func rows(_ slot: String) -> [AgentTranscriptLayout.Row] {
            AgentTranscriptLayout(items: [answer("a", "上面"), AgentTranscriptItem(id: "s", kind: .slot(slot))]).rows
        }
        var document = AgentTranscriptDocument(rows: rows("tool:1"))
        var index = MarkdownSlotIndex(source: document.markdown)
        let edit = try XCTUnwrap(document.update(rows: rows("tool:12"))).edit
        index.replace(start: edit.start, end: edit.end, with: edit.text)
        XCTAssertEqual(index, MarkdownSlotIndex(source: document.markdown))
        XCTAssertEqual(index.entries.map(\.id), ["tool:12"])
    }

    /// 一开始就展开（`startsOpen`）的调用：写出来就是展开的；收起后不论是只重写那几行（`update`）还是整份重建
    /// （带着 `closed`），都不再弹开；再展开照常。
    func testStartsOpenCallStaysClosedOnceCollapsed() throws {
        var call = AgentToolCall(toolUseID: "c1", name: "run_command", summary: "make test",
                                 result: AgentToolResult(toolUseID: "c1", content: AgentClippedText("FAILED OUTPUT", limit: 1000),
                                                         isError: true, imageCount: 0))
        call.startsOpen = true
        func rows(_ question: String) -> [AgentTranscriptLayout.Row] {
            AgentTranscriptLayout(items: [AgentTranscriptItem(id: "u", kind: .userText(question)),
                                          AgentTranscriptItem(id: "t", kind: .toolCall(call)),
                                          AgentTranscriptItem(id: "a", kind: .assistantText("答"))]) { _ in false }.rows
        }
        var document = AgentTranscriptDocument(rows: rows("问"))
        XCTAssertTrue(document.markdown.contains("FAILED OUTPUT"), "一开始没展开")
        let key = AgentTranscriptDocument.openKey("t")
        XCTAssertNotNil(document.toggle(key))
        XCTAssertFalse(document.markdown.contains("FAILED OUTPUT"), "收不起来")
        // 第一行变了：后面的行都重写。
        XCTAssertNotNil(document.update(rows: rows("问（改）")))
        XCTAssertFalse(document.markdown.contains("FAILED OUTPUT"), "重写那几行后又弹开了")
        // 整份重建（协调器带着 expanded / closed）。
        let rebuilt = AgentTranscriptDocument(rows: rows("问（改）"), expanded: document.expanded, closed: document.closed)
        XCTAssertFalse(rebuilt.markdown.contains("FAILED OUTPUT"), "整份重建后又弹开了")
        XCTAssertNotNil(document.toggle(key))
        XCTAssertTrue(document.markdown.contains("FAILED OUTPUT"), "再展开不出来")
    }
}
