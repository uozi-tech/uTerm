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
        XCTAssertEqual(inner.firstLineHeadIndent, outer.headIndent + 4, accuracy: 0.01, "里层的符号在外层内容下面再进去一点")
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

    /// 选中的底色只盖字，不把行与行之间放宽出来的空包进去（2026-12-11 用户报「选中的时候高亮会把行间距包裹」）。
    /// 选区和 `.backgroundColor` 走同一条 `fillBackgroundRectArray`，这里用后者画进位图，量第一行字底下的那条缝。
    func test_selection_background_leaves_the_line_spacing_uncovered() throws {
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
        XCTAssertLessThan(NSMaxRange(firstLine), layout.numberOfGlyphs, "要折成几行")
        XCTAssertGreaterThanOrEqual(fragment.maxY - (used.maxY - paragraph.lineSpacing), paragraph.lineSpacing - 0.5,
                                    "行矩形里带着行距")

        let size = NSSize(width: 200, height: ceil(layout.usedRect(for: container).height) + 4)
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
        XCTAssertFalse(isFilled(fragment.maxY - 2), "行距那条缝里没有底色")
    }

    /// 记录比侧栏对话松：行高约 1.6 倍、段与段之间、列表项之间都留出空，表格行不挤。
    func test_transcript_is_roomier_than_the_side_chat() {
        let transcript = MarkdownStyle.transcript, chat = MarkdownStyle.chat
        XCTAssertGreaterThanOrEqual(transcript.lineSpacing, 6)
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
}
