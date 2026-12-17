import AppKit
import Markdown
import SwiftUI

/// 记录里的一段 Markdown，文字能连着选（Mac；`AgentTranscriptMarkdown` 用它）。
///
/// SwiftUI 的选中出不了一个 `Text`，而 `MarkdownBlocks` 里每个段落、标题、列表项各是一个 `Text`：拖选只能选到一段、
/// 一个列表项（2026-12-07 用户报）。这里把连着的文字块排进同一个文本视图（`MarkdownSelectableText`），选区能跨段落、
/// 标题、列表；代码块、表格、图片卡照旧各画各的（`MDBlockView`），选区到它们那里断开。跨消息仍然选不了。
/// 开放式表格（`MarkdownStyle.opensTables`，记录用的）例外：也排进文本视图（`MarkdownAttributedBuilder` 的表格），
/// 不是一格一个 SwiftUI 的 `Text`——那样一张表几百个视图，打开一份带表格的记录慢在这里。
///
/// 文件预览和流式的侧栏对话还是 `MarkdownBlocks`：预览一份文档上万块（一段一个文本视图撑不住），
/// 流式每一批都整段重排。
struct MarkdownSelectableBlocks: View {
    /// 整段原文：解析结果、拼好的文字都按它缓存（`MarkdownDocumentCache.transcript` / `MarkdownTextContentCache`）。
    let text: String
    let style: MarkdownStyle

