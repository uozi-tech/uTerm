import AppKit
import SwiftUI
import UDesignKit

/// 会话记录 Metal 文档里由宿主画的一行（`AgentTranscriptArt`，文档里是一张行内图）：量尺寸、画成像素交给核心。
/// 样子照现在的记录（`AgentDisclosureLine`、通知那一行、`AgentSubagentEntry`、`AgentPlanChecklist`、「显示全部」）：
/// 图标 16 宽、间距 8、标题 13.5、摘要 12.5 等宽或 13、出错的红胶囊、展开着的箭头朝下。只 Mac。
///
/// 一行最宽到这一栏的宽（`maxWidth`），摘要放不下就截掉尾巴；计划清单的一步太长就折行。颜色随视图的外观：
/// 换外观时宿主让核心丢掉旧像素、重要一遍。
@MainActor
enum AgentTranscriptArtDrawing {
    fileprivate static let style = AgentTranscriptStyle.platform
    /// 行上下各留的空（同 `AgentDisclosureLine` 的 `.padding(.vertical, 4)`）。
    private static let verticalPadding: CGFloat = 4
    /// 子代理入口、计划清单缩进到标题文字下面（同现在的记录展开内容的缩进）。
    fileprivate static var detailIndent: CGFloat { style.detailIndent }

