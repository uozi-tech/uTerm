import SwiftUI
import UIKit

/// 文件预览的纯文本：只读的 `UITextView`，不折行、横竖都能滚，可跨行选中。
///
/// 不用 `ScrollView { Text }` / `LazyVStack`：前者每滚一步重画整篇（1900 行一步 12 ms），后者还只能一行一行选
///（数字见 `docs/scroll-perf-findings.md`）。这里只排、只画看得见的那一屏。
struct FilePreviewTextView: UIViewRepresentable {
    let text: String
    let highlighted: NSAttributedString?
    let font: UIFont

    func makeUIView(context: Context) -> FilePreviewTextUIView { FilePreviewTextUIView() }

    func updateUIView(_ view: FilePreviewTextUIView, context: Context) {
        view.show(text, highlighted: highlighted, font: font)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: FilePreviewTextUIView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

final class FilePreviewTextUIView: UITextView {
    private static let padding: CGFloat = 16
    /// 一行最宽排到这里，再长的（压缩过的 JSON、JS）折到下一行（`foldingLongLines`）：图层最宽 16384 像素，3 倍屏上再宽就画不出来。
    private static let maxLineWidth: CGFloat = 5_000

    private var shown: (text: String, highlighted: NSAttributedString?, font: UIFont)?
    private var lineWidth: CGFloat = 0

    private let wideContainer: WideTextContainer
    private let content = NSTextContentStorage()

    init() {
        wideContainer = WideTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        let layout = NSTextLayoutManager()
        layout.textContainer = wideContainer
        content.addTextLayoutManager(layout)
        super.init(frame: .zero, textContainer: wideContainer)
        isEditable = false
        isSelectable = true
        backgroundColor = .clear
        alwaysBounceVertical = true
        contentInsetAdjustmentBehavior = .always
        textContainerInset = UIEdgeInsets(top: Self.padding, left: Self.padding, bottom: Self.padding, right: Self.padding)
        textContainer.lineFragmentPadding = 0
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: FilePreviewTextUIView, _) in
            if view.shown?.highlighted != nil { view.rebuild() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ text: String, highlighted: NSAttributedString?, font: UIFont) {
        if let shown, shown.font == font, shown.text == text { return }
        shown = (text, highlighted, font)
        rebuild()
        contentOffset = CGPoint(x: -adjustedContentInset.left, y: -adjustedContentInset.top)
    }

    private func rebuild() {
        guard let shown else { return }
        let columnWidth = ("0" as NSString).size(withAttributes: [.font: shown.font]).width.rounded(.up)
        let naturalWidth = Self.widestLine(in: shown.text) * columnWidth
        lineWidth = min(naturalWidth, Self.maxLineWidth)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.minimumLineHeight = TextHeadMeasure.lineHeight(shown.font)
        let content = NSMutableAttributedString(string: shown.text, attributes: [
            .font: shown.font, .foregroundColor: UIColor(M.text), .paragraphStyle: paragraph])
        if let highlighted = shown.highlighted {
            // 先按此刻的外观把颜色定下来：动态颜色画一段要问一次，一屏几百段时滚一步多出好几毫秒。
            var resolved: [UIColor: UIColor] = [:]
            highlighted.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: highlighted.length)) { value, range, _ in
                guard let color = value as? UIColor else { return }
                let flat = resolved[color] ?? color.resolvedColor(with: traitCollection)
                resolved[color] = flat
                content.addAttribute(.foregroundColor, value: flat, range: range)
            }
        }
        attributedText = naturalWidth > Self.maxLineWidth
            ? Self.foldingLongLines(content, columns: Int(Self.maxLineWidth / columnWidth)) : content
        setNeedsLayout()
    }

    /// 太长的行切成几段：一整段十几万字排一次要好几百毫秒，还随长度往上翻。切口是加进去的换行，拷贝时去掉。
    static func foldingLongLines(_ text: NSAttributedString, columns: Int) -> NSAttributedString {
        let source = text.string as NSString
        let result = NSMutableAttributedString()
        var line = 0
        while line < source.length {
            let end = NSMaxRange(source.lineRange(for: NSRange(location: line, length: 0)))
            var piece = line
            while end - piece > columns {
                let cut = NSMaxRange(source.rangeOfComposedCharacterSequence(at: piece + columns - 1))
                guard cut < end else { break }
                result.append(text.attributedSubstring(from: NSRange(location: piece, length: cut - piece)))
                var attributes = text.attributes(at: cut - 1, effectiveRange: nil)
                attributes[fold] = true
                result.append(NSAttributedString(string: "\n", attributes: attributes))
                piece = cut
            }
            result.append(text.attributedSubstring(from: NSRange(location: piece, length: end - piece)))
            line = end
        }
        return result
    }

    private static let fold = NSAttributedString.Key("uTermFilePreviewFold")

    static func unfolded(_ text: NSAttributedString) -> String {
        let result = NSMutableAttributedString(attributedString: text)
        result.enumerateAttribute(fold, in: NSRange(location: 0, length: result.length), options: .reverse) { value, range, _ in
            if value != nil { result.deleteCharacters(in: range) }
        }
        return result.string
    }

    override func copy(_ sender: Any?) {
        guard selectedRange.length > 0 else { return super.copy(sender) }
        UIPasteboard.general.string = Self.unfolded(textStorage.attributedSubstring(from: selectedRange))
    }

    override func layoutSubviews() {
        wideContainer.lineWidth = max(lineWidth, bounds.width - Self.padding * 2)
        super.layoutSubviews()
    }

    /// `UITextView` 只认竖着滚：它把内容宽度设成自己的宽度，这里换成最宽那一行的。
    override var contentSize: CGSize {
        get { super.contentSize }
        set { super.contentSize = CGSize(width: max(newValue.width, lineWidth + Self.padding * 2), height: newValue.height) }
    }

    /// `UITextView` 每次排版都把容器改回自己的宽度（关了 `widthTracksTextView` 也改），所以宽度在这里顶住。
    private nonisolated final class WideTextContainer: NSTextContainer {
        var lineWidth: CGFloat = 0 {
            didSet { if lineWidth != oldValue { size = CGSize(width: lineWidth, height: .greatestFiniteMagnitude) } }
        }

        override var size: CGSize {
            get { super.size }
            set { super.size = CGSize(width: lineWidth, height: newValue.height) }
        }
    }

    /// 最宽的一行有几个字宽，往宽里估：ASCII 算 1，别的字算 2，表情算 3，制表符算 4。
    nonisolated static func widestLine(in text: String) -> CGFloat {
        var text = text
        return text.withUTF8 { bytes in
            var widest = 0
            var current = 0
            for byte in bytes {
                switch byte {
                case 0x0A: widest = max(widest, current); current = 0
                case 0x09: current += 4
                case 0x00..<0x80: current += 1
                case 0x80..<0xC0: break
                case 0xF0...: current += 3
                default: current += 2
                }
            }
            return CGFloat(max(widest, current))
        }
    }
}
