import AppKit
import XCTest
@testable import uTerm

/// 会话记录的 Metal 原型（`AgentTranscriptMetalView`，markdown-core）：挂进窗口、喂一份记录，打开就停在末尾、
/// 画出了字（读回核心画的那一帧）、全选后 ⌘C 拷到的是页面上的字，展开一行只换那一段。
@MainActor
final class AgentTranscriptMetalViewTests: XCTestCase {
    private func items(answers: Int = 3) -> [AgentTranscriptItem] {
        var items: [AgentTranscriptItem] = []
        for index in 0..<answers {
            items.append(AgentTranscriptItem(id: "u\(index)", kind: .userText("第 \(index) 个问题：这个函数做什么？")))
            let call = AgentToolCall(toolUseID: "t\(index)", name: "Bash", summary: "ls -la",
                                     result: AgentToolResult(toolUseID: "t\(index)", content: AgentClippedText("a\nb", limit: 100),
                                                             isError: false, imageCount: 0))
            items.append(AgentTranscriptItem(id: "t\(index)", kind: .toolCall(call)))
            items.append(AgentTranscriptItem(id: "a\(index)", kind: .assistantText("""
                ## 第 \(index) 段回答

                正文 **加粗**、`行内代码` 和 [链接](https://example.com)。

                - 第一项
                - 第二项

                ```swift
                let x = \(index)
                ```
                """)))
        }
        items.append(AgentTranscriptItem(id: "last", kind: .assistantText("最后一句回答 Zebra。")))
        return items
    }

