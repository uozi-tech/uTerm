import AppKit
import Markdown
import SwiftUI

// 能连着选的 Markdown（Mac）：连着的文字块拼成一份 `NSAttributedString`，交给一个文本视图（`MarkdownSelectableText`）。
// 这个文件是「块 → 富文本」那一半：切段、把 `MarkdownStyle` 换成 AppKit 的字体与颜色、拼文字和段落样式。

/// 一条消息的顶层块切成几段：连着的文字块（标题、段落、列表、引用）并成一段，一段一个文本视图，选区能跨块；
/// 代码块、表格、图片卡、分隔线各自是一段，照旧由 `MDBlockView` 画，选区到它们那里断开。
nonisolated enum MarkdownTextSegment {
    case text([Markup])
    case block(Markup)

    static func split(_ blocks: [Markup]) -> [MarkdownTextSegment] {
        var result: [MarkdownTextSegment] = []
        var run: [Markup] = []
        for block in blocks {
            if isText(block) {
                run.append(block)
            } else if draws(block) {
                if !run.isEmpty { result.append(.text(run)); run = [] }
                result.append(.block(block))
            }
            // 画不出东西的块（HTML 块之类，`MDBlockView` 里是 `EmptyView`）不占一段：不然会平白把选区截断。
        }
        if !run.isEmpty { result.append(.text(run)) }
        return result
    }

    /// 整块都是文字、排得进文本视图。列表、引用里只要夹着代码块或表格，整块照旧由 `MDBlockView` 画。
    static func isText(_ block: Markup) -> Bool {
        switch block {
        case is Heading:
            return true
        case let paragraph as Paragraph:
            // 整段只有一张图：画成图片卡（同 `MDBlockView.loneImageCard`）。
            return MarkdownParagraphLayout.loneImage(paragraph) == nil
        case let list as UnorderedList:
            return list.listItems.allSatisfy { $0.blockChildren.allSatisfy(isText) }
        case let list as OrderedList:
            return list.listItems.allSatisfy { $0.blockChildren.allSatisfy(isText) }
        case let quote as BlockQuote:
            return quote.blockChildren.allSatisfy(isText)
        default:
            return false
        }
    }

    private static func draws(_ block: Markup) -> Bool {
        switch block {
        case is CodeBlock, is Markdown.Table, is ThematicBreak, is Paragraph,
             is UnorderedList, is OrderedList, is BlockQuote:
            return true
        default:
            return false
        }
    }
}

/// `MarkdownStyle` 在当前环境（外观、外面给的字体）下解出来的 AppKit 字体与颜色。能当键：拼好的文字按它缓存
///（`MarkdownTextContentCache`），外观、字号变了才重拼。
nonisolated struct MarkdownTextKitStyle: Hashable {
    var bodyFont: NSFont
    var inlineCodeFont: NSFont
    /// h1…h6。
    var headingFonts: [NSFont]
    var headingTopMajor: CGFloat
    var headingTopMinor: CGFloat
    var blockSpacing: CGFloat
    var listItemSpacing: CGFloat
    var lineSpacing: CGFloat
    var body: NSColor
    var heading: NSColor
    var muted: NSColor
    var accent: NSColor
    var inlineCodeBackground: NSColor
    /// 行内代码底色左右各让出的空（`MarkdownStyle.inlineCodePadding`）。
    var inlineCodePadding: CGFloat
    var quoteBar: NSColor
    /// 正文里的文件路径也做成链接（`EnvironmentValues.markdownPathLinks`）。
    var pathLinks: Bool

    /// `font` 是外面给的字体（`\.font`），`fontContext` 是 `\.fontResolutionContext`。颜色按 `colorScheme` 解。
    @MainActor
    init(_ style: MarkdownStyle, font inherited: Font?, fontContext: Font.Context, colorScheme: ColorScheme, pathLinks: Bool) {
        var appearance = EnvironmentValues()
        appearance.colorScheme = colorScheme
        func font(_ font: Font) -> NSFont { font.resolve(in: fontContext).ctFont as NSFont }
        func color(_ color: Color) -> NSColor {
            NSColor(cgColor: color.resolve(in: appearance).cgColor) ?? .labelColor
        }
        bodyFont = font(style.bodyFont ?? inherited ?? .body)
        inlineCodeFont = font(style.inlineCodeFont)
        headingFonts = style.headingSizes.map { font(.scaledSystem(size: $0, weight: .semibold)) }
        headingTopMajor = style.headingTopSpacing.major
        headingTopMinor = style.headingTopSpacing.minor
        blockSpacing = style.blockSpacing
        listItemSpacing = style.listItemSpacing
        lineSpacing = style.lineSpacing
        body = color(style.bodyColor)
        heading = color(style.textPrimary)
        muted = color(style.textMuted)
        accent = color(style.accent)
        inlineCodeBackground = color(style.inlineCodeBackground)
        inlineCodePadding = style.inlineCodePadding
        quoteBar = color(style.border)
        self.pathLinks = pathLinks
    }

    @MainActor
    init(_ style: MarkdownStyle, environment: EnvironmentValues) {
        self.init(style, font: environment.font, fontContext: environment.fontResolutionContext,
                  colorScheme: environment.colorScheme, pathLinks: environment.markdownPathLinks)
    }
}