    var body: some View {
        let document = MarkdownDocumentCache.transcript.document(for: text)
        VStack(alignment: .leading, spacing: style.blockSpacing) {
            let segments = MarkdownTextSegment.split(Array(document.blockChildren), tablesAsText: style.opensTables)
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                switch segment {
                case .text(let blocks): MarkdownSelectableText(source: text, segment: index, blocks: blocks, style: style)
                case .block(let block): MDBlockView(block: block, style: style)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 连着的几块文字：一个只读、可选中的文本视图。
///
/// 文本视图不参与量高，放在叠加层里：大小由 `MarkdownTextSizing` 拿拼好的文字（`MarkdownTextContent`）当场排出来，
/// 文本视图给多大占多大。AppKit 的视图放进布局里的话，它在这一行第一次出现时才建出来，建好那一下这一行要重新量高
/// （量出来一样也算），懒栈跟着重估没出现过的行，整份聊天的高度在往回翻时每出现一行变一次，滚动条跟着跳
/// （`ConsoleChatScrollTests.testScrollingBackKeepsTheDocumentHeight`：往回翻 4860pt 变 8～11 次 → 0）。
struct MarkdownSelectableText: View {
    let source: String
    /// 这一段在消息里是第几段（和原文一起当缓存的键）。
    let segment: Int
    let blocks: [Markup]
    let style: MarkdownStyle
    // 字体、颜色要按当前环境解出来。只依赖用得到的这几项，不依赖整个环境（别的东西一变就要重算）。
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.font) private var font
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.markdownPathLinks) private var pathLinks

    var body: some View {
        let resolved = MarkdownTextKitStyle(style, font: font, fontContext: fontContext,
                                            colorScheme: colorScheme, pathLinks: pathLinks)
        let content = MarkdownTextContentCache.transcript.content(
            for: MarkdownTextContentCache.Key(text: source, segment: segment, style: resolved)) {
                let built = MarkdownAttributedBuilder.build(blocks, style: resolved)
                return MarkdownTextContent(text: built.text, topInset: built.topInset)
            }
        // 叠加层不参与量高，见上面的说明。别改成把文本视图放进 `MarkdownTextSizing` 里面。
        MarkdownTextSizing(content: content) {}
            .overlay { MarkdownTextHost(content: content) }
    }
}

/// 一段拼好的文字和它量过的尺寸。引用类型：同一段文字在多次 body 之间是同一份，文本视图靠它判断要不要换内容。
///
/// 量尺寸不限线程（带锁）：`Layout` 的量法不保证在主线程上叫。
nonisolated final class MarkdownTextContent: @unchecked Sendable {
    let text: NSAttributedString
    /// 第一段是标题时上面留的空（见 `MarkdownAttributedBuilder`）。
    let topInset: CGFloat
    private let lock = NSLock()
    /// 最近量过的宽度（nil = 不限宽）。一段文字通常只按一两个宽度量。
    private var measured: [(width: CGFloat?, size: CGSize)] = []

    /// 文字里有排成表格的段落（`MarkdownAttributedBuilder` 的开放式表格）。
    let hasTable: Bool
    static let tableIdealWidth: CGFloat = 8_192
    /// 选中底色往行矩形外面伸出多少（行距的一半，见 `MarkdownLayoutManager.fillBackgroundRectArray`）。
    let highlightOverhang: CGFloat

    init(text: NSAttributedString, topInset: CGFloat) {
        self.text = text
        self.topInset = topInset
        var found = false
        var spacing: CGFloat = 0
        text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            guard let style = value as? NSParagraphStyle else { return }
            if !style.textBlocks.isEmpty { found = true }
            spacing = max(spacing, style.lineSpacing)
        }
        hasTable = found
        highlightOverhang = spacing / 2
    }

    /// 给了宽度就占满它（空白处也能起手拖选）、高度按这个宽度排出来；没给宽度就是不折行的大小
    /// （用户气泡先这样量出贴身的宽度，见 `AgentHuggingWidth`）。
    func fittingSize(width: CGFloat?) -> CGSize {
        let width = width.flatMap { $0.isFinite ? $0 : nil }
        // 排不下一个字的宽度（布局途中的试探）：不为它把整段排成一字一行。
        if let width, width < 8 { return CGSize(width: max(width, 0), height: 0) }
        return lock.withLock {
            if let hit = measured.first(where: { $0.width == width }) { return hit.size }
            // 不折行要多宽：按字符串量（缩进、制表位都算在内），再按这个宽度排一遍取高度，和摆出来的是同一套排版。
            // 里面有表格（列按容器宽度的比例分）就没有「不折行的宽度」：要一个比哪块屏都宽的数，外面给多宽占多宽。
            let fitted = width ?? (hasTable ? Self.tableIdealWidth : text.boundingRect(
                with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin]).width.rounded(.up))
            let size = CGSize(width: fitted, height: MarkdownTextMeasurer.height(of: text, width: fitted) + topInset)
            measured.append((width, size))
            if measured.count > 4 { measured.removeFirst() }
            return size
        }
    }
}

/// 量一段文字按某个宽度排出来多高：一套共用的排版对象（带锁），文本容器的配置同 `MarkdownTextView`，
/// 量出来的和显示的对得上。
nonisolated enum MarkdownTextMeasurer {
    private static let lock = NSLock()
    nonisolated(unsafe) private static let storage = NSTextStorage()
    nonisolated(unsafe) private static let layout = NSLayoutManager()
    nonisolated(unsafe) private static let container: NSTextContainer = {
        let container = makeContainer()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        return container
    }()

    /// 文本容器的配置：量高和显示用同一种。
    static func makeContainer() -> NSTextContainer {
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        // 宽度由用的人自己设（文本视图见 `syncContainerWidth`）：尺寸没变的布局也要对得上。
        container.widthTracksTextView = false
        return container
    }

    static func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        lock.withLock {
            container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            storage.setAttributedString(text)
            layout.ensureLayout(for: container)
            let height = layout.usedRect(for: container).height.rounded(.up)
            // 不留着这段文字：下一次量之前它只是占内存。
            storage.setAttributedString(NSAttributedString())
            return height
        }
    }
}

