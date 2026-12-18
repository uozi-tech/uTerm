import SwiftUI
import UDesignKit
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

/// Code 标签页的会话记录：通用的 Metal 文档宿主（`MarkdownDocumentView`，两端各一个、接口相同）配上记录自己的几样，
/// 两端共用这一份：样子（`MarkdownDocumentStyle.transcript`）、宿主画的行内图（工具行、思考、最上最下那一行，
/// `AgentTranscriptArtDrawing`；地址经 `artLookup` 认）、点了行内图（`onArt`）、展开收起一行（`replace(_:)`）、
/// 命中那一条垫的底的圆角。SwiftUI 那一层和协调器在 `AgentTranscriptMetalMessages.swift`。
final class AgentTranscriptMetalView: MarkdownDocumentView, MarkdownDocumentInlineArt {
    /// 图片地址 → 宿主画的行内图（`AgentTranscriptDocument.art(forAddress:)`）。
    var artLookup: ((String) -> AgentTranscriptArt?)?
    /// 点了一张能展开 / 打开的行内图。
    var onArt: ((AgentTranscriptArt) -> Void)?

    /// `style`：聊天的样子（`MarkdownDocumentStyle.chat(_:)`）；会话记录用 `init(frame:)`。
    override init(frame: CGRect, style: MarkdownDocumentStyle) {
        super.init(frame: frame, style: style)
        inlineArt = self
        markCornerRadius = AgentTranscriptStyle.platform.cardRadius
    }

    convenience init(frame: CGRect) {
        self.init(frame: frame, style: .transcript)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 换掉文档里的一段（展开、收起一行）。
    func replace(_ edit: AgentTranscriptDocument.Edit, announces: Bool = true) {
        replace(start: edit.start, end: edit.end, with: edit.text, announces: announces)
    }

    // MARK: 行内图

    func owns(_ address: String) -> Bool { artLookup?(address) != nil }

    func size(of address: String, maxWidth: CGFloat) -> CGSize {
        artLookup?(address).map { AgentTranscriptArtDrawing.size(of: $0, maxWidth: maxWidth) } ?? .zero
    }

    func pixels(of address: String, size: CGSize, pixelWidth: Int, pixelHeight: Int,
                appearance: MarkdownPlatformAppearance, hovered: Bool) -> (bytes: [UInt8], bytesPerRow: Int)? {
        guard let art = artLookup?(address) else { return nil }
        return AgentTranscriptArtDrawing.pixels(of: art, size: size, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                                                appearance: appearance, hovered: hovered)
    }

    func isPressable(_ address: String) -> Bool { artLookup?(address)?.isExpandable == true }

    /// 可展开的一行：指针移上去露出箭头（Mac）。
    func revealsOnHover(_ address: String) -> Bool {
        guard let art = artLookup?(address) else { return false }
        return art.isExpandable && art.kind == .line
    }

    func press(_ address: String) {
        guard let art = artLookup?(address) else { return }
        onArt?(art)
    }
}

extension MarkdownDocumentStyle {
    /// 会话记录：正文 14、行高 21（1.5 倍），一栏最宽 780、两边至少留 28（Mac）；iOS 正文跟着「文字大小」（默认 17）、
    /// 两边留 16。标题按对话界面的比例（`TranscriptPlatform.headingScale`）。半透明的灰底叠到卡片底色（`UD.card`）上。
    static var transcript: MarkdownDocumentStyle {
        let scale = TranscriptPlatform.headingScale
        let headings = [scale.0, scale.1, scale.2, scale.3, scale.4, scale.5]
        #if canImport(AppKit)
        return MarkdownDocumentStyle(
            bodySize: .points(transcriptBodySize), pagePadding: 28, headingScale: headings,
            colors: Colors(text: .labelColor, secondary: .secondaryLabelColor, link: .linkColor,
                           codeBackground: .quaternarySystemFill, codeBorder: NSColor(UD.border),
                           codeBlock: .quinarySystemFill, rule: .separatorColor, quoteBar: .tertiaryLabelColor,
                           selection: .selectedTextBackgroundColor, selectionEdge: .controlAccentColor,
                           find: .findHighlightColor, bubble: NSColor(UD.card), surface: NSColor(UD.card)))
        #else
        return MarkdownDocumentStyle(
            bodySize: .dynamicType, pagePadding: AgentTranscriptStyle.platform.columnPadding, headingScale: headings,
            colors: Colors(text: .label, secondary: .secondaryLabel, link: .link,
                           codeBackground: .tertiarySystemFill, codeBorder: UIColor(UD.border),
                           codeBlock: .quaternarySystemFill, rule: .separator, quoteBar: .tertiaryLabel,
                           selection: UIColor.tintColor.withAlphaComponent(0.25), selectionEdge: .tintColor,
                           find: UIColor.systemYellow.withAlphaComponent(0.45), bubble: UIColor(UD.card),
                           surface: UIColor(UD.card)))
        #endif
    }
}