nonisolated extension NSAttributedString.Key {
    /// 行内代码的底色（`NSColor`）。不用 `.backgroundColor`：那个按整行的高度填，行距大时底色会一直垫到下一行，
    /// 由 `MarkdownLayoutManager` 只垫字的高度。
    static let markdownInlineCode = NSAttributedString.Key("uTerm.markdown.inlineCode")
    /// 引用块左边那几条竖线的横坐标（`[NSNumber]`，嵌套几层几条），由 `MarkdownLayoutManager` 画。
    static let markdownQuoteBars = NSAttributedString.Key("uTerm.markdown.quoteBars")
    /// 那几条竖线的颜色（`NSColor`），和 `markdownQuoteBars` 一起加。
    static let markdownQuoteBarColor = NSAttributedString.Key("uTerm.markdown.quoteBarColor")
}

/// 文字块 → 一份富文本。排出来和 `MDBlockView` 的那一套对得上：
/// - 块之间、列表项之间的空用段前距（TextKit 在段与段之间也加一份行距，所以段前距 = 间距 − 行距）；
/// - 列表符号和内容之间是制表符，折行靠悬挂缩进对齐到内容；同一个列表的符号按最宽的那个留位置；
/// - 段内的硬换行是行分隔符（U+2028），不另起一段；
/// - 链接只放行网址与（调用方打开时）路径，规则同 `MDInlineView`。
struct MarkdownAttributedBuilder {
    /// 引用块：竖线宽 3、和文字之间空 10（同 `MDBlockView.blockQuoteView`）。
    nonisolated static let quoteBarWidth: CGFloat = 3
    /// 行内代码的底色和左右的字之间再空出的一截（底色本身的内边距是 `MarkdownTextKitStyle.inlineCodePadding`）。
    nonisolated static let inlineCodeGap: CGFloat = 2
    /// 行内代码两头垫的字：零宽、不让在这里折行（U+2060 WORD JOINER），宽度全靠字距给。拷贝时去掉（`MarkdownTextView.plainText`）。
    nonisolated static let inlineCodeSpacer = "\u{2060}"
    /// 前面那个垫字之前再放一个零宽空格（U+200B），不带底色、不占宽：代码前面照样能折行，不然中文里代码前一个字会被一起拽到下一行。
    nonisolated static let inlineCodeBreak = "\u{200B}"
    private static let quoteIndent: CGFloat = 13
    /// 列表：整体往里 4，符号和内容之间空 8（同 `MDBlockView.listView`）。
    private static let listInset: CGFloat = 4
    private static let markerGap: CGFloat = 8