/// 拼好的文字的缓存（只在主线程用），先进先出淘汰。键是「整段原文 + 第几段 + 解出来的样式」：
/// 外观、字号一变键就变，不会拿到旧颜色的文字。
final class MarkdownTextContentCache {
    /// 对话记录、控制台聊天共用的一份（同 `MarkdownDocumentCache.transcript`）。
    static let transcript = MarkdownTextContentCache(capacity: 512)

    struct Key: Hashable {
        let text: String
        let segment: Int
        let style: MarkdownTextKitStyle
    }

    private let capacity: Int
    private var contents: [Key: MarkdownTextContent] = [:]
    private var order: [Key] = []

    init(capacity: Int) {
        self.capacity = capacity
    }

    func content(for key: Key, build: () -> MarkdownTextContent) -> MarkdownTextContent {
        if let hit = contents[key] { return hit }
        let built = build()
        contents[key] = built
        order.append(key)
        if order.count > capacity { contents.removeValue(forKey: order.removeFirst()) }
        return built
    }
}

/// 占位：大小按文字算（`MarkdownTextContent.fittingSize`），自己什么都不画，文本视图叠在它上面。
private struct MarkdownTextSizing: Layout {
    let content: MarkdownTextContent

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        content.fittingSize(width: proposal.width)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {}
}

private struct MarkdownTextHost: NSViewRepresentable {
    let content: MarkdownTextContent

    func makeNSView(context: Context) -> MarkdownTextView {
        let view = MarkdownTextView.make()
        apply(to: view, context: context)
        return view
    }

    func updateNSView(_ view: MarkdownTextView, context: Context) {
        apply(to: view, context: context)
    }

    /// 给多大占多大（叠加层给的就是 `MarkdownTextSizing` 的大小）。
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownTextView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: content.fittingSize(width: proposal.width))
    }

    private func apply(to view: MarkdownTextView, context: Context) {
        view.show(content)
        let openURL = context.environment.openURL
        view.onOpenLink = { openURL($0) }
    }
}

/// 只读、可选中的 Markdown 文本视图（TextKit 1，和量高的那一套同一种排版，见 `MarkdownTextMeasurer`）。
///
/// 不在滚动视图里，自己不滚：滚轮照常传给外面的列表。拷贝、拖出去的都是纯文字（列表符号留着），
/// 不带我们的字体和颜色——贴进别的 App 不该是深色底上的白字。
final class MarkdownTextView: NSTextView {
    /// 点了链接（网址，或 `uterm-path:` 的路径）。
    var onOpenLink: ((URL) -> Void)?

    /// 文本容器不归文本视图所有（`init(frame:textContainer:)`），整套排版对象靠它留着。
    private var ownedStorage: NSTextStorage?
    private var content: MarkdownTextContent?

    static func make() -> MarkdownTextView {
        let storage = NSTextStorage()
        let layout = MarkdownLayoutManager()
        let container = MarkdownTextMeasurer.makeContainer()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)

