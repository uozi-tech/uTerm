import AppKit
import Markdown
import SwiftUI
import XCTest
@testable import uTerm

/// 聊天、记录里的 Markdown 能连着选（用户报：控制台里选字只能选一个列表项，拖不到下一段）。
///
/// 原来每个段落、标题、列表项各是一个 SwiftUI `Text`，选中出不了一个 `Text`。现在连着的文字块排进同一个文本视图
/// （`MarkdownTextView`），钉住：选区能跨段落和列表项、拷出来是带列表符号的纯文字、高度和原来的排版对得上、链接照常点得开。
@MainActor
final class MarkdownSelectableTextTests: XCTestCase {
    private static let width: CGFloat = 420

    private static let message = """
        ## 控制台已就绪

        哨兵已武装：每 10 分钟轮询一次。

        - 接续的遗留工作：重启前派出的修复子代理在重启时中断了，没有提交、没有推送、没有 PR，但 worktree 里留着 4 个未提交的前端文件。
        - 没有其他等你按的卡。

        近期到点的事会各自出卡。
        """

    private func host(_ text: String, height: CGFloat = 400,
                      opened: @escaping (URL) -> Void = { _ in }) async throws -> (NSWindow, NSView) {
        let root = ConsoleMarkdown(text: text)
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { opened($0); return .handled })
            .frame(width: Self.width, height: height, alignment: .topLeading)
        let view = NSHostingView(rootView: root)
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: height),
                                      contentView: view, key: true,
                                      placement: .transparentOnScreen(cursorAt: ProbeWindow.mouseBlindOrigin))
        window.isReleasedWhenClosed = false
        try await Task.sleep(for: .milliseconds(300))
        view.layoutSubtreeIfNeeded()
        return (window, view)
    }

    private func textViews(in view: NSView) -> [NSTextView] {
        (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
    }

    /// 标题、段落、两个列表项、后面一段：同一个文本视图，一个选区能从头选到尾。
    func test_one_selection_spans_paragraphs_and_list_items() async throws {
        let (window, view) = try await host(Self.message)
        defer { window.close() }
        let views = textViews(in: view)
        XCTAssertEqual(views.count, 1, "连着的文字块排进同一个文本视图")
        let text = try XCTUnwrap(views.first)
        for piece in ["控制台已就绪", "哨兵已武装", "接续的遗留工作", "没有其他等你按的卡", "近期到点的事"] {
            XCTAssertTrue(text.string.contains(piece), "少了「\(piece)」")
        }
        XCTAssertTrue(text.isSelectable)
        XCTAssertFalse(text.isEditable)
    }

    // MARK: 拖选与拷贝

    /// 字符在窗口里的位置（那个字的左边缘往里一点：按下去选区从这个字开始）。
    private func windowPoint(of needle: String, in text: NSTextView) throws -> NSPoint {
        let range = (text.string as NSString).range(of: needle)
        XCTAssertNotEqual(range.location, NSNotFound, "找不到「\(needle)」")
        let layout = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: range.location, length: 1), actualCharacterRange: nil)
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
        let origin = text.textContainerOrigin
        return text.convert(NSPoint(x: rect.minX + origin.x + 1, y: rect.minY + origin.y + 8), to: nil)
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                         context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func copied(from text: NSTextView) -> String {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("uTermTests.markdown.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(text.writeSelection(to: pasteboard, types: text.writablePasteboardTypes))
        let rich: [NSPasteboard.PasteboardType] = [.rtf, .rtfd, .html]
        XCTAssertEqual(pasteboard.types?.filter(rich.contains), [], "只放纯文字：不把我们的字体、颜色带进别的 App")
        return pasteboard.string(forType: .string) ?? ""
    }

    /// 用户的原话：从列表的第一项按下，拖到后面一段松手，选区要连着过去。
    func test_dragging_from_a_list_item_into_the_next_paragraph_selects_across_them() async throws {
        let (window, view) = try await host(Self.message)
        defer { window.close() }
        let text = try XCTUnwrap(textViews(in: view).first)
        let start = try windowPoint(of: "接续的遗留工作", in: text)
        let end = try windowPoint(of: "各自出卡", in: text)
        // 文本视图按下后自己从队列里取后面的拖动、松手。
        NSApp.postEvent(try mouse(.leftMouseDragged, at: end, in: window), atStart: false)
        NSApp.postEvent(try mouse(.leftMouseUp, at: end, in: window), atStart: false)
        text.mouseDown(with: try mouse(.leftMouseDown, at: start, in: window))

        let selected = copied(from: text)
        XCTAssertTrue(selected.hasPrefix("接续的遗留工作"), "从按下的那个字开始：\(selected)")
        XCTAssertTrue(selected.contains("\n• 没有其他等你按的卡。\n"), "下一个列表项整项在里面，带符号：\(selected)")
        XCTAssertTrue(selected.contains("近期到点的事会"), "一直选到后面那一段：\(selected)")
    }

    func test_copy_is_plain_text_with_list_markers() async throws {
        let (window, view) = try await host("""
            1. 第一步
            2. 第二步\\
               接着上一行

            > 引用的一句
            """)
        defer { window.close() }
        let text = try XCTUnwrap(textViews(in: view).first)
        text.selectAll(nil)
        XCTAssertEqual(copied(from: text), "1. 第一步\n2. 第二步\n接着上一行\n引用的一句")
    }

    /// 焦点到了别处就不留选区：不然点过的每条消息各留一块灰的。
    func test_selection_clears_when_focus_leaves() async throws {
        let (window, view) = try await host(Self.message)
        defer { window.close() }
        let text = try XCTUnwrap(textViews(in: view).first)
        XCTAssertTrue(window.makeFirstResponder(text))
        text.selectAll(nil)
        XCTAssertGreaterThan(text.selectedRange().length, 0)
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertEqual(text.selectedRange().length, 0)
    }

    // MARK: 切段

    private func segments(_ markdown: String) -> [String] {
        MarkdownTextSegment.split(Array(Document(parsing: markdown).blockChildren)).map {
            switch $0 {
            case .text(let blocks): "text(\(blocks.count))"
            case .block(let block): String(describing: type(of: block))
            }
        }
    }

    /// 代码块、表格把文字截成几段；列表里夹着代码块的整块照旧画。
    func test_code_blocks_and_tables_split_the_text() {
        XCTAssertEqual(segments("# 标题\n\n一段\n\n- a\n- b\n\n```\ncode\n```\n\n后面\n\n| a | b |\n|---|---|\n| 1 | 2 |"),
                       ["text(3)", "CodeBlock", "text(1)", "Table"])
        XCTAssertEqual(segments("- 第一项\n\n  ```\n  code\n  ```\n- 第二项"), ["UnorderedList"])
        XCTAssertEqual(segments("前面\n\n<div>html</div>\n\n后面"), ["text(2)"], "画不出来的块不截断选区")
    }

    func test_code_block_still_renders_between_text() async throws {
        let (window, view) = try await host("前面一段\n\n```swift\nlet a = 1\n```\n\n后面一段")
        defer { window.close() }
        let views = textViews(in: view).filter { $0 is MarkdownTextView }
        XCTAssertEqual(views.map(\.string), ["前面一段", "后面一段"])
    }

    // MARK: 排版

    private func build(_ markdown: String) -> NSAttributedString {
        let style = MarkdownTextKitStyle(.console, environment: EnvironmentValues())
        return MarkdownAttributedBuilder.build(Array(Document(parsing: markdown).blockChildren), style: style).text
    }

    private func paragraphStyle(_ text: NSAttributedString, at needle: String) throws -> NSParagraphStyle {
        let location = (text.string as NSString).range(of: needle).location
        return try XCTUnwrap(text.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle)
    }

    /// 列表项折行后对齐到内容（悬挂缩进），不回到符号下面；嵌套的再往里。
    func test_list_items_hang_under_their_content() throws {
        let text = build("- 外层\n  - 里层\n\n后面")
        XCTAssertEqual(text.string, "•\t外层\n•\t里层\n后面")
        let outer = try paragraphStyle(text, at: "外层"), inner = try paragraphStyle(text, at: "里层")
        XCTAssertGreaterThan(outer.headIndent, outer.firstLineHeadIndent, "折行的那几行比符号靠里")
        XCTAssertEqual(outer.tabStops.first?.location, outer.headIndent, "符号后面跳到内容的左边界")
        let indent = try XCTUnwrap(MarkdownStyle.console.listIndent)
        XCTAssertEqual(outer.headIndent, indent.rounded(), accuracy: 0.01, "内容在一层缩进处（正文 × 1.6）")
        XCTAssertEqual(inner.headIndent, outer.headIndent + indent.rounded(), accuracy: 0.01, "里层再进一层")
        XCTAssertGreaterThan(inner.firstLineHeadIndent, outer.headIndent, "里层的符号在外层内容下面再进去一点")
        XCTAssertEqual(inner.tabStops.first?.location, inner.headIndent, "符号靠右、后面跳到内容的左边界")
        XCTAssertEqual(try paragraphStyle(text, at: "后面").headIndent, 0)
    }

    /// 段与段之间的空 = 样式里的间距（TextKit 在段间也加一份行距，段前距里要减掉）。
    func test_paragraph_gaps_follow_the_style() throws {
        let text = build("第一段\n\n第二段\n\n- a\n- b")
        let console = MarkdownStyle.console
        XCTAssertEqual(try paragraphStyle(text, at: "第二段").paragraphSpacingBefore,
                       console.blockSpacing - console.lineSpacing, accuracy: 0.01)
        XCTAssertEqual(try paragraphStyle(text, at: "b").paragraphSpacingBefore,
                       console.listItemSpacing - console.lineSpacing, accuracy: 0.01)
        XCTAssertEqual(try paragraphStyle(text, at: "第一段").lineSpacing, console.lineSpacing)
    }

    func test_inline_styles_and_links() throws {
        let text = build("**粗** *斜* `code` [官网](https://example.com) [本机](file:///Applications/Safari.app) https://a.example/x")
        func attributes(_ needle: String) -> [NSAttributedString.Key: Any] {
            text.attributes(at: (text.string as NSString).range(of: needle).location, effectiveRange: nil)
        }
        XCTAssertTrue((attributes("粗")[.font] as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true)
        XCTAssertTrue((attributes("斜")[.font] as? NSFont)?.fontDescriptor.symbolicTraits.contains(.italic) == true)
        let code = try XCTUnwrap(attributes("code")[.font] as? NSFont)
        XCTAssertEqual(("i" as NSString).size(withAttributes: [.font: code]).width,
                       ("W" as NSString).size(withAttributes: [.font: code]).width, "行内代码是等宽字")
        XCTAssertNotNil(attributes("code")[.markdownInlineCode])
        XCTAssertEqual(attributes("官网")[.link] as? URL, URL(string: "https://example.com"))
        XCTAssertNil(attributes("本机")[.link], "只放行网址：file: 链接照常显示文字、点不了")
        XCTAssertEqual(attributes("https://a.example/x")[.link] as? URL, URL(string: "https://a.example/x"), "裸网址也能点")
    }

    /// 记录里的行内代码不和旁边的字贴着（2026-12-11 用户报「排版很挤」）：两头垫零宽字，字距撑出内边距和与邻字之间的空；
    /// 拷出来的是原文，不带垫的字。
    func test_inline_code_keeps_room_around_its_background() throws {
        let style = MarkdownTextKitStyle(.transcript, environment: EnvironmentValues())
        XCTAssertGreaterThan(style.inlineCodePadding, 0)
        let text = MarkdownAttributedBuilder.build(Array(Document(parsing: "上调`memoryLimit`并部署").blockChildren),
                                                   style: style).text
        let spacer = MarkdownAttributedBuilder.inlineCodeSpacer
        let breakable = MarkdownAttributedBuilder.inlineCodeBreak
        XCTAssertEqual(text.string, "上调\(breakable)\(spacer)memoryLimit\(spacer)并部署", "代码前面还能折行")
        XCTAssertNil(text.attribute(.markdownInlineCode, at: (text.string as NSString).range(of: breakable).location,
                                    effectiveRange: nil), "折行点不在底色里")
        let first = (text.string as NSString).range(of: spacer).location
        XCTAssertEqual(text.attribute(.kern, at: first, effectiveRange: nil) as? CGFloat,
                       style.inlineCodePadding + MarkdownAttributedBuilder.inlineCodeGap)
        XCTAssertNotNil(text.attribute(.markdownInlineCode, at: first, effectiveRange: nil), "内边距在底色里")
        XCTAssertEqual(MarkdownTextView.plainText(text.string), "上调memoryLimit并部署")

        // 排出来：代码前后各比不垫时多出「内边距 + 间隔」。
        func codeStart(_ attributed: NSAttributedString) -> CGFloat {
            let storage = NSTextStorage(attributedString: attributed)
            let layout = NSLayoutManager(), container = MarkdownTextMeasurer.makeContainer()
            container.size = NSSize(width: 1000, height: 1000)
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
            layout.ensureLayout(for: container)
            let index = (attributed.string as NSString).range(of: "memoryLimit").location
            return layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: index)).x
        }
        var tight = MarkdownStyle.transcript
        tight.inlineCodePadding = 0
        let plain = MarkdownAttributedBuilder.build(Array(Document(parsing: "上调`memoryLimit`并部署").blockChildren),
                                                    style: MarkdownTextKitStyle(tight, environment: EnvironmentValues())).text
        XCTAssertEqual(codeStart(text) - codeStart(plain), style.inlineCodePadding + MarkdownAttributedBuilder.inlineCodeGap,
                       accuracy: 0.5)
    }

    /// 选中的底色照浏览器：行距一半在字上、一半在字下，几行连成一片、字在中间。
    /// 2026-12-11 用户先报「高亮把行距包裹」（TextKit 把行距全放在每行下面，字贴着底色顶），只盖字之后又成了一条条
    /// （同日报「渲染得很奇怪」）。选区和 `.backgroundColor` 走同一条 `fillBackgroundRectArray`，这里用后者画进位图量。
    func test_selection_background_centers_the_line_spacing_around_the_text() throws {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 8
        let text = String(repeating: "选中的高亮不该把行距包进去，", count: 6)
        let storage = NSTextStorage(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .paragraphStyle: paragraph, .backgroundColor: NSColor.red,
        ])
        let layout = MarkdownLayoutManager(), container = NSTextContainer(size: NSSize(width: 200, height: 1000))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)

        var firstLine = NSRange()
        let used = layout.lineFragmentUsedRect(forGlyphAt: 0, effectiveRange: &firstLine)
        let fragment = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let lastUsed = layout.lineFragmentUsedRect(forGlyphAt: layout.numberOfGlyphs - 1, effectiveRange: nil)
        XCTAssertLessThan(NSMaxRange(firstLine), layout.numberOfGlyphs, "要折成几行")
        XCTAssertGreaterThanOrEqual(fragment.maxY - (used.maxY - paragraph.lineSpacing), paragraph.lineSpacing - 0.5,
                                    "行矩形里带着行距")

        let size = NSSize(width: 200, height: ceil(layout.usedRect(for: container).height) + 24)
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        context.cgContext.translateBy(x: 0, y: size.height)
        context.cgContext.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
        layout.drawBackground(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs), at: .zero)
        NSGraphicsContext.restoreGraphicsState()

        func isFilled(_ y: CGFloat) -> Bool { (rep.colorAt(x: 20, y: Int(y))?.alphaComponent ?? 0) > 0.5 }
        XCTAssertTrue(isFilled(used.minY + 4), "字上有底色")
        XCTAssertTrue(isFilled(fragment.maxY - 2), "行与行之间连成一片，没有一条条的缝")
        XCTAssertTrue(isFilled(lastUsed.maxY + 2), "最后一行字底下也留出半个行距")
        XCTAssertFalse(isFilled(lastUsed.maxY + paragraph.lineSpacing / 2 + 2), "只留半个，不拖一整截")
    }

    /// 选中的底色只到行尾的字，不往右铺到文本框边上（2026-12-12 用户报「为什么会选到空白」）。系统把选中的换行符
    /// 画成从行尾一直填到行矩形右边；浏览器只盖到字的末尾。
    func test_selection_stops_at_the_end_of_the_text_on_each_line() throws {
        let view = MarkdownTextView.make()
        let width: CGFloat = 400
        view.frame = NSRect(x: 0, y: 0, width: width, height: 120)
        view.textContainer?.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        view.textStorage?.setAttributedString(NSAttributedString(string: "短的一行。\n第二段也短。\n", attributes: [
            .font: NSFont.systemFont(ofSize: 14),
        ]))
        view.selectedTextAttributes = [.backgroundColor: NSColor.red]
        view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count))
        let layout = try XCTUnwrap(view.layoutManager)
        layout.ensureLayout(for: try XCTUnwrap(view.textContainer))
        let used = layout.lineFragmentUsedRect(forGlyphAt: 0, effectiveRange: nil)
        XCTAssertLessThan(used.maxX, width / 2, "第一行的字只占左边一小截")

        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / width
        // 文本视图不画底，有颜色的只有选中底色和字；取字顶上方一点，避开字形。窗口不在前台时选中色是灰的，只看有没有颜色。
        func isSelected(_ x: CGFloat) -> Bool {
            (rep.colorAt(x: Int(x * scale), y: Int((used.minY + 1) * scale))?.alphaComponent ?? 0) > 0.5
        }
        XCTAssertTrue(isSelected(used.minX + 2), "字上有选中底色")
        XCTAssertFalse(isSelected(used.maxX + 20), "行尾以后不铺底色")
        XCTAssertFalse(isSelected(width - 10), "不铺到文本框右边")
    }

    // MARK: 拖选途中的高亮（2026-12-17 用户截图：行底留一条细带、行尾空白处多出一小块）

    private static let dragged = """
        #2231 那条请作者变基的评论没发，因为作者 02:38 已经自己变基了。合并子代理正在按 #2240 → #2238 → #2231 的顺序处理：

        - #2240（插件静态路由沙箱的修复）CI 全绿，报告见附件。
        - #2238 已变基并解决了和 #2229 的冲突，冲突的解法经过独立审查。
        """

    /// 把画面画进 `rep` 的 `rect` 这一块（先擦干净），别处留着原来的：和窗口重画报脏的那一块一样。
    private func redraw(_ rect: NSRect, of view: NSView, into rep: NSBitmapImageRep) throws {
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        let x0 = max(0, Int((rect.minX * scale).rounded(.down))), x1 = min(rep.pixelsWide, Int((rect.maxX * scale).rounded(.up)))
        let y0 = max(0, Int((rect.minY * scale).rounded(.down))), y1 = min(rep.pixelsHigh, Int((rect.maxY * scale).rounded(.up)))
        guard x1 > x0, y1 > y0 else { return }
        let dirty = NSRect(x: CGFloat(x0) / scale, y: CGFloat(y0) / scale, width: CGFloat(x1 - x0) / scale, height: CGFloat(y1 - y0) / scale)
        let part = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: dirty))
        view.cacheDisplay(in: dirty, to: part)
        let source = try XCTUnwrap(part.bitmapData), target = try XCTUnwrap(rep.bitmapData)
        let pixel = rep.bitsPerPixel / 8
        XCTAssertEqual(part.bitsPerPixel, rep.bitsPerPixel)
        XCTAssertEqual(part.pixelsWide, x1 - x0)
        for row in 0..<min(y1 - y0, part.pixelsHigh) {
            memcpy(target + (y0 + row) * rep.bytesPerRow + x0 * pixel, source + row * part.bytesPerRow, (x1 - x0) * pixel)
        }
    }

    /// 记下 TextKit 给文本视图报的脏矩形（报到系统那一层的，也就是真正会重画的）。
    private func recordingInvalidation(of view: NSTextView, _ body: () -> Void) throws -> [NSRect] {
        final class Log { var rects: [NSRect] = [] }
        let log = Log()
        let selector = NSSelectorFromString("setNeedsDisplayInRect:avoidAdditionalLayout:")
        let method = try XCTUnwrap(class_getInstanceMethod(NSTextView.self, selector))
        typealias Function = @convention(c) (NSTextView, Selector, NSRect, Bool) -> Void
        let original = method_getImplementation(method)
        let call = unsafeBitCast(original, to: Function.self)
        let block: @convention(block) (NSTextView, NSRect, Bool) -> Void = { target, rect, flag in
            if target === view { log.rects.append(rect) }
            call(target, selector, rect, flag)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
        defer { method_setImplementation(method, original) }
        body()
        return log.rects
    }

    /// 拖选时每一步只重画报脏的那几块：累积出来的画面要和整份重画的一模一样，不留上一步的残迹。
    func test_dragging_a_selection_leaves_no_stale_highlight() async throws {
        let (window, root) = try await host(Self.dragged)
        defer { window.close() }
        let view = try XCTUnwrap(textViews(in: root).first)
        window.makeFirstResponder(view)
        let source = view.string as NSString
        let second = source.range(of: "#2240 →").location, third = source.range(of: "（插件").location
        let start = source.range(of: "请作者").location
        let steps: [NSRange] = [
            NSRange(location: second, length: 12), NSRange(location: second, length: 0),
            NSRange(location: start, length: 6), NSRange(location: start, length: second - start + 4),
            NSRange(location: start, length: third - start), NSRange(location: start, length: second - start + 9),
            NSRange(location: start, length: 3), NSRange(location: 0, length: source.length), NSRange(location: 0, length: 0),
        ]
        view.setSelectedRange(NSRange(location: 0, length: 0))
        let screen = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: screen)
        for (index, step) in steps.enumerated() {
            let dirty = try recordingInvalidation(of: view) { view.setSelectedRange(step) }
            XCTAssertFalse(dirty.isEmpty, "第 \(index) 步：选区变了要报脏")
            for rect in dirty { try redraw(rect, of: view, into: screen) }
            let fresh = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: fresh)
            var stale = Set<Int>()
            let a = try XCTUnwrap(screen.bitmapData), b = try XCTUnwrap(fresh.bitmapData)
            for y in 0..<fresh.pixelsHigh {
                for x in 0..<(fresh.bytesPerRow) where abs(Int(a[y * screen.bytesPerRow + x]) - Int(b[y * fresh.bytesPerRow + x])) > 24 {
                    stale.insert(y)
                    break
                }
            }
            XCTAssertTrue(stale.isEmpty, "第 \(index) 步留下残迹，像素行 \(stale.sorted())")
        }

        // 只重画第一行那一条：下一行伸上来的半个行距也要画到，不缺一条。
        view.setSelectedRange(NSRange(location: 0, length: source.length))
        let whole = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: whole)
        let line = try XCTUnwrap(view.layoutManager).lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let before = try XCTUnwrap(whole.bitmapData).withMemoryRebound(to: UInt8.self, capacity: 1) {
            Data(bytes: $0, count: whole.bytesPerRow * whole.pixelsHigh)
        }
        try redraw(NSRect(x: 0, y: line.minY, width: view.bounds.width, height: line.height - 1), of: view, into: whole)
        let after = Data(bytes: try XCTUnwrap(whole.bitmapData), count: before.count)
        XCTAssertFalse(zip(before, after).contains { abs(Int($0) - Int($1)) > 24 }, "只重画一行时，行与行之间缺了一条底色")
    }

    /// 从一行中间起选到后面几行：行尾以后的空白处什么都不画（上一行的矩形碰到下一行，不该在那里画出空行的记号）。
    func test_selection_draws_nothing_past_the_end_of_a_line() async throws {
        let (window, root) = try await host(Self.dragged)
        defer { window.close() }
        let view = try XCTUnwrap(textViews(in: root).first)
        window.makeFirstResponder(view)
        let layout = try XCTUnwrap(view.layoutManager)
        let length = (view.string as NSString).length
        var lines: [(used: NSRect, fragment: NSRect)] = []
        layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { fragment, used, _, _, _ in
            lines.append((used, fragment))
        }
        XCTAssertGreaterThan(lines.count, 4)
        for start in stride(from: 0, to: length - 1, by: 1) {
            view.setSelectedRange(NSRange(location: start, length: length - start))
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / view.bounds.width
            for (index, line) in lines.enumerated() {
                let y = Int((line.used.minY + view.textContainerOrigin.y + 6) * scale)
                guard y < rep.pixelsHigh else { continue }
                for x in stride(from: Int((line.used.maxX + 1) * scale), to: rep.pixelsWide, by: 2)
                where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
                    XCTFail("从第 \(start) 个字选起，第 \(index) 行行尾以后 x=\(CGFloat(x) / scale) 处有底色")
                    return
                }
            }
        }
    }

    /// 表格的字比正文小一点，但不小到费眼（2026-12-12 用户报「表格的字有点小」：12.25 → 13）。
    func test_transcript_table_text_is_13pt() throws {
        XCTAssertEqual(MarkdownStyle.transcript.tableFontSize, 13)
        let textKit = MarkdownTextKitStyle(.transcript, environment: EnvironmentValues())
        XCTAssertEqual(try XCTUnwrap(textKit.table).font.pointSize, 13)
    }

    /// 记录比侧栏对话松：正文 14pt 行高 21（1.5 倍，2026-12-12 用户定）、段与段之间、列表项之间都留出空，表格行不挤。
    func test_transcript_is_roomier_than_the_side_chat() {
        let transcript = MarkdownStyle.transcript, chat = MarkdownStyle.chat
        XCTAssertEqual(NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 14)) + transcript.lineSpacing, 21)
        XCTAssertGreaterThan(transcript.lineSpacing, chat.lineSpacing)
        XCTAssertGreaterThan(transcript.blockSpacing, chat.blockSpacing)
        XCTAssertGreaterThan(transcript.listItemSpacing, chat.listItemSpacing)
        XCTAssertGreaterThan(transcript.tableCellPadding.vertical, chat.tableCellPadding.vertical)
        XCTAssertEqual(chat.inlineCodePadding, 0, "侧栏对话走一块一个 Text 的排版，不认这个")
    }

    /// 和原来一块一个 `Text` 的排版差不多高：懒栈第一次量高就是这个数，量错了往回翻会跳。
    func test_height_matches_the_per_block_layout() {
        func height(_ view: some View) -> CGFloat {
            NSHostingView(rootView: view.font(.system(size: ConsoleMarkdown.fontSize)).frame(width: Self.width)).fittingSize.height
        }
        let perBlock = height(MarkdownBlocks(document: Document(parsing: Self.message), style: .console))
        let selectable = height(MarkdownSelectableBlocks(text: Self.message, style: .console))
        XCTAssertGreaterThan(selectable, 100)
        XCTAssertEqual(selectable, perBlock, accuracy: 4, "新旧排版的高度：\(selectable) 对 \(perBlock)")
    }

    // MARK: 链接

    func test_clicking_a_link_opens_it() async throws {
        var opened: [URL] = []
        let (window, view) = try await host("评论在 https://github.com/0xJacky/nginx-ui 之后再看") { opened.append($0) }
        defer { window.close() }
        let text = try XCTUnwrap(textViews(in: view).first)
        let point = try windowPoint(of: "github", in: text)
        NSApp.postEvent(try mouse(.leftMouseUp, at: point, in: window), atStart: false)
        text.mouseDown(with: try mouse(.leftMouseDown, at: point, in: window))
        XCTAssertEqual(opened.map(\.absoluteString), ["https://github.com/0xJacky/nginx-ui"])
    }

    /// 没选中东西时右键不出文本视图自己的菜单（交给消息上的「拷贝文字」）；选中了才是系统的那一套。
    func test_context_menu_only_with_a_selection() async throws {
        let (window, view) = try await host(Self.message)
        defer { window.close() }
        let text = try XCTUnwrap(textViews(in: view).first)
        let event = try mouse(.rightMouseDown, at: try windowPoint(of: "哨兵", in: text), in: window)
        XCTAssertNil(text.menu(for: event))
        text.selectAll(nil)
        XCTAssertNotNil(text.menu(for: event))
    }

    /// 没选中东西时右键落到消息上的菜单（记录里每一行的「拷贝文字」）：文本视图不出自己的菜单，`NSView` 就把右键
    /// 交给上一层，SwiftUI 的宿主视图在那里给出它的菜单。不真的弹出来：弹着的菜单会把测试卡在跟踪循环里。
    func test_right_click_without_a_selection_reaches_the_row_menu() async throws {
        let root = ConsoleMarkdown(text: Self.message)
            .contextMenu { Button("拷贝整条") {} }
            .frame(width: Self.width, height: 400, alignment: .topLeading)
        let view = NSHostingView(rootView: root)
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 400), contentView: view,
                                      key: true, placement: .transparentOnScreen(cursorAt: ProbeWindow.mouseBlindOrigin))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        let text = try XCTUnwrap(textViews(in: view).first)
        let event = try mouse(.rightMouseDown, at: try windowPoint(of: "哨兵", in: text), in: window)
        XCTAssertNil(text.menu(for: event))
        var menu: NSMenu?
        var ancestor = text.superview
        while let current = ancestor, menu == nil {
            menu = current.menu(for: event)
            ancestor = current.superview
        }
        XCTAssertEqual(menu?.items.map(\.title), ["拷贝整条"])
    }

    /// 文本视图自己不滚：滚轮传给外面的列表。
    func test_scroll_wheel_goes_to_the_enclosing_list() async throws {
        let root = ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(0..<12, id: \.self) { _ in ConsoleMarkdown(text: Self.message) }
            }
        }
        .frame(width: Self.width, height: 300)
        let view = NSHostingView(rootView: root)
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 300), contentView: view,
                                      key: true, placement: .transparentOnScreen(cursorAt: ProbeWindow.mouseBlindOrigin))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        let text = try XCTUnwrap(textViews(in: view).first)
        let scroll = try XCTUnwrap(text.enclosingScrollView, "SwiftUI 的滚动视图换了实现")
        let before = scroll.contentView.bounds.origin.y
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -80, wheel2: 0, wheel3: 0))
        text.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThan(abs(scroll.contentView.bounds.origin.y - before), 10)
    }

    /// 不给宽度时是不折行的大小：用户气泡先这样量出贴身的宽度（`AgentHuggingWidth`）。
    func test_unconstrained_size_hugs_the_text() {
        let style = MarkdownTextKitStyle(.console, environment: EnvironmentValues())
        let built = MarkdownAttributedBuilder.build(Array(Document(parsing: "一句短话").blockChildren), style: style)
        let content = MarkdownTextContent(text: built.text, topInset: built.topInset)
        let natural = content.fittingSize(width: nil)
        XCTAssertLessThan(natural.width, 120)
        XCTAssertEqual(content.fittingSize(width: natural.width).height, natural.height, "按量出来的宽度排：还是一行")
        XCTAssertEqual(content.fittingSize(width: 400).width, 400, "给了宽度就占满：空白处也能起手拖选")
    }

    /// 量出来的高度就是文本视图排出来的高度（量高用另一套排版对象，懒栈量没出现过的行时视图还没建）。
    func test_measured_height_is_what_the_text_view_lays_out() async throws {
        let (window, view) = try await host(Self.message)
        defer { window.close() }
        let text = try XCTUnwrap(textViews(in: view).first)
        let layout = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
        layout.ensureLayout(for: container)
        XCTAssertEqual(container.size.width, Self.width, accuracy: 0.5, "排版的宽度跟着视图")
        XCTAssertEqual(text.frame.height, layout.usedRect(for: container).height.rounded(.up) + text.textContainerOrigin.y,
                       accuracy: 0.5)
    }

    /// 切换外观：文字按新的外观重拼（颜色是当场解出来写进属性里的，不会自己跟着变）。
    func test_colors_follow_the_color_scheme() async throws {
        func root(_ scheme: ColorScheme) -> some View {
            ConsoleMarkdown(text: "一段正文").environment(\.colorScheme, scheme)
                .frame(width: Self.width, height: 60, alignment: .topLeading)
        }
        let view = NSHostingView(rootView: root(.light))
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 60), contentView: view,
                                      key: false, placement: .transparentOnScreen(cursorAt: ProbeWindow.mouseBlindOrigin))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        func brightness() throws -> CGFloat {
            let text = try XCTUnwrap(textViews(in: view).first)
            let color = try XCTUnwrap(text.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
            return try XCTUnwrap(color.usingColorSpace(.sRGB)).brightnessComponent
        }
        XCTAssertLessThan(try brightness(), 0.4, "浅色下是深色的字")
        view.rootView = root(.dark)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThan(try brightness(), 0.6, "深色下是浅色的字")
    }
    // MARK: 记录里的表格

    private static let tableMessage = """
        前面一段。

        | 方案 | 说明 |
        | --- | --- |
        | 降低预算 | 把 `eagerTailHeight` 降到一屏多一点 |
        | 不动 | — |

        后面一段。
        """

    private func hostTranscript(_ text: String, width: CGFloat = 600) async throws -> (NSWindow, NSView) {
        let root = AgentTranscriptMarkdown(text: text, style: .transcript)
            .textSelection(.enabled)
            .frame(width: width, height: 400, alignment: .topLeading)
        let view = NSHostingView(rootView: root)
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: width, height: 400), contentView: view,
                                      key: false, placement: .transparentOnScreen(cursorAt: ProbeWindow.mouseBlindOrigin))
        window.isReleasedWhenClosed = false
        try await Task.sleep(for: .milliseconds(300))
        view.layoutSubtreeIfNeeded()
        return (window, view)
    }

    /// 记录里的表格和前后的文字排进同一个文本视图，不再是一格一个（带代码的格子是好几个）SwiftUI 的 `Text`。
    /// 原来打开一份带表格的记录，主线程大半花在建这些视图上（2026-12-11 用户报「点了之后过好一会才显示 Markdown」：
    /// 一条 14 行表格的回答 204 个 NSView、87 ms → 7 个、23 ms）。视图数钉在这里：再长出一格一个视图就是退回去了。
    func test_transcript_tables_are_laid_out_in_the_text_view() async throws {
        let blocks = Array(Document(parsing: Self.tableMessage).blockChildren)
        XCTAssertEqual(MarkdownTextSegment.split(blocks, tablesAsText: true).count, 1)
        XCTAssertEqual(MarkdownTextSegment.split(blocks).count, 3, "别的皮肤（带外框的表格）照旧各画各的")

        let (window, view) = try await hostTranscript(Self.tableMessage)
        defer { window.close() }
        let views = textViews(in: view).filter { $0 is MarkdownTextView }
        XCTAssertEqual(views.count, 1)
        let text = try XCTUnwrap(views.first)
        for piece in ["前面一段。", "方案", "eagerTailHeight", "不动", "后面一段。"] {
            XCTAssertTrue(text.string.contains(piece), "少了「\(piece)」")
        }
        func count(_ view: NSView) -> Int { 1 + view.subviews.reduce(0) { $0 + count($1) } }
        XCTAssertLessThanOrEqual(count(view), 8, "表格不再一格一个视图")

        // 量出来的高度就是文本视图排出来的高度，表格在里面也一样。
        let layout = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
        layout.ensureLayout(for: container)
        XCTAssertEqual(text.frame.height, layout.usedRect(for: container).height.rounded(.up) + text.textContainerOrigin.y,
                       accuracy: 0.5)
        // 两列各占一半：第二列的字从中线往右。
        let left = layout.boundingRect(forGlyphRange: layout.glyphRange(
            forCharacterRange: (text.string as NSString).range(of: "降低预算"), actualCharacterRange: nil), in: container)
        let right = layout.boundingRect(forGlyphRange: layout.glyphRange(
            forCharacterRange: (text.string as NSString).range(of: "把"), actualCharacterRange: nil), in: container)
        XCTAssertEqual(left.minX, 0, accuracy: 1, "第一列贴左")
        XCTAssertGreaterThan(right.minX, 300)
        XCTAssertEqual(left.minY, right.minY, accuracy: 6, "同一行的格子在同一行上")
    }

    /// 窄列里开头就是一段排不下一行的代码：代码从第一行排起，不在它前面折行空出一行。
    func test_a_cell_starting_with_long_code_has_no_empty_first_line() async throws {
        let (window, view) = try await hostTranscript("""
            | # | 位置 | 说明 |
            |---|---|---|
            | 1 | `CodeHighlighter.attributed(code:language:)withAVeryLongNameThatWraps` | 后台编译 |
            """, width: 420)
        defer { window.close() }
        let text = try XCTUnwrap(textViews(in: view).first { $0 is MarkdownTextView })
        let layout = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
        layout.ensureLayout(for: container)
        func top(_ needle: String) -> CGFloat {
            layout.boundingRect(forGlyphRange: layout.glyphRange(
                forCharacterRange: (text.string as NSString).range(of: needle), actualCharacterRange: nil), in: container).minY
        }
        XCTAssertEqual(top("CodeHigh"), top("后台编译"), accuracy: 6, "代码和同一行别的格子的第一行齐")
    }

    /// 选区能从表格前面一直选到后面；拷出来一行表格是一行，格子之间是制表符。
    func test_copying_a_transcript_table_keeps_rows_on_one_line() async throws {
        let (window, view) = try await hostTranscript(Self.tableMessage)
        defer { window.close() }
        let text = try XCTUnwrap(textViews(in: view).first { $0 is MarkdownTextView })
        text.selectAll(nil)
        XCTAssertEqual(copied(from: text),
                       "前面一段。\n方案\t说明\n降低预算\t把 eagerTailHeight 降到一屏多一点\n不动\t—\n后面一段。")
    }

    /// 带表格的文字没有「不折行的宽度」（列按容器宽度分）：不限宽时要一个有限的、够宽的数，外面给多宽占多宽。
    func test_unconstrained_size_with_a_table_is_finite() {
        let style = MarkdownTextKitStyle(.transcript, environment: EnvironmentValues())
        let built = MarkdownAttributedBuilder.build(Array(Document(parsing: Self.tableMessage).blockChildren), style: style)
        let content = MarkdownTextContent(text: built.text, topInset: built.topInset)
        XCTAssertTrue(content.hasTable)
        let natural = content.fittingSize(width: nil)
        XCTAssertEqual(natural.width, MarkdownTextContent.tableIdealWidth)
        XCTAssertLessThan(natural.height, 400)
        XCTAssertFalse(MarkdownTextContent(text: build("一句短话"), topInset: 0).hasTable)
    }
}