    private let style: MarkdownTextKitStyle
    private let output = NSMutableAttributedString()
    /// 下一段前面要空多少（上一层容器定的；嵌套的第一块沿用外层的）。
    private var pendingGap: CGFloat = 0
    /// 这一层内容的左边界。
    private var indent: CGFloat = 0
    /// 还没写出去的列表符号（`- - a` 这种一行有两个）与各自的横坐标。
    private var markers: [(text: String, x: CGFloat)] = []
    private var quoteBars: [CGFloat] = []
    /// 第一段是标题时它上面留的空：TextKit 不给第一段加段前距，交给文本视图自己留。
    private var topInset: CGFloat = 0

    static func build(_ blocks: [Markup], style: MarkdownTextKitStyle) -> (text: NSAttributedString, topInset: CGFloat) {
        var builder = MarkdownAttributedBuilder(style: style)
        builder.blocks(blocks, spacing: style.blockSpacing)
        return (builder.output, builder.topInset)
    }

    private init(style: MarkdownTextKitStyle) {
        self.style = style
    }

    private mutating func blocks(_ children: [Markup], spacing: CGFloat) {
        for (index, child) in children.enumerated() {
            if index > 0 { pendingGap = spacing }
            block(child)
        }
    }

    private mutating func block(_ block: Markup) {
        switch block {
        case let heading as Heading:
            let font = style.headingFonts.isEmpty
                ? style.bodyFont
                : style.headingFonts[min(heading.level - 1, style.headingFonts.count - 1)]
            paragraph(inline(Array(heading.children), [.font: font, .foregroundColor: style.heading]),
                      extraTop: heading.level <= 2 ? style.headingTopMajor : style.headingTopMinor)
        case let paragraph as Paragraph:
            self.paragraph(inline(Array(paragraph.children), [.font: style.bodyFont, .foregroundColor: style.body]))
        case let list as UnorderedList:
            self.list(Array(list.listItems), ordered: false)
        case let list as OrderedList:
            self.list(Array(list.listItems), ordered: true)
        case let quote as BlockQuote:
            let outer = indent
            quoteBars.append(indent)
            indent += Self.quoteIndent
            blocks(Array(quote.blockChildren), spacing: style.blockSpacing)
            quoteBars.removeLast()
            indent = outer
        default:
            break
        }
    }

    private mutating func list(_ items: [ListItem], ordered: Bool) {
        let labels = items.indices.map { ordered ? "\($0 + 1)." : "•" }
        let widest = labels.map { ($0 as NSString).size(withAttributes: [.font: style.bodyFont]).width }.max() ?? 0
        let outer = indent
        let markerX = outer + Self.listInset
        indent = markerX + widest.rounded(.up) + Self.markerGap
        for (index, item) in items.enumerated() {
            if index > 0 { pendingGap = style.listItemSpacing }
            let waiting = markers.count
            markers.append((labels[index], markerX))
            blocks(Array(item.blockChildren), spacing: style.listItemSpacing)
            // 空的列表项：符号也要写出来。
            if markers.count > waiting { paragraph(NSAttributedString(), allowsEmpty: true) }
        }
        indent = outer
    }

    private mutating func paragraph(_ content: NSAttributedString, extraTop: CGFloat = 0, allowsEmpty: Bool = false) {
        guard content.length > 0 || allowsEmpty else { return }
        let gap = pendingGap + extraTop
        pendingGap = 0

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        paragraph.headIndent = indent
        paragraph.firstLineHeadIndent = markers.first?.x ?? indent
        // 符号之后跳到下一个符号、最后跳到内容的左边界。没有符号的段落不设制表位（正文里的制表符按默认的走）。
        if !markers.isEmpty {
            paragraph.tabStops = (markers.dropFirst().map(\.x) + [indent]).map {
                NSTextTab(textAlignment: .left, location: $0)
            }
        }
        if output.length > 0 {
            paragraph.paragraphSpacingBefore = max(0, gap - style.lineSpacing)
            output.append(NSAttributedString(string: "\n", attributes: [.font: style.bodyFont]))
        } else {
            topInset = gap
        }

        let line = NSMutableAttributedString()
        for marker in markers {
            line.append(NSAttributedString(string: marker.text + "\t",
                                           attributes: [.font: style.bodyFont, .foregroundColor: style.muted]))
        }
        markers.removeAll()
        line.append(content)
        let whole = NSRange(location: 0, length: line.length)
        line.addAttribute(.paragraphStyle, value: paragraph, range: whole)
        if !quoteBars.isEmpty {
            line.addAttribute(.markdownQuoteBars, value: quoteBars.map { NSNumber(value: Double($0)) }, range: whole)
            line.addAttribute(.markdownQuoteBarColor, value: style.quoteBar, range: whole)
        }
        output.append(line)
    }

