import SwiftUI
import UDesignKit

/// 会话记录 Metal 文档里由宿主画的一行（`AgentTranscriptArt`，文档里是一张行内图）：量尺寸、画成像素交给核心。
/// 可展开的一行、通知、子代理的入口、计划清单、「显示全部」都在这里画：
/// 图标 16 宽、间距 8、标题 13.5、摘要 12.5 等宽或 13、出错的红胶囊、展开着的箭头朝下。两端共用（平台的差别在
/// `TranscriptPlatform`）：iOS 的字跟着系统的「文字大小」缩放。
///
/// 一行最宽到这一栏的宽（`maxWidth`），摘要放不下就截掉尾巴；计划清单的一步太长就折行。颜色随视图的外观：
/// 换外观时宿主让核心丢掉旧像素、重要一遍。
@MainActor
enum AgentTranscriptArtDrawing {
    fileprivate static let style = AgentTranscriptStyle.platform
    /// 行上下各留的空。
    private static let verticalPadding: CGFloat = 4
    /// 子代理入口、计划清单缩进到标题文字下面。
    fileprivate static var detailIndent: CGFloat { style.detailIndent }

    /// 你说的话贴身要多宽（点）：每一行按画出来的样子量，取最宽的，多给 1 点不让最后一个字因为舍入折下去。
    /// 长消息（贴进来的日志）、有代码块或表格的不量，给一个大数，核心按一栏能给的最宽画（1500 字节以上不量）。
    /// `bodySize`：文档的正文字号（聊天的比会话记录的小）。
    nonisolated static func bubbleWidth(_ text: String, bodySize: CGFloat) -> Int {
        let full = 4000
        guard text.utf8.count <= 1_500, !text.containsBytes("```"), !text.containsBytes("~~~"), !text.containsBytes("|") else { return full }
        let font = TranscriptFont.systemFont(ofSize: bodySize)
        var widest: CGFloat = 0
        // 列表项下面接着写的几行也跟着缩进；隔了空行、又顶格写的是新的一段，不缩。
        var indent: CGFloat = 0
        var afterBlank = false
        var paragraph: [Line] = []
        func endParagraph() {
            widest = max(widest, width(of: paragraph, font: font) + 1)
            paragraph.removeAll(keepingCapacity: true)
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.utf8.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) else {
                afterBlank = true
                endParagraph()
                continue
            }
            guard let item = listItem(line) else { return full }
            if item.depth > 0 {
                indent = bodySize * 1.6 * CGFloat(item.depth)
            } else if afterBlank, line.utf8.first != 0x20, line.utf8.first != 0x09 {
                indent = 0
            }
            afterBlank = false
            if item.depth > 0 { endParagraph() }
            if mayHaveMarkup(item.text) {
                guard let line = markedLine(item.text, indent: indent, bodySize: bodySize, font: font) else { return full }
                paragraph.append(line)
            } else {
                paragraph.append(Line(text: item.text, indent: indent))
            }
        }
        endParagraph()
        return min(Int(widest.rounded(.up)), full)
    }

    /// 命令（`/review`）放进气泡时贴身要多宽：一行行内代码。
    nonisolated static func codeBubbleWidth(_ command: String, bodySize: CGFloat) -> Int {
        let font = TranscriptFont.monospacedSystemFont(ofSize: bodySize * 0.9, weight: .regular)
        let room = codeRoom(command, font: font, bodySize: bodySize)
        // 命令在行首：核心只在前面有字时才给代码前面留空；后面那一份在行尾也算进行宽，不能省。
        let drawn = NSMutableAttributedString(string: command, attributes: [.font: font])
        keep(room.after, afterLastOf: drawn)
        return min(Int(drawn.size().width.rounded(.up)) + 1, 4000)
    }

    /// 行首的列表记号：去掉它剩下的字、缩进几级（不是列表项为 0）。项目符号不在字里，换成一级缩进（核心的 `list_indent`，
    /// 正文的 1.6 倍），行首每两个空格算多一级。标题（字大）、引用、标题下划线拿不准，为 nil。
    private nonisolated static func listItem(_ line: Substring) -> (text: Substring, depth: Int)? {
        let bytes = line.utf8
        let start = bytes.firstIndex { $0 != 0x20 && $0 != 0x09 } ?? bytes.endIndex
        guard start < bytes.endIndex else { return (line, 0) }
        func blank(_ index: String.Index) -> Bool { index == bytes.endIndex || bytes[index] == 0x20 || bytes[index] == 0x09 }
        var mark = bytes.index(after: start)
        switch bytes[start] {
        case UInt8(ascii: ">"): return nil
        case UInt8(ascii: "#"):
            let end = bytes[start...].firstIndex { $0 != UInt8(ascii: "#") } ?? bytes.endIndex
            return blank(end) ? nil : (line, 0)
        case UInt8(ascii: "="), UInt8(ascii: "-"):
            if bytes[start...].allSatisfy({ $0 == bytes[start] || $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { return nil }
            if bytes[start] == UInt8(ascii: "=") { return (line, 0) }
        case UInt8(ascii: "*"), UInt8(ascii: "+"): break
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            mark = bytes[start...].firstIndex { !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) } ?? bytes.endIndex
            guard mark < bytes.endIndex, bytes[mark] == UInt8(ascii: ".") || bytes[mark] == UInt8(ascii: ")") else { return (line, 0) }
            mark = bytes.index(after: mark)
        default: return (line, 0)
        }
        guard mark < bytes.endIndex, blank(mark) else { return (line, 0) }
        let body = bytes[mark...].firstIndex { $0 != 0x20 && $0 != 0x09 } ?? bytes.endIndex
        return (line[body...], 1 + bytes.distance(from: bytes.startIndex, to: start) / 2)
    }

    /// 这一行可能有行内标记：有才拆开量，没有的整行按正文量。夹在英文字母、数字中间的 `_`（`snake_case`）照 CommonMark
    /// 开不了也关不了强调，不算。
    private nonisolated static func mayHaveMarkup(_ line: Substring) -> Bool {
        func isWord(_ byte: UInt8?) -> Bool {
            switch byte {
            case .some(UInt8(ascii: "a")...UInt8(ascii: "z")), .some(UInt8(ascii: "A")...UInt8(ascii: "Z")),
                 .some(UInt8(ascii: "0")...UInt8(ascii: "9")): true
            default: false
            }
        }
        let bytes = line.utf8
        var before: UInt8?
        for index in bytes.indices {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "`"), UInt8(ascii: "*"), UInt8(ascii: "~"), UInt8(ascii: "["), UInt8(ascii: "<"),
                 UInt8(ascii: "&"), UInt8(ascii: "\\"): return true
            case UInt8(ascii: "_"):
                let next = bytes.index(after: index)
                if !isWord(before) || !isWord(next < bytes.endIndex ? bytes[next] : nil) { return true }
            default: break
            }
            before = byte
        }
        return false
    }

    /// 一段里的一行。`drawn`：带行内标记的，画出来的字；没有标记的为 nil，按原文量。
    private nonisolated struct Line {
        var text: Substring
        var drawn: NSAttributedString?
        var indent: CGFloat
        var startsWithCode = false
    }

    /// 一段里最宽的一行多宽。一般一行一行量；有一行接在别的行下面、又以代码开头时整段排一次：核心把代码前面的留空挂在换行符上，
    /// 上面几行的汉字就隔着它和代码留出中英文之间的空。
    private nonisolated static func width(of paragraph: [Line], font: TranscriptFont) -> CGFloat {
        guard paragraph.dropFirst().contains(where: \.startsWithCode) else {
            return paragraph.reduce(0) { max($0, $1.indent + ($1.drawn?.size().width ?? width(String($1.text), font))) }
        }
        let whole = NSMutableAttributedString()
        let ranges = paragraph.map { line in
            if whole.length > 0 {
                whole.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                // 留多少不影响下一行多宽，挂没挂才影响。
                if line.startsWithCode { keep(1, afterLastOf: whole) }
            }
            let start = whole.length
            whole.append(line.drawn ?? NSAttributedString(string: String(line.text), attributes: [.font: font]))
            return CFRange(location: start, length: whole.length - start)
        }
        let typesetter = CTTypesetterCreateWithAttributedString(whole)
        return zip(paragraph, ranges).reduce(0) { widest, line in
            max(widest, line.0.indent + CTLineGetTypographicBounds(CTTypesetterCreateLine(typesetter, line.1), nil, nil, nil))
        }
    }

    /// 带行内标记的一行画出来的字：标记本身不算，加粗、斜体按各自的字体，行内代码按等宽字、两边留空。拿不准的（图、跨行的
    /// 行内代码）为 nil。
    private nonisolated static func markedLine(_ text: Substring, indent: CGFloat, bodySize: CGFloat, font: TranscriptFont) -> Line? {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: String(text), options: options) else { return nil }
        let bold = TranscriptFont.systemFont(ofSize: bodySize, weight: .semibold)
        let mono = TranscriptFont.monospacedSystemFont(ofSize: bodySize * 0.9, weight: .regular)
        let drawn = NSMutableAttributedString()
        var startsWithCode = false
        for run in parsed.runs {
            if run.imageURL != nil { return nil }
            let piece = String(parsed.characters[run.range]), intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                let room = codeRoom(piece, font: mono, bodySize: bodySize)
                // 核心只在前面有字时才给代码前面留空，挂在那个字上。
                if drawn.length == 0 { startsWithCode = true }
                keep(room.before, afterLastOf: drawn)
                drawn.append(NSAttributedString(string: piece, attributes: [.font: mono]))
                keep(room.after, afterLastOf: drawn)
            } else {
                if piece.containsBytes("`") { return nil }
                let upright = intent.contains(.stronglyEmphasized) ? bold : font
                drawn.append(NSAttributedString(string: piece, attributes: [
                    .font: intent.contains(.emphasized) ? italic(upright) : upright]))
            }
        }
        return Line(text: text, drawn: drawn, indent: indent, startsWithCode: startsWithCode)
    }

    private nonisolated static func italic(_ font: TranscriptFont) -> TranscriptFont {
        CTFontCreateCopyWithSymbolicTraits(font, 0, nil, .traitItalic, .traitItalic).map { $0 as TranscriptFont } ?? font
    }

    /// 在已有的最后一个字后面留空，照核心的样子挂在字上（`set_kern`），不另外加：挂了它，这个字和后面的字之间不再收紧，
    /// 行末的全角标点也不收掉半边空。分开加会少量几点到半个字，折成两行。
    private nonisolated static func keep(_ room: CGFloat, afterLastOf drawn: NSMutableAttributedString) {
        guard drawn.length > 0 else { return }
        let end = drawn.length - 1
        let start = end > 0 && UTF16.isTrailSurrogate(drawn.mutableString.character(at: end)) ? end - 1 : end
        drawn.addAttribute(.kern, value: room, range: NSRange(location: start, length: drawn.length - start))
    }

    private nonisolated static func width(_ text: String, _ font: TranscriptFont) -> CGFloat {
        NSAttributedString(string: text, attributes: [.font: font]).size().width
    }

    /// 一段行内代码前后各留多少。按核心的画法（`code_group_room`，等宽字是正文的 0.9）：底色到字的 `CODE_SPAN_SIDE` 加
    /// 底色到旁边字的 `CODE_SPAN_GAP`（正文的倍数），减掉头尾那个字自己带的空。
    private nonisolated static func codeRoom(_ text: String, font: TranscriptFont, bodySize: CGFloat) -> (before: CGFloat, after: CGFloat) {
        let room = (bodySize * 0.2).rounded() + bodySize * 0.08
        func side(_ character: Character?) -> (left: CGFloat, right: CGFloat) {
            guard let character, !character.isWhitespace else { return (0, 0) }
            let units = Array(String(character).utf16)
            var glyphs = [CGGlyph](repeating: 0, count: units.count)
            guard units.count == 1, CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count) else { return (0, 0) }
            let box = CTFontGetBoundingRectsForGlyphs(font, .default, glyphs, nil, 1)
            let advance = CTFontGetAdvancesForGlyphs(font, .default, glyphs, nil, 1)
            return (box.minX, advance - box.maxX)
        }
        return (room - side(text.first).left, room - side(text.last).right)
    }

    /// 这一行占多大（点）。分隔线、记录最上最下那一行横贯一栏。
    static func size(of art: AgentTranscriptArt, maxWidth: CGFloat) -> CGSize {
        if art.kind == .spacer { return CGSize(width: max(maxWidth, 1), height: 1) }
        let pieces = Pieces(art: art)
        if art.kind == .edge {
            return CGSize(width: max(maxWidth, 1), height: ceil(pieces.height(width: maxWidth) + verticalPadding * 2))
        }
        if art.kind == .divider {
            return CGSize(width: max(maxWidth, 1), height: ceil(pieces.lineHeight + verticalPadding * 2))
        }
        if art.kind == .fold {
            // 一行至少 28 高，好点。
            return CGSize(width: max(ceil(min(pieces.naturalWidth, maxWidth)), 1), height: max(ceil(pieces.lineHeight + verticalPadding * 2), style.foldHeight))
        }
        let width = ceil(min(pieces.naturalWidth, maxWidth))
        let height = ceil(pieces.height(width: width) + verticalPadding * 2)
        return CGSize(width: max(width, 1), height: height)
    }

    /// 画成核心要的像素：自上而下的行，每个像素 BGRA、颜色乘过 alpha（sRGB）。
    /// `hovered`：指针在这一行上，可展开的行露出箭头；箭头的位置一直留着，尺寸不变。
    static func pixels(of art: AgentTranscriptArt, size: CGSize, pixelWidth: Int, pixelHeight: Int,
                       appearance: TranscriptAppearance, hovered: Bool = false) -> (bytes: [UInt8], bytesPerRow: Int)? {
        guard pixelWidth > 0, pixelHeight > 0, size.width > 0, size.height > 0 else { return nil }
        let bytesPerRow = pixelWidth * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * pixelHeight)
        let drew = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
                                          bytesPerRow: bytesPerRow, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                              | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            // 点 → 像素；上下翻过来，按翻转的坐标画（y 向下）。
            context.translateBy(x: 0, y: CGFloat(pixelHeight))
            context.scaleBy(x: CGFloat(pixelWidth) / size.width, y: -CGFloat(pixelHeight) / size.height)
            TranscriptPlatform.draw(in: context, appearance: appearance) {
                draw(art, in: CGRect(origin: .zero, size: size).insetBy(dx: 0, dy: verticalPadding), hovered: hovered)
            }
            return true
        }
        return drew ? (bytes, bytesPerRow) : nil
    }

    // MARK: 画

    /// 平台颜色；给了 `alpha` 就换成这个不透明度（`withAlphaComponent` 是换掉、不是乘上：颜色本身半透明的别给）。
    private static func cgColor(_ color: Color, alpha: CGFloat?) -> CGColor {
        let platform = TranscriptPlatform.color(color)
        return (alpha.map { platform.withAlphaComponent($0) } ?? platform).cgColor
    }

    private static func fill(_ rect: CGRect, _ color: Color, alpha: CGFloat? = nil) {
        guard let context = TranscriptPlatform.currentContext else { return }
        context.setFillColor(cgColor(color, alpha: alpha))
        context.fill(rect)
    }

    private static func fillRounded(_ rect: CGRect, radius: CGFloat, _ color: Color, alpha: CGFloat? = nil) {
        guard let context = TranscriptPlatform.currentContext else { return }
        context.setFillColor(cgColor(color, alpha: alpha))
        context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()
    }

    private static func strokeRounded(_ rect: CGRect, radius: CGFloat, _ color: Color, width: CGFloat) {
        guard let context = TranscriptPlatform.currentContext else { return }
        context.setStrokeColor(cgColor(color, alpha: nil))
        context.setLineWidth(width)
        context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.strokePath()
    }

    private static func draw(_ art: AgentTranscriptArt, in rect: CGRect, hovered: Bool) {
        let pieces = Pieces(art: art, hovered: hovered)
        let middle = rect.midY
        switch art.kind {
        case .divider:
            let title = pieces.title
            let width = title.size().width
            let gap: CGFloat = 8
            let left = (rect.width - width) / 2
            fill(CGRect(x: 0, y: middle - 0.5, width: max(left - gap, 0), height: 1), UD.border)
            fill(CGRect(x: left + width + gap, y: middle - 0.5, width: max(rect.width - left - width - gap, 0), height: 1), UD.border)
            title.draw(at: CGPoint(x: left, y: middle - title.size().height / 2))
            return
        case .entry:
            let box = CGRect(x: detailIndent, y: rect.minY, width: rect.width - detailIndent, height: rect.height)
            fillRounded(box, radius: 6, UD.accentSoft)
            drawLine(pieces, art: art, from: box.minX + 8, in: rect, spacing: 6)
            return
        case .step:
            // 图标对齐第一行字；字可以折几行。
            var x = detailIndent
            let firstLine = pieces.title.size().height
            if let icon = pieces.icon {
                icon.draw(in: CGRect(x: x, y: rect.minY + (min(firstLine, rect.height) - icon.size.height) / 2,
                                     width: icon.size.width, height: icon.size.height).integral)
                x += icon.size.width + style.lineSpacing
            }
            pieces.title.draw(with: CGRect(x: x, y: rect.minY, width: rect.width - x, height: rect.height),
                              options: [.usesLineFragmentOrigin], context: nil)
            return
        case .edge:
            drawEdge(pieces, art: art, in: rect)
        case .spacer:
            return
        case .speaker:
            // 头像（强调色淡底的圆角块里一个图标）加名字。
            let side = Pieces.speakerAvatar
            let box = CGRect(x: 0, y: middle - side / 2, width: side, height: side)
            fillRounded(box, radius: 6, UD.accentTint)
            if let icon = pieces.icon {
                icon.draw(in: CGRect(x: box.midX - icon.size.width / 2, y: box.midY - icon.size.height / 2,
                                     width: icon.size.width, height: icon.size.height).integral)
            }
            let title = pieces.title
            title.draw(at: CGPoint(x: side + 7, y: middle - title.size().height / 2))
        case .fold:
            var x: CGFloat = 0
            let tail = pieces.badge.map { $0.size().width } ?? 0, chevron = pieces.chevronWidth(spacing: 6)
            let titleWidth = min(pieces.title.size().width, max(rect.width - tail - chevron, 0)), height = pieces.title.size().height
            pieces.title.draw(with: CGRect(x: 0, y: middle - height / 2, width: titleWidth, height: height),
                              options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
            x += titleWidth
            if let badge = pieces.badge {
                badge.draw(at: CGPoint(x: x, y: middle - badge.size().height / 2))
                x += tail
            }
            if let icon = pieces.chevron {
                icon.draw(in: CGRect(x: x + 6, y: middle - icon.size.height / 2, width: icon.size.width, height: icon.size.height).integral)
            }
        case .line, .action:
            drawLine(pieces, art: art, from: 0, in: rect, spacing: style.lineSpacing)
        }
    }

    /// 记录最上、最下那一行：居中，一句警示（出错）、一个按钮（同 `AgentHistoryActionButton`，次要按钮的样子），
    /// 或者一句淡字、一个省略号（读取中）。
    private static func drawEdge(_ pieces: Pieces, art: AgentTranscriptArt, in rect: CGRect) {
        let middle = rect.midY
        let button = pieces.edgeButtonSize
        let warning = pieces.edgeWarningWidth(room: rect.width - (button.width > 0 ? button.width + 10 : 0))
        let total = warning + (warning > 0 && button.width > 0 ? 10 : 0) + button.width
        var x = max((rect.width - total) / 2, 0)
        if warning > 0, let subtitle = pieces.subtitle {
            if let mark = pieces.warningMark {
                mark.draw(in: CGRect(x: x, y: middle - mark.size.height / 2, width: mark.size.width,
                                     height: mark.size.height).integral)
                x += mark.size.width + 6
            }
            let height = subtitle.size().height
            let room = warning - (pieces.warningMark.map { $0.size.width + 6 } ?? 0)
            subtitle.draw(with: CGRect(x: x, y: middle - height / 2, width: room, height: height),
                          options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
            x += room + 10
        }
        if art.isNote || button.width == 0 {
            // 淡字或读取中：只有字 / 省略号，没有按钮的框。
            if let icon = pieces.icon, art.title.isEmpty {
                icon.draw(in: CGRect(x: (rect.width - icon.size.width) / 2, y: middle - icon.size.height / 2,
                                     width: icon.size.width, height: icon.size.height).integral)
            } else if !art.title.isEmpty {
                let size = pieces.title.size()
                pieces.title.draw(at: CGPoint(x: (rect.width - size.width) / 2, y: middle - size.height / 2))
            }
            return
        }
        let box = CGRect(x: x, y: middle - button.height / 2, width: button.width, height: button.height)
        // 只描边、不垫灰底（同记录里别的块）。
        strokeRounded(box.insetBy(dx: 0.5, dy: 0.5), radius: 6, UD.border, width: 1)
        var inner = box.minX + 10
        if let icon = pieces.icon {
            icon.draw(in: CGRect(x: inner, y: middle - icon.size.height / 2, width: icon.size.width,
                                 height: icon.size.height).integral)
            inner += icon.size.width + 5
        }
        let size = pieces.title.size()
        pieces.title.draw(at: CGPoint(x: inner, y: middle - size.height / 2))
    }

    /// 一行：图标、标题、摘要（放不下截尾）、出错的胶囊、箭头。
    private static func drawLine(_ pieces: Pieces, art: AgentTranscriptArt, from start: CGFloat, in rect: CGRect,
                                 spacing: CGFloat) {
        let middle = rect.midY
        var x = start
        if let icon = pieces.icon {
            let box = art.kind == .entry ? icon.size.width : style.iconWidth
            let frame = CGRect(x: x + (box - icon.size.width) / 2, y: middle - icon.size.height / 2,
                               width: icon.size.width, height: icon.size.height).integral
            if art.mirrorsIcon, TranscriptPlatform.isRightToLeft, let context = TranscriptPlatform.currentContext {
                context.saveGState()
                context.translateBy(x: frame.midX, y: 0)
                context.scaleBy(x: -1, y: 1)
                context.translateBy(x: -frame.midX, y: 0)
                icon.draw(in: frame)
                context.restoreGState()
            } else {
                icon.draw(in: frame)
            }
            x += box + spacing
        }
        let title = pieces.title
        title.draw(at: CGPoint(x: x, y: middle - title.size().height / 2))
        x += title.size().width
        // 摘要放得下多少画多少，尾巴截成「…」。后面还要留出胶囊和箭头的位置。
        let tail = pieces.badgeWidth + pieces.chevronWidth(spacing: spacing) + (art.kind == .entry ? 8 : 0)
        if let subtitle = pieces.subtitle {
            x += spacing
            let room = rect.width - x - tail
            if room > 8 {
                let height = subtitle.size().height
                subtitle.draw(with: CGRect(x: x, y: middle - height / 2, width: room, height: height),
                              options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
                x += min(subtitle.size().width, room)
            }
        }
        if let badge = pieces.badge {
            x += spacing
            let size = badge.size()
            let capsule = CGRect(x: x, y: middle - size.height / 2 - 1, width: size.width + 10, height: size.height + 2)
            fillRounded(capsule, radius: capsule.height / 2, UD.danger, alpha: 0.12)
            badge.draw(at: CGPoint(x: x + 5, y: middle - size.height / 2))
            x += capsule.width
        }
        if let note = pieces.note {
            x += spacing
            let size = note.size()
            note.draw(at: CGPoint(x: x, y: middle - size.height / 2))
            x += size.width
        }
        if let chevron = pieces.chevron, pieces.showsChevron {
            x += spacing
            chevron.draw(in: CGRect(x: x, y: middle - chevron.size.height / 2, width: chevron.size.width,
                                    height: chevron.size.height).integral)
        }
    }

    /// 一个图标：量尺寸时只要它多大（按名字、字号记着），画的时候才真的取图。打开一份长记录要给几百上千行量尺寸，
    /// 每行都取一两张图占了量的一半时间，画出来的只有看得见的那几行。
    private struct Icon {
        let name: String
        let pointSize: CGFloat
        let weight: TranscriptFont.Weight
        let color: TranscriptColor
        let size: CGSize

        private struct Key: Hashable {
            let name: String
            let pointSize: CGFloat
            let weight: CGFloat
        }

        private static var sizes: [Key: CGSize] = [:]

        /// 没有这个符号为 nil。
        init?(_ name: String, size: CGFloat, weight: TranscriptFont.Weight, color: TranscriptColor) {
            // iOS 上跟着「文字大小」缩放：按缩放过的字号记。
            let key = Key(name: name, pointSize: TranscriptPlatform.scaled(size), weight: weight.rawValue)
            if let known = Self.sizes[key] {
                self.size = known
            } else {
                guard let image = TranscriptPlatform.symbol(name, size: size, weight: weight, color: color) else { return nil }
                self.size = image.size
                Self.sizes[key] = image.size
            }
            self.name = name
            pointSize = size
            self.weight = weight
            self.color = color
        }

        func draw(in rect: CGRect) {
            TranscriptPlatform.symbol(name, size: pointSize, weight: weight, color: color)?.draw(in: rect)
        }
    }

    /// 一行的几样东西，量和画共用。
    private struct Pieces {
        let kind: AgentTranscriptArt.Kind
        var icon: Icon?
        var title: NSAttributedString
        var subtitle: NSAttributedString?
        var badge: NSAttributedString?
        /// 行尾的淡字（聊天：「AI 已批准」「已跳过」）。
        var note: NSAttributedString?
        /// 箭头：可展开的行一直留着它的位置（量宽度时算进去），展开着或悬停时才画。
        var chevron: Icon?
        var showsChevron = true
        /// 记录最上、最下那一行的警示符号（出错）。
        var warningMark: Icon?
        private var isNote = false

        init(art: AgentTranscriptArt, hovered: Bool = false) {
            let style = AgentTranscriptArtDrawing.style
            let bump = style.textBump
            kind = art.kind
            isNote = art.isNote
            switch art.kind {
            case .edge:
                if art.isNote {
                    title = Self.text(art.title, TranscriptPlatform.readingFont(size: 11 + bump), UD.text3)
                } else if art.title.isEmpty {
                    // 读取中。
                    title = NSAttributedString()
                    icon = Self.symbol("ellipsis", size: 13, weight: .semibold, color: TranscriptPlatform.color(UD.text3))
                } else {
                    // 按钮的字、图标都淡一档（2026-12-14 用户定：「加载更早的消息」要浅一点）。
                    title = Self.text(art.title, TranscriptPlatform.systemFont(size: 12, weight: .medium), UD.text2)
                    if !art.symbol.isEmpty {
                        icon = Self.symbol(art.symbol, size: 10.5, weight: .semibold, color: TranscriptPlatform.color(UD.text3))
                    }
                }
                if !art.subtitle.isEmpty {
                    warningMark = Self.symbol("exclamationmark.triangle.fill", size: 11.5, weight: .medium,
                                              color: TranscriptPlatform.color(UD.caution))
                    subtitle = Self.text(art.subtitle, TranscriptPlatform.systemFont(size: 11.5), UD.caution, truncates: true)
                }
            case .divider:
                title = Self.text(art.title, TranscriptPlatform.systemFont(size: 11 + bump, weight: .medium), UD.text3)
            case .fold:
                title = Self.text(art.title, TranscriptPlatform.readingFont(size: 12 + bump), UD.text2, truncates: true)
                if art.isError { badge = Self.text(" · " + art.failedLabel, TranscriptPlatform.readingFont(size: 12 + bump), UD.danger) }
                chevron = Self.symbol(art.isOpen ? "chevron.down" : "chevron.forward", size: 8.5 + bump, weight: .semibold,
                                      color: TranscriptPlatform.color(UD.text3))
            case .action:
                title = Self.text(art.title, TranscriptPlatform.readingFont(size: 11 + bump), UD.accentInk)
            case .entry:
                icon = Self.symbol(art.symbol, size: 10.5, weight: .medium, color: TranscriptPlatform.color(UD.accentInk))
                title = Self.text(art.title, TranscriptPlatform.systemFont(size: 11.5, weight: .medium), UD.accentInk)
                if !art.subtitle.isEmpty {
                    subtitle = Self.text(art.subtitle, TranscriptPlatform.systemFont(size: 11), UD.text4, truncates: true)
                }
                chevron = Self.symbol("chevron.forward", size: 9, weight: .semibold, color: TranscriptPlatform.color(UD.text4))
            case .step(let mark):
                let tint: Color = switch mark {
                case .done: UD.success
                case .active: UD.accentInk
                case .pending: UD.text4
                }
                icon = Self.symbol(art.symbol, size: 11 + bump, weight: .regular, color: TranscriptPlatform.color(tint))
                title = Self.text(art.title, TranscriptPlatform.readingFont(size: 12.5 + bump), mark == .done ? UD.text3 : UD.text)
            case .spacer:
                title = NSAttributedString()
            case .speaker:
                icon = Self.symbol(art.symbol, size: 9.5, weight: .medium, color: TranscriptPlatform.color(UD.accentInk))
                title = Self.text(art.title, TranscriptPlatform.systemFont(size: 10.5, weight: .semibold), UD.text3)
            case .line:
                let note = art.isNote
                let muted = art.isMuted
                // 出错的一句（聊天的状态行，`AgentTranscriptStatusLine`）：图标、字都标红。
                let danger = note && art.isError
                if !art.symbol.isEmpty {
                    icon = Self.symbol(art.symbol, size: (note ? 10.5 : 11) + bump, weight: .regular,
                                       color: TranscriptPlatform.color(danger ? UD.danger : muted ? UD.text4 : UD.text3))
                }
                title = Self.text(art.title, TranscriptPlatform.readingFont(size: (note ? 11.5 : 12.5) + bump),
                                  danger ? UD.danger : muted ? UD.text4 : note ? UD.text3 : UD.text2)
                if !art.subtitle.isEmpty {
                    let font = art.subtitleIsCode ? TranscriptPlatform.monospacedFont(size: 11.5 + bump, weight: .regular)
                        : TranscriptPlatform.readingFont(size: 12 + bump)
                    subtitle = Self.text(art.subtitle, font, muted ? UD.text4 : UD.text3, truncates: true, struck: muted)
                }
                if art.isError, !art.failedLabel.isEmpty {
                    badge = Self.text(art.failedLabel, TranscriptPlatform.systemFont(size: 10.5 + bump, weight: .medium), UD.danger)
                }
                if !art.note.isEmpty {
                    self.note = Self.text(art.note, TranscriptPlatform.systemFont(size: 10 + bump), UD.text4)
                }
                // 箭头：展开着的朝下；收着的朝前、悬停时才画。
                if art.isExpandable {
                    chevron = Self.symbol(art.isOpen ? "chevron.down" : "chevron.forward", size: 9 + bump, weight: .semibold,
                                          color: TranscriptPlatform.color(UD.text4))
                    showsChevron = art.isOpen || hovered
                }
            }
        }

        private static func text(_ string: String, _ font: TranscriptFont, _ color: Color, truncates: Bool = false,
                                 struck: Bool = false) -> NSAttributedString {
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: TranscriptPlatform.color(color)]
            if struck {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attributes[.strikethroughColor] = TranscriptPlatform.color(UD.text4)
            }
            if truncates {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineBreakMode = .byTruncatingTail
                attributes[.paragraphStyle] = paragraph
            }
            return NSAttributedString(string: string, attributes: attributes)
        }

        /// 说话人那一行头像的边长。
        static let speakerAvatar: CGFloat = 20

        var lineHeight: CGFloat {
            if kind == .speaker { return max(Self.speakerAvatar, title.size().height) }
            return [title.size().height, subtitle?.size().height ?? 0, (badge?.size().height ?? 0) + 2, icon?.size.height ?? 0]
                .max() ?? 0
        }

        /// 画在这个宽里多高：计划清单的一步会折行，入口上下各多 4，其余一行。
        func height(width: CGFloat) -> CGFloat {
            switch kind {
            case .step:
                let room = max(width - AgentTranscriptArtDrawing.detailIndent - (icon?.size.width ?? 0)
                    - AgentTranscriptArtDrawing.style.lineSpacing, 20)
                let bounds = title.boundingRect(with: CGSize(width: room, height: .greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin], context: nil)
                return max(ceil(bounds.height), lineHeight)
            case .entry:
                return lineHeight + 8
            case .edge:
                // 按钮 24 高；淡字上下多空一截。
                return isNote ? lineHeight + 24 : max(24, lineHeight)
            default:
                return lineHeight
            }
        }

        /// 记录最上、最下那一行的按钮多大；没有按钮（淡字、读取中）为零。
        var edgeButtonSize: CGSize {
            guard !isNote, title.length > 0 else { return .zero }
            let iconWidth = icon.map { $0.size.width + 5 } ?? 0
            return CGSize(width: ceil(10 + iconWidth + title.size().width + 10), height: 24)
        }

        /// 警示那一句占多宽（符号加字，最宽到 `room`）。
        func edgeWarningWidth(room: CGFloat) -> CGFloat {
            guard let subtitle else { return 0 }
            let natural = (warningMark.map { $0.size.width + 6 } ?? 0) + subtitle.size().width
            return max(min(natural, room), 0)
        }

        var badgeWidth: CGFloat {
            let style = AgentTranscriptArtDrawing.style
            return (badge.map { $0.size().width + 10 + style.lineSpacing } ?? 0)
                + (note.map { $0.size().width + style.lineSpacing } ?? 0)
        }
        func chevronWidth(spacing: CGFloat) -> CGFloat { chevron.map { $0.size.width + spacing } ?? 0 }

        var naturalWidth: CGFloat {
            let style = AgentTranscriptArtDrawing.style
            switch kind {
            case .step:
                // 一步可以折行：宽给到一栏，量高时按栏宽折。
                return .greatestFiniteMagnitude
            case .entry:
                var width = AgentTranscriptArtDrawing.detailIndent + 8 + (icon?.size.width ?? 0) + 6 + title.size().width
                if let subtitle { width += 6 + subtitle.size().width }
                return width + chevronWidth(spacing: 6) + 8
            case .fold:
                return ceil(title.size().width) + 1 + (badge.map { $0.size().width } ?? 0) + chevronWidth(spacing: 6)
            case .speaker:
                return Self.speakerAvatar + 7 + title.size().width
            default:
                var width = icon == nil ? 0 : style.iconWidth + style.lineSpacing
                width += title.size().width
                if let subtitle { width += style.lineSpacing + subtitle.size().width }
                return width + badgeWidth + chevronWidth(spacing: style.lineSpacing)
            }
        }

        static func symbol(_ name: String, size: CGFloat, weight: TranscriptFont.Weight, color: TranscriptColor) -> Icon? {
            Icon(name, size: size, weight: weight, color: color)
        }
    }
}