        let view = MarkdownTextView(frame: .zero, textContainer: container)
        view.ownedStorage = storage
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.autoresizingMask = []
        view.allowsUndo = false
        view.usesFindBar = false
        view.isAutomaticLinkDetectionEnabled = false
        view.displaysLinkToolTips = false
        // 链接的颜色在文字的属性里（`MarkdownAttributedBuilder`）；这里只换光标，不要系统默认的蓝字加下划线。
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        return view
    }

    /// 换一份文字（同一份就不动）。原来选中的那一截没变（流式往后长）就留着选区。
    func show(_ content: MarkdownTextContent) {
        guard content !== self.content, let storage = textStorage else { return }
        self.content = content
        let text = content.text
        let selection = selectedRange()
        let keeps = selection.length > 0 && NSMaxRange(selection) <= text.length
            && (storage.string as NSString).substring(with: selection) == (text.string as NSString).substring(with: selection)
        storage.setAttributedString(text)
        setSelectedRange(keeps ? selection : NSRange(location: 0, length: 0))
        needsLayout = true
        needsDisplay = true
    }

    private func syncContainerWidth() {
        guard let container = textContainer, bounds.width > 0, container.size.width != bounds.width else { return }
        container.size = NSSize(width: bounds.width, height: CGFloat.greatestFiniteMagnitude)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        syncContainerWidth()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncContainerWidth()
    }

    /// 选中底色上下各伸出行矩形半个行距，TextKit 却只按行矩形报脏：不一起重画，选区缩回去时伸出去的那条细带
    /// 就留在上一行底下（2026-12-17 用户截图）。
    override func setNeedsDisplay(_ rect: NSRect, avoidAdditionalLayout flag: Bool) {
        super.setNeedsDisplay(rect.insetBy(dx: 0, dy: -(content?.highlightOverhang ?? 0).rounded(.up)),
                              avoidAdditionalLayout: flag)
    }

    /// 第一段是标题时上面留的空（TextKit 不给第一段加段前距）。
    override var textContainerOrigin: NSPoint { NSPoint(x: 0, y: content?.topInset ?? 0) }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    /// 焦点到了别处（点了另一条消息、输入框）：选区不留着，不然每个文本视图各留一块灰的。
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, selectedRange().length > 0 { setSelectedRange(NSRange(location: 0, length: 0)) }
        return resigned
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL { onOpenLink?(url) }
    }

    /// 没选中东西时不出文本视图自己的菜单，右键交给外面（消息上的「拷贝文字」）。
    override func menu(for event: NSEvent) -> NSMenu? {
        selectedRange().length > 0 ? super.menu(for: event) : nil
    }

    // MARK: 拷贝

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string else { return super.writeSelection(to: pboard, type: type) }
        let text = selectedRanges.map { plainText(in: $0.rangeValue) }.joined(separator: "\n")
        return pboard.setString(text, forType: .string)
    }

    /// 选中的这一截拷出去的文字。表格一格是一段：同一行的格子之间换成制表符（贴进表格软件是一行一行的），行与行之间才换行。
    private func plainText(in range: NSRange) -> String {
        let source = string as NSString
        guard let storage = textStorage, content?.hasTable == true else { return Self.plainText(source.substring(with: range)) }
        func cell(at index: Int) -> NSTextTableBlock? {
            guard index < storage.length else { return nil }
            let style = storage.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle
            return style?.textBlocks.last as? NSTextTableBlock
        }
        var pieces: [String] = []
        var start = range.location
        var search = range
        while search.length > 0 {
            let found = source.range(of: "\n", range: search)
            guard found.location != NSNotFound else { break }
            search = NSRange(location: NSMaxRange(found), length: NSMaxRange(range) - NSMaxRange(found))
            guard let before = cell(at: found.location), let after = cell(at: NSMaxRange(found)),
                  before.table === after.table, before.startingRow == after.startingRow else { continue }
            pieces.append(Self.plainText(source.substring(with: NSRange(location: start, length: found.location - start))))
            start = NSMaxRange(found)
        }
        pieces.append(Self.plainText(source.substring(with: NSRange(location: start, length: NSMaxRange(range) - start))))
        return pieces.joined(separator: "\t")
    }

    /// 排版用的记号换回普通文字：段内换行（U+2028）是换行，列表符号后面的制表符是一个空格，行内代码两头垫的零宽字（连同前面的零宽空格）去掉。
    static func plainText(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: MarkdownAttributedBuilder.inlineCodeBreak + MarkdownAttributedBuilder.inlineCodeSpacer,
                                  with: "")
            .replacingOccurrences(of: MarkdownAttributedBuilder.inlineCodeSpacer, with: "")
    }
}