    // MARK: 行内

    private func inline(_ children: [Markup], _ attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for child in children {
            switch child {
            case let text as Markdown.Text:
                // 没包成 Markdown 链接的网址（与路径）也能点。
                for segment in MarkdownAutolink.segments(in: text.string, paths: style.pathLinks) {
                    result.append(NSAttributedString(string: segment.text,
                                                     attributes: linked(attributes, segment.link?.url)))
                }
            case let strong as Strong:
                result.append(inline(Array(strong.children), adding(.bold, to: attributes)))
            case let emphasis as Emphasis:
                result.append(inline(Array(emphasis.children), adding(.italic, to: attributes)))
            case let code as InlineCode:
                var attributes = attributes
                attributes[.font] = style.inlineCodeFont
                attributes[.foregroundColor] = style.heading
                attributes[.markdownInlineCode] = style.inlineCodeBackground
                attributes = linked(attributes, MarkdownAutolink.inlineCode(code.code, paths: style.pathLinks)?.url)
                guard style.inlineCodePadding > 0 else {
                    result.append(NSAttributedString(string: code.code, attributes: attributes))
                    break
                }
                // 两头各垫一个零宽的字，字距撑出「内边距 + 和旁边的字之间的空」；底色由 `MarkdownLayoutManager` 只画到内边距。
                var spacer = attributes
                spacer[.kern] = style.inlineCodePadding + Self.inlineCodeGap
                result.append(NSAttributedString(string: Self.inlineCodeBreak, attributes: [.font: style.inlineCodeFont]))
                result.append(NSAttributedString(string: Self.inlineCodeSpacer, attributes: spacer))
                result.append(NSAttributedString(string: code.code, attributes: attributes))
                result.append(NSAttributedString(string: Self.inlineCodeSpacer, attributes: spacer))
            case let link as Markdown.Link:
                // 只放行网址（`TerminalLink`），理由见 `MDInlineView`：回复来自模型，别的 scheme 点一下会拉起别的 App。
                var url: URL?
                if let destination = link.destination, case .web(let web) = TerminalLink.classify(destination) { url = web }
                result.append(inline(Array(link.children), linked(attributes, url)))
            case let image as Markdown.Image:
                var attributes = attributes
                attributes[.foregroundColor] = style.muted
                result.append(NSAttributedString(
                    string: String(localized: "[图片：\(image.source ?? "")]",
                                   comment: "Markdown 里没画出来的图片：占位文字，后面是图片地址"),
                    attributes: attributes))
            case is LineBreak:
                result.append(NSAttributedString(string: "\u{2028}", attributes: attributes))
            case is SoftBreak:
                result.append(NSAttributedString(string: " ", attributes: attributes))
            default:
                result.append(inline(Array(child.children), attributes))
            }
        }
        return result
    }

    private func linked(_ attributes: [NSAttributedString.Key: Any], _ url: URL?) -> [NSAttributedString.Key: Any] {
        guard let url else { return attributes }
        var attributes = attributes
        attributes[.link] = url
        attributes[.foregroundColor] = style.accent
        return attributes
    }

    private func adding(_ trait: NSFontDescriptor.SymbolicTraits,
                        to attributes: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        guard let font = attributes[.font] as? NSFont else { return attributes }
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(trait))
        var attributes = attributes
        attributes[.font] = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        return attributes
    }
}