    private func host(_ view: AgentTranscriptMetalView, size: NSSize = NSSize(width: 720, height: 520)) -> NSWindow {
        view.frame = NSRect(origin: .zero, size: size)
        return ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .offScreen)
    }

    /// 读回核心最后画的那一帧，数不透明的像素（背景透明）。核心的命令在它自己的队列上，等它画完。
    private func inkedPixels(_ layer: MarkdownDocumentMetalLayer) throws -> (inked: Int, total: Int) {
        var shot = try XCTUnwrap(MetalShot(layer), "核心没有取画面")
        for _ in 0..<40 where shot.inkFraction() == 0 {
            Thread.sleep(forTimeInterval: 0.05)
            shot = try XCTUnwrap(MetalShot(layer))
        }
        let total = shot.width * shot.height
        return (Int((shot.inkFraction() * Double(total)).rounded()), total)
    }

    func testOpensAtEndDrawsTextAndCopiesTheSelection() async throws {
        let view = AgentTranscriptMetalView(frame: .zero)
        view.canvasLayer.framebufferOnly = false
        view.canvasLayer.keepsLastDrawable = true
        let window = host(view)
        defer { window.orderOut(nil) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("uterm-transcript-metal-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.pasteboard = pasteboard

        let layout = AgentTranscriptLayout(items: items(answers: 12))
        let document = AgentTranscriptDocument(rows: layout.rows)
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: true)

        XCTAssertEqual(view.mainThreadFrames, 1, "挂上就在主线程画了第一帧")
        XCTAssertNotNil(view.firstFrameTime)
        XCTAssertEqual(view.sourceText, document.markdown, "核心拿到的是整篇")
        XCTAssertGreaterThan(view.pageFrame.height, 1_500, "十几段回答排出来比一屏高")
        XCTAssertTrue(view.isAtEnd, "打开停在最后一条")

        let (inked, total) = try inkedPixels(view.canvasLayer)
        XCTAssertGreaterThan(inked, 2_000, "画出了字")
        XCTAssertLessThan(inked, total / 2, "背景透明，不是整片涂满")

        view.selectAll(nil)
        view.copy(nil)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string), "⌘C 拷到了字")
        XCTAssertTrue(copied.contains("最后一句回答 Zebra。"), copied.suffix(200).description)
        XCTAssertTrue(copied.contains("第 0 个问题：这个函数做什么？"))
        XCTAssertTrue(copied.contains("let x = 3"), "代码块里的字也拷到")
        XCTAssertFalse(copied.contains("uterm://"), "拷的是页面上的字，不是 Markdown 源码")
    }

    func testExpandingARowReplacesOnlyItsText() async throws {
        let view = AgentTranscriptMetalView(frame: .zero)
        let window = host(view)
        defer { window.orderOut(nil) }
        let layout = AgentTranscriptLayout(items: items(answers: 2))
        var document = AgentTranscriptDocument(rows: layout.rows)
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: false)
        let height = view.pageFrame.height

        let edit = try XCTUnwrap(document.toggle("t1.open"))
        view.replace(edit)
        XCTAssertEqual(view.sourceText, document.markdown, "只换那一段，核心手里的原文和整篇一致")
        // 显示链接画下一帧时排版，页面变高（展开出一个代码块）。
        let deadline = ContinuousClock.now + .seconds(5)
        while view.pageFrame.height <= height, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(view.pageFrame.height, height, "展开后页面变高")

        // 收回去，原文回到原样。
        view.replace(try XCTUnwrap(document.toggle("t1.open")))
        XCTAssertEqual(view.sourceText, AgentTranscriptDocument(rows: layout.rows).markdown)
    }

    /// 截图用：各种行都来一条（工具组、出错的调用、思考、通知、命令输出、压缩摘要、图片）。
    private func snapshotItems() -> [AgentTranscriptItem] {
        var items = items(answers: 3)
        func call(_ id: String, _ name: String, _ summary: String, error: Bool = false) -> AgentTranscriptItem {
            let result = AgentToolResult(toolUseID: id, content: AgentClippedText("done\nmore", limit: 100), isError: error,
                                         imageCount: 0)
            return AgentTranscriptItem(id: id, kind: .toolCall(AgentToolCall(toolUseID: id, name: name, summary: summary,
                                                                              result: result)))
        }
        items.insert(contentsOf: [
            AgentTranscriptItem(id: "th", kind: .thinking(AgentClippedText("先看一下目录结构\n再决定改哪里", limit: 1000))),
            call("g1", "Read", "/Users/me/project/Sources/App/AgentTranscriptDocument.swift"),
            call("g2", "Grep", "mdcore_image_wanted"),
            call("g3", "Bash", "make test", error: true),
            AgentTranscriptItem(id: "n1", kind: .notice("已切换到 Opus 模型")),
            AgentTranscriptItem(id: "cs", kind: .compactSummary(AgentClippedText("前面聊了渲染器的选型。", limit: 1000))),
            AgentTranscriptItem(id: "img", kind: .image),
            AgentTranscriptItem(id: "p1", kind: .toolCall(AgentToolCall(
                toolUseID: "p1", name: "update_steps", summary: "2/3 · 接上行内图", result: nil,
                input: "✓ 量滚动\n▸ 接上行内图，工具行、思考、通知都由宿主画成一张图交给核心，样子和现在的记录一样\n○ 气泡"))),
            AgentTranscriptItem(id: "u-multi", kind: .userText("两件事：\n\n- 气泡要靠右\n- 宽度贴着字\n\n另外 `make test` 也跑一下。")),
            AgentTranscriptItem(id: "u-long", kind: .userText(String(repeating: "这是一段很长的话，用来看气泡撑满一栏时折行的样子。", count: 6))),
            AgentTranscriptItem(id: "mid", kind: .assistantText("接着派一个子代理去看测试。")),
            call("s1", "Agent", "看看测试"),
            AgentTranscriptItem(id: "out", kind: .commandOutput(AgentClippedText(
                (1...30).map { "build step \($0)" }.joined(separator: "\n"), limit: 10_000))),
        ], at: items.count - 1)
        return items
    }

    /// 宿主画的行内图（工具行）交给了核心：查图的函数给了尺寸，核心要像素时画出来、页面上看得见。
    func testToolRowsAreDrawnByTheHost() async throws {
        let view = AgentTranscriptMetalView(frame: .zero)
        view.canvasLayer.framebufferOnly = false
        view.canvasLayer.keepsLastDrawable = true
        let window = host(view)
        defer { window.orderOut(nil) }
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: snapshotItems()).rows)
        var asked: Set<String> = []
        view.artLookup = { address in
            asked.insert(address)
            return document.art(forAddress: address)
        }
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: true)
        let deadline = ContinuousClock.now + .seconds(5)
        while asked.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(asked.isEmpty, "核心没向宿主要行内图")
        XCTAssertTrue(asked.allSatisfy { document.art(forAddress: $0) != nil }, "要的都是文档里的图：\(asked)")
        // 末尾一屏里有工具行：点在第一张图上能认出它。
        try await Task.sleep(for: .milliseconds(300))
        let (inked, total) = try inkedPixels(view.canvasLayer)
        XCTAssertGreaterThan(inked, total / 200)
    }

    /// 栏宽变了（拖分隔条、改窗口宽）：截短了的工具行按新宽重画，和直接按这个宽打开的画得一样；不是把旧的那张压扁、拉宽。
    /// 露着的当场换，视口外面的停稳了换（滚过去看）。
    func testToolRowsAreRedrawnWhenTheWidthChanges() async throws {
        // 中间隔一句话：连着的工具调用会折成一组。
        let items = (0..<50).flatMap { index in
            [AgentTranscriptItem(id: "a\(index)", kind: .assistantText("第 \(index) 步。")),
             AgentTranscriptItem(id: "t\(index)", kind: .toolCall(AgentToolCall(
                toolUseID: "t\(index)", name: "Bash", summary: "step \(index) " + String(repeating: "a long command that is cut at the end ", count: 8),
                result: AgentToolResult(toolUseID: "t\(index)", content: AgentClippedText("ok", limit: 100), isError: false, imageCount: 0))))]
        }
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items).rows)
        func open(width: CGFloat) -> (AgentTranscriptMetalView, NSWindow) {
            let view = AgentTranscriptMetalView(frame: .zero)
            view.canvasLayer.framebufferOnly = false
            view.canvasLayer.keepsLastDrawable = true
            view.artLookup = { document.art(forAddress: $0) }
            view.frame = NSRect(x: 0, y: 0, width: width, height: 520)
            let window = ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .transparentOnScreen)
            view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: false)
            return (view, window)
        }
        func shot(_ view: AgentTranscriptMetalView, atEnd: Bool) async throws -> MetalShot {
            if atEnd { view.scrollToEnd() }
            try await Task.sleep(for: .milliseconds(300))
            await waitUntil { view.frameIsCurrent }
            return try XCTUnwrap(MetalShot(view.canvasLayer))
        }
        /// 每一列的墨量差多少（占总墨量）：压扁、拉宽了的字每一列都对不上；页顶的零头让一行上下错一个像素的不算。
        func difference(_ a: MetalShot, _ b: MetalShot) -> Double {
            guard a.width == b.width, a.height == b.height else { return 1 }
            func columns(_ shot: MetalShot) -> [Int] {
                (0..<shot.width).map { x in (0..<shot.height).reduce(0) { $0 + Int(shot.alpha(x, $1)) } }
            }
            let left = columns(a), right = columns(b)
            return Double(zip(left, right).reduce(0) { $0 + abs($1.0 - $1.1) }) / Double(max(left.reduce(0, +), 1))
        }
        for (from, to) in [(CGFloat(720), CGFloat(460)), (460, 720)] {
            let (view, window) = open(width: from)
            defer { window.orderOut(nil) }
            // 整篇滚一遍：视口外面的那些也画过像素。
            _ = try await shot(view, atEnd: true)
            let top = try XCTUnwrap(view.firstScrollView())
            top.contentView.scroll(to: NSPoint(x: 0, y: view.pageFrame.minY))
            top.reflectScrolledClipView(top.contentView)
            _ = try await shot(view, atEnd: false)
            for step in 1...10 {
                view.setFrameSize(NSSize(width: from + (to - from) * CGFloat(step) / 10, height: 520))
                try await Task.sleep(for: .milliseconds(8))
            }
            let (fresh, freshWindow) = open(width: to)
            defer { freshWindow.orderOut(nil) }
            for atEnd in [false, true] {
                let expected = try await shot(fresh, atEnd: atEnd), dragged = try await shot(view, atEnd: atEnd)
                XCTAssertGreaterThan(expected.inkFraction(), 0.01, "得画出了字")
                let off = difference(expected, dragged)
                print("[transcript-width] \(Int(from)) → \(Int(to)) \(atEnd ? "end" : "top"): \(off)")
                XCTAssertLessThan(off, 0.05, "\(from) → \(to)，\(atEnd ? "末尾" : "开头")：工具行没按新宽重画")
            }
        }
    }

    /// 右键：没选中字时是「拷贝文字」，拷的是点到的那一行；选中了字就是拷贝选中的字。
    func testRightClickCopiesTheRow() async throws {
        let view = AgentTranscriptMetalView(frame: .zero)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("transcript-metal-test-\(UUID().uuidString)"))
        view.pasteboard = pasteboard
        let window = host(view)
        defer { window.orderOut(nil) }
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items(answers: 2)).rows)
        view.rowText = { offset in document.rowID(atByte: offset).flatMap(document.plainText(ofRow:)) }
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: true)
        try await Task.sleep(for: .milliseconds(300))
        // 视口底下是最后一句回答。
        let point = NSPoint(x: view.pageFrame.minX + 140, y: view.pageFrame.maxY - 40)
        let menu = try XCTUnwrap(view.contextMenuForTesting(at: point))
        XCTAssertEqual(menu.items.map(\.title), ["拷贝文字"])
        let item = try XCTUnwrap(menu.items.first)
        _ = (item.target as AnyObject?)?.perform(item.action, with: item)
        XCTAssertEqual(pasteboard.string(forType: .string), "最后一句回答 Zebra。")

        view.selectAll(nil)
        XCTAssertEqual(view.contextMenuForTesting(at: point)?.items.map(\.title), ["拷贝"])
    }

    /// 字画得重一点（核心补丁 #4，2026-12-13 用户报「字体可以稍微加粗一点点」）：同一页，默认字重比不加时墨多，
    /// 又不是粗一档（多出来的在一成以内）。
    /// 核心最后画的那一帧所有像素的不透明度加起来（墨有多少）。
    private func inkSum(_ layer: MarkdownDocumentMetalLayer) throws -> Double {
        let pixels = try XCTUnwrap(MetalShot(layer)).bytes
        // 墨量：不透明度减去亮度（预乘过的 BGRA）。黑字算满，浅灰的底（表头，是不透明的）几乎不算。
        return stride(from: 0, to: pixels.count, by: 4).reduce(0.0) { total, i in
            let brightness = (Double(pixels[i]) + Double(pixels[i + 1]) + Double(pixels[i + 2])) / 3
            return total + max(Double(pixels[i + 3]) - brightness, 0)
        }
    }

    /// 每级标题那行字的高度是正文的几倍（读回核心画的那一帧，量同一串汉字的墨高）。
    private func headingRatios() async throws -> [Double] {
        let view = AgentTranscriptMetalView(frame: .zero)
        view.canvasLayer.framebufferOnly = false
        view.canvasLayer.keepsLastDrawable = true
        let window = host(view, size: NSSize(width: 720, height: 900))
        defer { window.orderOut(nil) }
        let line = "新版本更新说明"
        view.setMarkdown("# \(line)\n\n## \(line)\n\n### \(line)\n\n\(line)\n", isNewDocument: true, scrollsToEnd: false)
        try await Task.sleep(for: .milliseconds(400))
        let bands = try XCTUnwrap(MetalShot(view.canvasLayer)).inkBands(above: 100).map(\.count)
        XCTAssertEqual(bands.count, 4, "没量到四行字：\(bands)")
        guard bands.count == 4 else { return [] }
        print("[transcript-heading-mac] 一二三级与正文墨高 \(bands)")
        return bands.prefix(3).map { Double($0) / Double(bands[3]) }
    }

    /// 标题按对话界面的比例（2026-12-16 用户报：二级标题还是太大；当时量到一级 1.38、二级 1.23、三级 1.08 倍）：
    /// 一级不到 1.3 倍、二级不到 1.2 倍、三级不到 1.1 倍，一级比二级大、二级比三级大。
    func testHeadingsAreOnlyALittleLargerThanBody() async throws {
        let ratios = try await headingRatios()
        guard ratios.count == 3 else { return }
        print(String(format: "[transcript-heading-mac] 一级 %.2f 倍 · 二级 %.2f 倍 · 三级 %.2f 倍", ratios[0], ratios[1], ratios[2]))
        XCTAssertLessThan(ratios[0], 1.3, "一级标题太大")
        XCTAssertLessThan(ratios[1], 1.2, "二级标题太大")
        XCTAssertLessThan(ratios[2], 1.1, "三级标题太大")
        XCTAssertGreaterThan(ratios[0], ratios[1], "一级要比二级大")
        XCTAssertGreaterThan(ratios[1], ratios[2], "二级要比三级大")
        XCTAssertGreaterThanOrEqual(ratios[2], 1.0, "三级不比正文小")
    }

    func testGlyphWeightDrawsSlightlyHeavierText() async throws {
        func ink(weight: Double) async throws -> Double {
            let view = AgentTranscriptMetalView(frame: .zero)
            view.glyphWeight = weight
            view.canvasLayer.framebufferOnly = false
            view.canvasLayer.keepsLastDrawable = true
            let window = host(view)
            defer { window.orderOut(nil) }
            let layout = AgentTranscriptLayout(items: items(answers: 2))
            view.setMarkdown(AgentTranscriptDocument(rows: layout.rows).markdown, isNewDocument: true, scrollsToEnd: true)
            try await Task.sleep(for: .milliseconds(300))
            return try inkSum(view.canvasLayer)
        }
        let plain = try await ink(weight: 0)
        let heavier = try await ink(weight: AgentTranscriptMetalView.defaultGlyphWeight)
        print("[metal-weight] 不加 \(plain)，默认 \(heavier)，多 \(String(format: "%.1f", (heavier / plain - 1) * 100))%")
        XCTAssertGreaterThan(plain, 0)
        XCTAssertGreaterThan(heavier, plain * 1.02, "默认字重没让字重一点")
        XCTAssertLessThan(heavier, plain * 1.15, "加得太多，不是「一点点」")
    }

    /// 悬停（同现在的记录）：指针移到可展开的工具行上露出箭头，移开收起；移到代码块上右上角露出「拷贝」，按了拷的是代码。
    func testHoverShowsChevronAndCodeCopy() async throws {
        let view = AgentTranscriptMetalView(frame: .zero)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("transcript-metal-hover-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.pasteboard = pasteboard
        let window = host(view, size: NSSize(width: 720, height: 900))
        defer { window.orderOut(nil) }
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items(answers: 1)).rows)
        view.artLookup = { document.art(forAddress: $0) }
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: false)
        try await Task.sleep(for: .milliseconds(400))
        let left = view.pageFrame.minX + (view.pageFrame.width - min(780, view.pageFrame.width - 56)) / 2 + 30
        var toolPoint: NSPoint?
        var codePoint: NSPoint?
        for y in stride(from: view.pageFrame.minY, to: view.pageFrame.maxY, by: 3) {
            let point = NSPoint(x: left, y: y)
            view.hoverForTesting(at: point)
            if toolPoint == nil, view.hoveredArtForTesting != nil { toolPoint = point }
            if codePoint == nil, view.codeCopyFrameForTesting != nil { codePoint = point }
        }
        let tool = try XCTUnwrap(toolPoint, "指针移过工具行没露出箭头")
        view.hoverForTesting(at: tool)
        XCTAssertNotNil(view.hoveredArtForTesting)
        view.hoverForTesting(at: nil)
        XCTAssertNil(view.hoveredArtForTesting, "移开了箭头还在")

        let code = try XCTUnwrap(codePoint, "指针移过代码块没露出拷贝")
        view.hoverForTesting(at: code)
        let button = try XCTUnwrap(view.codeCopyFrameForTesting)
        XCTAssertLessThan(abs(button.maxX - (view.pageFrame.width - (view.pageFrame.width - min(780, view.pageFrame.width - 56)) / 2)), 16,
                          "拷贝按钮不在卡片右边：\(button)")
        view.pressCodeCopyForTesting()
        XCTAssertEqual(pasteboard.string(forType: .string), "let x = 0")
        view.hoverForTesting(at: nil)
        XCTAssertNil(view.codeCopyFrameForTesting, "移开了拷贝还在")
    }

    /// 读屏（VoiceOver）看得见 Metal 画的记录：页面下面是记录的各项，看得见的那几项在屏幕上的位置落在窗口里；
    /// 按下工具行的展开三角就展开了，元素表跟着换（多出展开的内容），没变的项还是同一个元素。
    func testVoiceOverSeesTheRowsAndExpandsThem() async throws {
        let view = AgentTranscriptMetalView(frame: .zero)
        let window = host(view, size: NSSize(width: 720, height: 900))
        defer { window.orderOut(nil) }
        final class Box { var document: AgentTranscriptDocument; init(_ document: AgentTranscriptDocument) { self.document = document } }
        let box = Box(AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items(answers: 1)).rows))
        view.artLookup = { box.document.art(forAddress: $0) }
        view.accessibilityEntries = { box.document.accessibilityEntries() }
        view.onKey = { key in
            if let edit = box.document.toggle(key) { view.replace(edit) }
        }
        view.setMarkdown(box.document.markdown, isNewDocument: true, scrollsToEnd: false)
        try await Task.sleep(for: .milliseconds(400))

        let children = view.accessibilityChildrenForTesting.compactMap { $0 as? NSAccessibilityElement }
        XCTAssertGreaterThanOrEqual(children.count, 4, "读屏看不见记录的各项")
        let question = try XCTUnwrap(children.first { $0.accessibilityLabel() == "你" })
        XCTAssertEqual(question.accessibilityRole(), .staticText)
        XCTAssertEqual(question.accessibilityValue() as? String, "第 0 个问题：这个函数做什么？")
        let frame = question.accessibilityFrame()
        XCTAssertGreaterThan(frame.height, 4)
        XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(frame), "第一句不在窗口里：\(frame) / \(window.frame)")
        XCTAssertTrue(children.contains { ($0.accessibilityValue() as? String)?.contains("Zebra") == true })

        let tool = try XCTUnwrap(children.first { $0.accessibilityRole() == .disclosureTriangle })
        XCTAssertEqual(tool.isAccessibilityExpanded(), false)
        XCTAssertTrue(tool.accessibilityPerformPress())
        let after = view.accessibilityChildrenForTesting.compactMap { $0 as? NSAccessibilityElement }
        XCTAssertTrue(after.contains { $0 === tool }, "按下的那一项还是同一个元素")
        XCTAssertEqual(tool.isAccessibilityExpanded(), true)
        XCTAssertGreaterThan(after.count, children.count, "展开后多出了内容")
        XCTAssertTrue(after.contains { ($0.accessibilityValue() as? String)?.contains("$ ls -la") == true },
                      "展开的命令念得到：\(after.compactMap { $0.accessibilityValue() as? String })")
        XCTAssertTrue(after.contains { $0 === question })
    }

    /// 比一栏宽的表格、没折行的长代码行能横着滚（2026-12-13 用户报表格超宽时滚不动）：触控板横着划、Shift + 滚轮
    /// 落在块上就横着滚那一块，到头停住；竖着划照旧竖着滚，不被块截走。
    func testWideTableAndLongCodeScrollSideways() async throws {
        let view = AgentTranscriptMetalView(frame: .zero)
        let window = host(view)
        defer { window.orderOut(nil) }
        let header = (1...12).map { "第 \($0) 列的标题" }
        let row = (1...12).map { "单元格 \($0) 里有一段比较长的内容" }
        let table = "| " + header.joined(separator: " | ") + " |\n|" + String(repeating: " --- |", count: 12) + "\n| "
            + row.joined(separator: " | ") + " |"
        let code = "```\n" + String(repeating: "let value = compute(alpha, beta, gamma) ", count: 8) + "\n```"
        let layout = AgentTranscriptLayout(items: [AgentTranscriptItem(id: "a", kind: .assistantText("表格：\n\n\(table)\n\n\(code)"))])
        view.setMarkdown(AgentTranscriptDocument(rows: layout.rows).markdown, isNewDocument: true, scrollsToEnd: false)
        let deadline = ContinuousClock.now + .seconds(5)
        while view.sidewaysForTesting.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let blocks = view.sidewaysForTesting
        XCTAssertGreaterThanOrEqual(blocks.count, 2, "表格和长代码行都该能横着滚：\(blocks)")
        let wide = try XCTUnwrap(blocks.first, "没有能横着滚的块")
        XCTAssertGreaterThan(wide.most, 100, "表格比一栏宽")
        let point = NSPoint(x: view.pageFrame.width / 2, y: wide.frame.midY)

        func wheel(dx: Int, dy: Int, phase: Int64 = 0) -> NSEvent {
            let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)!
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx))
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            return NSEvent(cgEvent: cg)!
        }

        // 横着划：往左划（内容往左）露出右边。
        XCTAssertTrue(view.scrollWheelForTesting(wheel(dx: -120, dy: 0), at: point), "横着划没交给表格")
        XCTAssertEqual(view.sidewaysForTesting.first { $0.id == wide.id }?.offset ?? 0, 120, accuracy: 0.5)
        // 划过头停在最右。
        XCTAssertTrue(view.scrollWheelForTesting(wheel(dx: -100_000, dy: 0), at: point))
        XCTAssertEqual(view.sidewaysForTesting.first { $0.id == wide.id }?.offset ?? 0, wide.most, accuracy: 0.5)
        // 竖着划过表格：不截走（交给竖着的滚动）。
        XCTAssertFalse(view.scrollWheelForTesting(wheel(dx: 0, dy: -60), at: point), "竖着滚被表格截走了")
        // 触控板手势：开始时横着就一路横着走，中途带点竖的也不换。
        XCTAssertTrue(view.scrollWheelForTesting(wheel(dx: 50, dy: 0, phase: 1), at: point))
        XCTAssertTrue(view.scrollWheelForTesting(wheel(dx: 10, dy: -30, phase: 2), at: point), "手势中途换了方向")
        XCTAssertEqual(view.sidewaysForTesting.first { $0.id == wide.id }?.offset ?? 0, wide.most - 60, accuracy: 0.5)
        // 正文上横着划：没有块，不处理。
        XCTAssertFalse(view.scrollWheelForTesting(wheel(dx: -60, dy: 0), at: NSPoint(x: point.x, y: view.pageFrame.minY + 4)))
    }

    /// 画出来的样子存成 PNG（浅色、深色各一张）看排版。默认跳过：`TEST_RUNNER_UTERM_METAL_SHOT_DIR=<目录>` 打开（空串 = 测试宿主的临时目录，宿主带沙盒、别处写不进）。
    func testSnapshotForLooking() throws {
        guard let directory = ProcessInfo.processInfo.environment["UTERM_METAL_SHOT_DIR"] else {
            throw XCTSkip("没设 UTERM_METAL_SHOT_DIR")
        }
        // `UTERM_METAL_GLYPH_WEIGHTS=0,0.2,0.35` 各出一张浅色的比字重（文件名带字重）。
        let weights = ProcessInfo.processInfo.environment["UTERM_METAL_GLYPH_WEIGHTS"]?
            .split(separator: ",").compactMap { Double($0) }
        let runs: [(dark: Bool, weight: Double?)] = weights.map { $0.map { (false, Optional($0)) } }
            ?? [(false, nil), (true, nil)]
        for (dark, weight) in runs {
            let view = AgentTranscriptMetalView(frame: .zero)
            if let weight { view.glyphWeight = weight }
            view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            view.canvasLayer.framebufferOnly = false
            view.canvasLayer.keepsLastDrawable = true
            let window = host(view, size: NSSize(width: 900, height: 1300))
            defer { window.orderOut(nil) }
            var labels = AgentTranscriptDocument.Labels.plain
            labels.bubbleWidth = { [size = view.bodySize] in AgentTranscriptArtDrawing.bubbleWidth($0, bodySize: size) }
            var document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: snapshotItems()).rows,
                                                   expanded: ["p1.open", "out.open"], labels: labels,
                                                   subagents: ["s1": "general · 12 KB"],
                                                   edges: .init(top: AgentTranscriptArt(kind: .edge, symbol: "arrow.up",
                                                                                        title: "加载更早的消息",
                                                                                        key: AgentTranscriptDocument.earlierKey),
                                                                bottom: AgentTranscriptArt(kind: .edge, symbol: "arrow.down",
                                                                                           title: "加载更晚的消息",
                                                                                           subtitle: "连接断开了",
                                                                                           key: AgentTranscriptDocument.laterKey)))
            let edit = try XCTUnwrap(document.toggle("t2.open"))
            let art = document.art
            view.artLookup = { address in art[String(address.dropFirst("uterm-art:".count))] }
            view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: true)
            _ = edit
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
            let image = try XCTUnwrap(MetalShot(view.canvasLayer)?.image(over: dark ? 30 : 255))
            let url = URL(fileURLWithPath: directory.isEmpty ? NSTemporaryDirectory() : directory).appendingPathComponent("transcript-metal\(dark ? "-dark" : "")\(weight.map { "-w\($0)" } ?? "").png")
            let rep = NSBitmapImageRep(cgImage: image)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
            print("[metal-shot] \(url.path)")
        }
    }

    /// 整条是命令的气泡贴着字宽：一行画得下，右边比左边多空的不超过 5.5 点——核心在行尾也给代码留约 4 点、算进折不折行，
    /// 省不掉；再加多留的 1 点和取整。（改之前把行首那份也算了进去，多 8–9 点。）
    func testCommandBubbleFitsTheCommand() async throws {
        for command in ["go test ./internal/order/...", "/review", "ls -la", "npm run build"] {
            let view = AgentTranscriptMetalView(frame: .zero)
            view.canvasLayer.framebufferOnly = false
            view.canvasLayer.keepsLastDrawable = true
            let window = host(view)
            defer { window.orderOut(nil) }
            var labels = AgentTranscriptDocument.Labels.current
            labels.codeBubbleWidth = { [size = view.bodySize] in AgentTranscriptArtDrawing.codeBubbleWidth($0, bodySize: size) }
            let rows = AgentTranscriptLayout(items: [AgentTranscriptItem(id: "c", kind: .command(command))]).rows
            view.setMarkdown(AgentTranscriptDocument(rows: rows, labels: labels).markdown, isNewDocument: true, scrollsToEnd: false)
            await waitUntil { view.frameIsCurrent && (MetalShot(view.canvasLayer)?.inkFraction() ?? 0) > 0 }
            let shot = try XCTUnwrap(MetalShot(view.canvasLayer)), scale = CGFloat(shot.width) / view.bounds.width
            let bubble = try XCTUnwrap(shot.bubble(scale: scale), "\(command)：没画出气泡")
            let left = bubble.left, right = bubble.right
            print(String(format: "[command-bubble] %@：高 %.1f 左 %.1f 右 %.1f", command, bubble.height, left, right))
            XCTAssertLessThan(bubble.height, view.bodySize * 1.6 * 2, "\(command)：折行了")
            XCTAssertLessThanOrEqual(right - left, 5.5, "\(command)：右边空多了，左 \(left) 右 \(right)")
            XCTAssertGreaterThanOrEqual(right - left, -1, "\(command)：右边不够空，左 \(left) 右 \(right)")
        }
    }

    /// 气泡里会写的话：行内代码在句首、句中、句尾，挨着空格、汉字、全角标点；粗斜体、链接、列表、几行的；没有标记的长短句。
    private static let bubbleTexts = [
        "`ls -la` 看一下", "`ls -la`看一下", "看一下 `ls -la`", "看一下`ls -la`", "用 `go test` 和 `go vet`", "用`go test`和`go vet`",
        "先跑，`go vet`，再说", "（`go vet`）", "run `go test` and `go vet`", "改 `a。` 再看", "中文`代码。`后面", "`好。`", "a `b` c `d` e `f`",
        "**加粗** 和 `code`", "**`code`** 后面", "**先看 `日志。`**", "看 **粗。** `x`", "**整句加粗，结尾也是。**",
        "*slanted words in a longer sentence* 和 `x`", "[链接](https://example.com) 和 `x`", "改 `snake_case` 和 snake_case", "`👍` 和 👍 `x`", "***both slanted and bold words here*** `x`", "看 `a`\n`ls -la`", "看 `a`\n`b`\n`ls -la`", "看 a 文\n`ls -la` 再看", "汉字 a\n**`ls -la`** 再看", "有汉字。\n`ls -la`", "- 汉字\n`ls -la`",
        "- 跑 `go test`", "- `go test`", "1. 看 `日志。`", "- 一项\n  续行 `说明，`", "- 没有代码，有句号。",
        "第一行\n`go test` 在第二行的开头，长一些", "看 `a`\n再看 `先看日志。`",
        "好", "ok", "👍", "看一下 👨‍👩‍👧‍👦 这个", "AVAVA To Wa fifi ffl", "iiiiillll....", "app-3.service 重启了几次？", "const x = 1; // 数一下",
        "Überprüfung läuft", "ありがとう、確認します。", "감사합니다 확인할게요", "¿Qué pasó aquí?", "「引号」和（括号）——破折号……",
        "节点 3 的负载偏高，帮我看看日志，再 grep 一下 timeout，重启 app-3.service 之前先告诉我。",
        "The quick brown fox jumps over the lazy dog, then it runs away from the angry farmer.",
    ] + "。，！？；：）」".flatMap { ["看一下\($0)", "看 `ls`\($0)", "看 `ls\($0)`", "看 `先看日志\($0)`"] }

    /// 哪几条按算好的宽画会比放宽到底多折行：每条前后夹一个记号，比两种宽下记号之间的距离。一次只放一屏：没露出来的
    /// 核心只估个高度。
    private func wrapped(_ items: [(text: String, kind: AgentTranscriptItem.Kind)], size: CGFloat,
                         width: @escaping @Sendable (String) -> Int) async throws -> [String] {
        var early: [String] = []
        for start in stride(from: 0, to: items.count, by: 6) {
            early += try await wrappedOnOneScreen(Array(items[start..<min(start + 6, items.count)]), size: size, width: width)
        }
        return early
    }

    private func wrappedOnOneScreen(_ items: [(text: String, kind: AgentTranscriptItem.Kind)], size: CGFloat,
                                    width: @escaping @Sendable (String) -> Int) async throws -> [String] {
        func gaps(_ width: @escaping @Sendable (String) -> Int) async throws -> [CGFloat] {
            var style = MarkdownDocumentStyle.transcript
            style.bodySize = .points(size)
            style.columnWidth = nil
            var labels = AgentTranscriptDocument.Labels.current
            labels.bubbleWidth = width
            labels.codeBubbleWidth = width
            let rows = AgentTranscriptLayout(items: items.enumerated().flatMap { index, item in
                [AgentTranscriptItem(id: "m\(index)", kind: .assistantText("〖\(index)〗")), AgentTranscriptItem(id: "u\(index)", kind: item.kind)]
            } + [AgentTranscriptItem(id: "end", kind: .assistantText("〖\(items.count)〗"))]).rows
            let view = AgentTranscriptMetalView(frame: .zero, style: style)
            let window = host(view, size: NSSize(width: 2_000, height: 2_600))
            defer { window.orderOut(nil) }
            view.setMarkdown(AgentTranscriptDocument(rows: rows, labels: labels).markdown, isNewDocument: true, scrollsToEnd: false)
            await waitUntil { view.frameIsCurrent }
            let marks = try (0...items.count).map { try XCTUnwrap(view.pageRectForTesting(ofText: "〖\($0)〗")).minY }
            XCTAssertLessThan(try XCTUnwrap(marks.last), view.bounds.height, "\(size) 号：一屏放不下")
            return zip(marks.dropFirst(), marks).map { $0 - $1 }
        }
        let fitted = try await gaps(width), loose = try await gaps { _ in 4_000 }
        return items.indices.filter { fitted[$0] > loose[$0] + 1 }.map { items[$0].text }
    }

    /// 你说的话的气泡贴着字宽，哪种写法、两端用得到的哪个字号都不该因此多折一行。
    func testUserBubblesDoNotWrapEarly() async throws {
        for size in [13, 14] as [CGFloat] {
            let early = try await wrapped(Self.bubbleTexts.map { ($0, .userText($0)) }, size: size) {
                AgentTranscriptArtDrawing.bubbleWidth($0, bodySize: size)
            }
            print(String(format: "[bubble-lines] %.2f 号：%d 条，多折行的：", size, Self.bubbleTexts.count), early)
            XCTAssertEqual(early, [], "\(size) 号")
        }
    }

    /// 命令的气泡宽里只多留 1 点：一样不能折。
    func testCommandBubblesStayOnOneLineAtEverySize() async throws {
        let commands = ["go test ./internal/order/...", "/review", "ls -la", "npm run build", "WWWWWWWW", "@mmmmmm%", "W @ % W",
                        "git commit -m 修登录超时", "说明：先看日志。", "echo 完成！", "（见上）", "「引用」", "看，", "echo 🚀 done 👨‍👩‍👧‍👦", "🎉",
                        "iiiiillll....", "a", "fi fl ffi => != ->", "kubectl -n prod rollout restart deployment/shop-api"]
        for size in [13, 14] as [CGFloat] {
            let early = try await wrapped(commands.map { ($0, .command($0)) }, size: size) {
                AgentTranscriptArtDrawing.codeBubbleWidth($0, bodySize: size)
            }
            print(String(format: "[command-lines] %.2f 号：多折行的：", size), early)
            XCTAssertEqual(early, [], "\(size) 号")
        }
    }
}