/// 画 TextKit 自己不画的两样：行内代码的底色（只垫字的高度）、引用块左边的竖线。
nonisolated final class MarkdownLayoutManager: NSLayoutManager {
    /// 选中空行时画的那一小截有多宽。
    private static let emptyLineMark: CGFloat = 4

    /// 正在画的这一轮的原点：`fillBackgroundRectArray` 拿到的矩形已经平移过，按行切的时候要同样平移。
    private var drawingOrigin = NSPoint.zero

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        drawingOrigin = origin
        // 下一行的选中底色往上伸进这一行：只重画这一行时也要把下一行算进来，不然那半个行距缺一条。
        var withNextLine = glyphsToShow
        let next = NSMaxRange(glyphsToShow)
        if next < numberOfGlyphs {
            var line = NSRange()
            _ = lineFragmentRect(forGlyphAt: next, effectiveRange: &line)
            withNextLine = NSUnionRange(glyphsToShow, line)
        }
        super.drawBackground(forGlyphRange: withNextLine, at: origin)
        guard let storage = textStorage else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)

        storage.enumerateAttribute(.markdownInlineCode, in: characters) { value, range, _ in
            guard let color = value as? NSColor,
                  let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return }
            let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            color.setFill()
            enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, container, lineGlyphs, _ in
                let part = NSIntersectionRange(glyphs, lineGlyphs)
                guard part.length > 0 else { return }
                var bounds = self.boundingRect(forGlyphRange: part, in: container)
                // 两头垫的零宽字（`MarkdownAttributedBuilder.inlineCodeSpacer`）宽度里含着和旁边的字之间的空，底色不画到那里。
                if self.isInlineCodeSpacer(glyphAt: part.location, in: storage) {
                    bounds.origin.x += MarkdownAttributedBuilder.inlineCodeGap
                    bounds.size.width -= MarkdownAttributedBuilder.inlineCodeGap
                }
                if self.isInlineCodeSpacer(glyphAt: NSMaxRange(part) - 1, in: storage) {
                    bounds.size.width -= MarkdownAttributedBuilder.inlineCodeGap
                }
                let baseline = fragment.minY + self.location(forGlyphAt: part.location).y
                let rect = NSRect(x: bounds.minX + origin.x, y: baseline - font.ascender - 1 + origin.y,
                                  width: max(bounds.width, 0), height: font.ascender - font.descender + 2)
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            }
        }

        drawQuoteBars(in: storage, characters: characters, origin: origin)
    }

    /// 选中的底色（和 `.backgroundColor`）按行画、只盖字的高度：系统按整个行矩形填，行距放宽以后底色把行与行之间的空
    /// 也包进去，几行连成一整块（2026-12-11 用户报）。每一行从字顶画到字底（行矩形减去下面的行距；段距本来就不在里面），
    /// 横向从系统给的起点画到这一行字的末尾。
    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<NSRect>, count rectCount: Int,
                                          forCharacterRange charRange: NSRange, color: NSColor) {
        guard let storage = textStorage, rectCount > 0, charRange.length > 0 else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }
        let rects = Array(UnsafeBufferPointer(start: rectArray, count: rectCount))
        let origin = drawingOrigin
        var trimmed: [NSRect] = []
        var matched = false
        let glyphs = glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        enumerateLineFragments(forGlyphRange: glyphs) { fragment, used, _, lineGlyphs, _ in
            let line = fragment.offsetBy(dx: origin.x, dy: origin.y)
            let last = NSMaxRange(lineGlyphs) >= self.numberOfGlyphs
            let spacing = last ? 0 : (storage.attribute(.paragraphStyle, at: self.characterIndexForGlyph(at: lineGlyphs.location),
                                                        effectiveRange: nil) as? NSParagraphStyle)?.lineSpacing ?? 0
            // 照浏览器的做法：行距一半在字上面、一半在字下面，底色连成一片、字在中间。TextKit 把行距整个放在每行
            // 下面（最后一行没有），直接用行矩形填，字就贴在底色顶上、下面拖着一截（2026-12-11 用户报「高亮把行距包裹」）；
            // 只盖字又成了一条条（同日用户报「渲染得很奇怪」）。上下各让一半行距，末行下面补回一半。
            let gap = (storage.attribute(.paragraphStyle, at: self.characterIndexForGlyph(at: lineGlyphs.location),
                                         effectiveRange: nil) as? NSParagraphStyle)?.lineSpacing ?? 0
            let top = used.minY - gap / 2 + origin.y
            let bottom = max(top, used.maxY - spacing + gap / 2 + origin.y)
            // 右边只到这一行字的末尾：选中换行符时系统一直填到行矩形右边，浏览器不填（2026-12-12 用户报「为什么会选到空白」）。
            // 空行没有字，留一小截，让人看得出它也选中了。
            let isEmpty = used.width < Self.emptyLineMark
            let end = used.maxX + origin.x
            // 一个矩形算不算这一行的，看它盖没盖住这一行的大半：相邻两行的矩形在边上会有小数误差的重叠，只看「碰没碰到」
            // 就会把上一行的起点用到这一行来，在行尾以后的空白处画出一小块（2026-12-17 用户截图）。
            for rect in rects where min(rect.maxY, line.maxY) - max(rect.minY, line.minY) > min(rect.height, line.height) / 2 {
                matched = true
                let right = min(rect.maxX, isEmpty ? max(end, rect.minX + Self.emptyLineMark) : end)
                guard right > rect.minX else { continue }
                trimmed.append(NSRect(x: rect.minX, y: top, width: right - rect.minX, height: bottom - top))
            }
        }
        // 只选了行尾换行符那一截时，裁完什么都不剩，也不画；对不上任何一行（不该发生）才交给系统。
        guard matched else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }
        guard !trimmed.isEmpty else { return }
        trimmed.withUnsafeBufferPointer { buffer in
            super.fillBackgroundRectArray(buffer.baseAddress!, count: buffer.count, forCharacterRange: charRange, color: color)
        }
    }

    private func isInlineCodeSpacer(glyphAt glyph: Int, in storage: NSTextStorage) -> Bool {
        let index = characterIndexForGlyph(at: glyph)
        guard index < storage.length else { return false }
        return (storage.string as NSString).substring(with: NSRange(location: index, length: 1))
            == MarkdownAttributedBuilder.inlineCodeSpacer
    }

    private func drawQuoteBars(in storage: NSTextStorage, characters: NSRange, origin: NSPoint) {
        // 竖线从这段引用的第一行字顶画到最后一行字底：按整段引用算（重画的可能只是其中几行），
        // 行的矩形里上面带着段前距、下面带着行距，两头各去掉。
        let whole = NSRange(location: 0, length: storage.length)
        var drawn = 0
        storage.enumerateAttribute(.markdownQuoteBars, in: characters) { value, clipped, _ in
            guard let bars = value as? [NSNumber], clipped.location >= drawn else { return }
            var range = clipped
            _ = storage.attribute(.markdownQuoteBars, at: clipped.location, longestEffectiveRange: &range, in: whole)
            drawn = NSMaxRange(range)
            guard let color = storage.attribute(.markdownQuoteBarColor, at: range.location, effectiveRange: nil) as? NSColor
            else { return }
            let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var top: CGFloat?, bottom: CGFloat = 0
            enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, lineGlyphs, _ in
                if top == nil { top = used.minY }
                let last = NSMaxRange(lineGlyphs) >= self.numberOfGlyphs
                let spacing = last ? 0 : (storage.attribute(.paragraphStyle, at: self.characterIndexForGlyph(at: lineGlyphs.location),
                                                            effectiveRange: nil) as? NSParagraphStyle)?.lineSpacing ?? 0
                bottom = used.maxY - spacing
            }
            guard let top, bottom > top else { return }
            color.setFill()
            for bar in bars {
                NSRect(x: CGFloat(bar.doubleValue) + origin.x, y: top + origin.y,
                       width: MarkdownAttributedBuilder.quoteBarWidth, height: bottom - top).fill()
            }
        }
    }
}