    /// 你说的话贴身要多宽（点）：每一行按正文字体量，取最宽的，多给 4 点不让最后一个字因为舍入折下去。
    /// 长消息（贴进来的日志）、有代码块或表格的不量，给一个大数，核心按一栏能给的最宽画（同现在的记录，1500 字节以上不量）。
    nonisolated static func bubbleWidth(_ text: String) -> Int {
        let full = 4000
        guard text.utf8.count <= 1_500, !text.contains("```"), !text.contains("~~~"), !text.contains("|") else { return full }
        let font = NSFont.systemFont(ofSize: MarkdownStyle.transcriptBodySize)
        var widest: CGFloat = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let width = NSAttributedString(string: String(line), attributes: [.font: font]).size().width
            widest = max(widest, width)
        }
        return min(Int(widest.rounded(.up)) + 4, full)
    }

    /// 命令（`/review`）放进气泡时贴身要多宽：一行行内代码，按核心画行内代码的字（等宽、正文的 0.9）量，
    /// 加上代码底色两边的留白（核心的 `CODE_SPAN_SIDE` + `CODE_SPAN_GAP`，核心算进行宽：不加就折成两行）。
    nonisolated static func codeBubbleWidth(_ command: String) -> Int {
        let size = MarkdownStyle.transcriptBodySize * 0.9
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let width = NSAttributedString(string: command, attributes: [.font: font]).size().width
        let side = (size * 0.2).rounded() + size * 0.08
        return min(Int((width + side * 2).rounded(.up)) + 1, 4000)
    }

    /// 这一行占多大（点）。分隔线、记录最上最下那一行横贯一栏。
    static func size(of art: AgentTranscriptArt, maxWidth: CGFloat) -> CGSize {
        let pieces = Pieces(art: art)
        if art.kind == .edge {
            return CGSize(width: max(maxWidth, 1), height: ceil(pieces.height(width: maxWidth) + verticalPadding * 2))
        }
        if art.kind == .divider {
            return CGSize(width: max(maxWidth, 1), height: ceil(pieces.lineHeight + verticalPadding * 2))
        }
        let width = ceil(min(pieces.naturalWidth, maxWidth))
        let height = ceil(pieces.height(width: width) + verticalPadding * 2)
        return CGSize(width: max(width, 1), height: height)
    }

    /// 画成核心要的像素：自上而下的行，每个像素 BGRA、颜色乘过 alpha（sRGB）。
    /// `hovered`：指针在这一行上，可展开的行露出箭头（同 `AgentDisclosureLine` 悬停时）；箭头的位置一直留着，尺寸不变。
    static func pixels(of art: AgentTranscriptArt, size: CGSize, pixelWidth: Int, pixelHeight: Int,
                       appearance: NSAppearance, hovered: Bool = false) -> (bytes: [UInt8], bytesPerRow: Int)? {
        guard pixelWidth > 0, pixelHeight > 0, size.width > 0, size.height > 0 else { return nil }
        let bytesPerRow = pixelWidth * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * pixelHeight)
        let drew = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
                                          bytesPerRow: bytesPerRow, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                              | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            // 点 → 像素；上下翻过来，按 AppKit 翻转的坐标画（y 向下）。
            context.translateBy(x: 0, y: CGFloat(pixelHeight))
            context.scaleBy(x: CGFloat(pixelWidth) / size.width, y: -CGFloat(pixelHeight) / size.height)
            let graphics = NSGraphicsContext(cgContext: context, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            appearance.performAsCurrentDrawingAppearance {
                draw(art, in: CGRect(origin: .zero, size: size).insetBy(dx: 0, dy: verticalPadding), hovered: hovered)
            }
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        return drew ? (bytes, bytesPerRow) : nil
    }

    // MARK: 画

    private static func draw(_ art: AgentTranscriptArt, in rect: CGRect, hovered: Bool) {
        let pieces = Pieces(art: art, hovered: hovered)
        let middle = rect.midY
        switch art.kind {
        case .divider:
            let title = pieces.title
            let width = title.size().width
            let gap: CGFloat = 8
            let left = (rect.width - width) / 2
            NSColor(UD.border).setFill()
            NSRect(x: 0, y: middle - 0.5, width: max(left - gap, 0), height: 1).fill()
            NSRect(x: left + width + gap, y: middle - 0.5, width: max(rect.width - left - width - gap, 0), height: 1).fill()
            title.draw(at: NSPoint(x: left, y: middle - title.size().height / 2))
            return
        case .entry:
            let box = NSRect(x: detailIndent, y: rect.minY, width: rect.width - detailIndent, height: rect.height)
            NSColor(UD.accentSoft).setFill()
            NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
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
            pieces.title.draw(with: NSRect(x: x, y: rect.minY, width: rect.width - x, height: rect.height),
                              options: [.usesLineFragmentOrigin])
            return
        case .edge:
            drawEdge(pieces, art: art, in: rect)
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
            subtitle.draw(with: NSRect(x: x, y: middle - height / 2, width: room, height: height),
                          options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            x += room + 10
        }
        if art.isNote || button.width == 0 {
            // 淡字或读取中：只有字 / 省略号，没有按钮的框。
            if let icon = pieces.icon, art.title.isEmpty {
                icon.draw(in: CGRect(x: (rect.width - icon.size.width) / 2, y: middle - icon.size.height / 2,
                                     width: icon.size.width, height: icon.size.height).integral)
            } else if !art.title.isEmpty {
                let size = pieces.title.size()
                pieces.title.draw(at: NSPoint(x: (rect.width - size.width) / 2, y: middle - size.height / 2))
            }
            return
        }
        let box = NSRect(x: x, y: middle - button.height / 2, width: button.width, height: button.height)
        let path = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor(UD.fillSoft).setFill()
        path.fill()
        NSColor(UD.border).setStroke()
        path.lineWidth = 1
        path.stroke()
        var inner = box.minX + 10
        if let icon = pieces.icon {
            icon.draw(in: CGRect(x: inner, y: middle - icon.size.height / 2, width: icon.size.width,
                                 height: icon.size.height).integral)
            inner += icon.size.width + 5
        }
        let size = pieces.title.size()
        pieces.title.draw(at: NSPoint(x: inner, y: middle - size.height / 2))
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
            if art.mirrorsIcon, NSApp.userInterfaceLayoutDirection == .rightToLeft, let context = NSGraphicsContext.current {
                context.saveGraphicsState()
                let transform = NSAffineTransform()
                transform.translateX(by: frame.midX, yBy: 0)
                transform.scaleX(by: -1, yBy: 1)
                transform.translateX(by: -frame.midX, yBy: 0)
                transform.concat()
                icon.draw(in: frame)
                context.restoreGraphicsState()
            } else {
                icon.draw(in: frame)
            }
            x += box + spacing
        }
        let title = pieces.title
        title.draw(at: NSPoint(x: x, y: middle - title.size().height / 2))
        x += title.size().width
        // 摘要放得下多少画多少，尾巴截成「…」。后面还要留出胶囊和箭头的位置。
        let tail = pieces.badgeWidth + pieces.chevronWidth(spacing: spacing) + (art.kind == .entry ? 8 : 0)
        if let subtitle = pieces.subtitle {
            x += spacing
            let room = rect.width - x - tail
            if room > 8 {
                let height = subtitle.size().height
                subtitle.draw(with: NSRect(x: x, y: middle - height / 2, width: room, height: height),
                              options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                x += min(subtitle.size().width, room)
            }
        }
        if let badge = pieces.badge {
            x += spacing
            let size = badge.size()
            let capsule = NSRect(x: x, y: middle - size.height / 2 - 1, width: size.width + 10, height: size.height + 2)
            NSColor(UD.danger).withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: capsule, xRadius: capsule.height / 2, yRadius: capsule.height / 2).fill()
            badge.draw(at: NSPoint(x: x + 5, y: middle - size.height / 2))
            x += capsule.width
        }
        if let chevron = pieces.chevron, pieces.showsChevron {
            x += spacing
            chevron.draw(in: CGRect(x: x, y: middle - chevron.size.height / 2, width: chevron.size.width,
                                    height: chevron.size.height).integral)
        }
    }

    /// 一行的几样东西，量和画共用。
    private struct Pieces {
        let kind: AgentTranscriptArt.Kind
        var icon: NSImage?
        var title: NSAttributedString
        var subtitle: NSAttributedString?
        var badge: NSAttributedString?
        /// 箭头：可展开的行一直留着它的位置（量宽度时算进去），展开着或悬停时才画。
        var chevron: NSImage?
        var showsChevron = true
        /// 记录最上、最下那一行的警示符号（出错）。
        var warningMark: NSImage?
        private var isNote = false

        init(art: AgentTranscriptArt, hovered: Bool = false) {
            let style = AgentTranscriptArtDrawing.style
            let bump = style.textBump
            kind = art.kind
            isNote = art.isNote
            switch art.kind {
            case .edge:
                if art.isNote {
                    title = Self.text(art.title, ReadingFont.nsFont(size: 11 + bump), UD.text3)
                } else if art.title.isEmpty {
                    // 读取中。
                    title = NSAttributedString()
                    icon = Self.symbol("ellipsis", size: 13, weight: .semibold, color: NSColor(UD.text3))
                } else {
                    title = Self.text(art.title, NSFont.systemFont(ofSize: 12, weight: .medium), UD.text)
                    if !art.symbol.isEmpty {
                        icon = Self.symbol(art.symbol, size: 10.5, weight: .semibold, color: NSColor(UD.text2))
                    }
                }
                if !art.subtitle.isEmpty {
                    warningMark = Self.symbol("exclamationmark.triangle.fill", size: 11.5, weight: .medium,
                                              color: NSColor(UD.caution))
                    subtitle = Self.text(art.subtitle, NSFont.systemFont(ofSize: 11.5), UD.caution, truncates: true)
                }
            case .divider:
                title = Self.text(art.title, NSFont.systemFont(ofSize: 11 + bump, weight: .medium), UD.text3)
            case .action:
                title = Self.text(art.title, ReadingFont.nsFont(size: 11 + bump), UD.accent)
            case .entry:
                icon = Self.symbol(art.symbol, size: 10.5, weight: .medium, color: NSColor(UD.accent))
                title = Self.text(art.title, NSFont.systemFont(ofSize: 11.5, weight: .medium), UD.accent)
                if !art.subtitle.isEmpty {
                    subtitle = Self.text(art.subtitle, NSFont.systemFont(ofSize: 11), UD.text4, truncates: true)
                }
                chevron = Self.symbol("chevron.forward", size: 9, weight: .semibold, color: NSColor(UD.text4))
            case .step(let mark):
                let tint: Color = switch mark {
                case .done: UD.success
                case .active: UD.accent
                case .pending: UD.text4
                }
                icon = Self.symbol(art.symbol, size: 11 + bump, weight: .regular, color: NSColor(tint))
                title = Self.text(art.title, ReadingFont.nsFont(size: 12.5 + bump), mark == .done ? UD.text3 : UD.text)
            case .line:
                let note = art.isNote
                if !art.symbol.isEmpty {
                    icon = Self.symbol(art.symbol, size: (note ? 10.5 : 11) + bump, weight: .regular, color: NSColor(UD.text3))
                }
                title = Self.text(art.title, ReadingFont.nsFont(size: (note ? 11.5 : 12.5) + bump), note ? UD.text3 : UD.text2)
                if !art.subtitle.isEmpty {
                    let font = art.subtitleIsCode ? NSFont.monospacedSystemFont(ofSize: 11.5 + bump, weight: .regular)
                        : ReadingFont.nsFont(size: 12 + bump)
                    subtitle = Self.text(art.subtitle, font, UD.text3, truncates: true)
                }
                if art.isError, !art.failedLabel.isEmpty {
                    badge = Self.text(art.failedLabel, NSFont.systemFont(ofSize: 10.5 + bump, weight: .medium), UD.danger)
                }
                // 箭头：展开着的朝下；收着的朝前、悬停时才画（同 `AgentDisclosureLine`）。
                if art.isExpandable {
                    chevron = Self.symbol(art.isOpen ? "chevron.down" : "chevron.forward", size: 9 + bump, weight: .semibold,
                                          color: NSColor(UD.text4))
                    showsChevron = art.isOpen || hovered
                }
            }
        }

        private static func text(_ string: String, _ font: NSFont, _ color: Color, truncates: Bool = false)
            -> NSAttributedString {
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(color)]
            if truncates {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineBreakMode = .byTruncatingTail
                attributes[.paragraphStyle] = paragraph
            }
            return NSAttributedString(string: string, attributes: attributes)
        }

        var lineHeight: CGFloat {
            [title.size().height, subtitle?.size().height ?? 0, (badge?.size().height ?? 0) + 2, icon?.size.height ?? 0]
                .max() ?? 0
        }

        /// 画在这个宽里多高：计划清单的一步会折行，入口上下各多 4，其余一行。
        func height(width: CGFloat) -> CGFloat {
            switch kind {
            case .step:
                let room = max(width - AgentTranscriptArtDrawing.detailIndent - (icon?.size.width ?? 0)
                    - AgentTranscriptArtDrawing.style.lineSpacing, 20)
                let bounds = title.boundingRect(with: NSSize(width: room, height: .greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin])
                return max(ceil(bounds.height), lineHeight)
            case .entry:
                return lineHeight + 8
            case .edge:
                // 按钮 24 高；淡字上下多空一截（同现在的记录 `.padding(.vertical, 24)` 减掉行间距）。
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

        var badgeWidth: CGFloat { badge.map { $0.size().width + 10 + AgentTranscriptArtDrawing.style.lineSpacing } ?? 0 }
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
            default:
                var width = icon == nil ? 0 : style.iconWidth + style.lineSpacing
                width += title.size().width
                if let subtitle { width += style.lineSpacing + subtitle.size().width }
                return width + badgeWidth + chevronWidth(spacing: style.lineSpacing)
            }
        }

        static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImage? {
            let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
                .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
            return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        }
    }
}
