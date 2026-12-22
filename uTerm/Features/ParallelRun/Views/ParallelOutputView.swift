#if canImport(AppKit)
import AppKit
import SwiftUI
import UDesignKit

/// 一台主机的命令输出（Shell 窗格 / AI 泳道「原始命令与输出」）。`NSTextView`，只读、可跨行选中。
///
/// 不用 `LazyVStack { ForEach(lines) }`：每来一批输出整个懒栈要重新估高、贴底要解析一遍行 id，24 台一起刷时
/// 主线程一批十几毫秒，还涨着（数字见 `docs/scroll-perf-findings.md`）。这里只把新来的行接在文本末尾。
struct ParallelOutputView: NSViewRepresentable {
    enum Sizing {
        /// 铺满给它的空间，自己滚，停在底部时跟着新输出走。
        case scrolls
        /// 内容多高就多高，滚动归外层。
        case fitsContent
    }

    let lines: [ParallelTermLine]
    var showsCaret = false
    let sizing: Sizing
    /// 文字四周的留白。
    var inset = NSSize.zero

    static let style: ParallelOutputStyle = {
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        var style = ParallelOutputStyle(
            font: font,
            command: .init(mark: NSColor(UD.accentInk), text: NSColor(UD.text)),
            output: .init(mark: .clear, text: NSColor(UD.text3)),
            success: .init(mark: NSColor(UD.success), text: NSColor(UD.success)),
            failure: .init(mark: NSColor(UD.danger), text: NSColor(UD.danger)))
        style.raise = style.lineHeight - NSLayoutManager().defaultLineHeight(for: font)
        return style
    }()

    func makeNSView(context: Context) -> ParallelOutputHost { ParallelOutputHost(scrolls: sizing == .scrolls) }

    func updateNSView(_ view: ParallelOutputHost, context: Context) {
        view.apply(lines: lines, showsCaret: showsCaret, inset: inset)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ParallelOutputHost, context: Context) -> CGSize? {
        let width = min(max(proposal.width ?? 300, 0), 10_000)
        switch sizing {
        case .scrolls: return CGSize(width: width, height: min(max(proposal.height ?? 200, 0), 10_000))
        case .fitsContent: return CGSize(width: width, height: nsView.contentHeight(width: width))
        }
    }
}

/// 用 TextKit 1：输出一行行接在末尾、一直贴着底看。TextKit 2 每接一行要把视口重排几遍（24 台一起刷一拍 40 多毫秒），
/// TextKit 1 只排新来的那几行。
///
/// 自己滚的那种不当场写：各窗格排队，由 `ParallelOutputPump` 每一帧分一点时间写。先排末尾和看得见的，一次回来几百行时
/// 中间没排的等有空再补。
final class ParallelOutputHost: NSView, ParallelOutputPumped {
    let textView: ParallelOutputTextView
    /// 自己滚时才有；内容多高就多高时文本视图直接铺满。
    let scrollView: NSScrollView?
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    private var cursor = ParallelOutputCursor()
    private var hasCaret = false
    /// 停在底部：新输出来了、窗格变了大小都跟着到底。用户往上翻就松开，翻回底部再接上。
    private(set) var followsTail = true
    /// 正在接新行、滚到底、补排：这期间的高度和偏移变化是自己弄出来的，不当成用户滚动。
    private var isAdjusting = false
    private var measured: (width: CGFloat, length: Int, height: CGFloat)?
    private var pending: (lines: [ParallelTermLine], showsCaret: Bool)?
    private var lastWrite: CFTimeInterval = 0

    init(scrolls: Bool) {
        layoutManager.allowsNonContiguousLayout = scrolls
        layoutManager.backgroundLayoutEnabled = false
        storage.addLayoutManager(layoutManager)
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        textView = ParallelOutputTextView(frame: .zero, textContainer: container)
        scrollView = scrolls ? NSScrollView() : nil
        super.init(frame: .zero)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.focusRingType = .none
        textView.isHorizontallyResizable = false
        // 只读的机器输出：每接一行都去查拼写、认链接和日期，比排版本身贵得多。
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        guard let scrollView else {
            textView.isVerticallyResizable = false
            addSubview(textView)
            return
        }
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)
        NotificationCenter.default.addObserver(self, selector: #selector(clipBoundsDidChange),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        if let scrollView {
            guard scrollView.frame != bounds else { return }
            adjusting {
                scrollView.frame = bounds
                alignToTail()
            }
            // 宽度变了，看不见的那些行要重排。
            ParallelOutputPump.shared.enqueue(self)
        } else if textView.frame != bounds {
            textView.frame = bounds
        }
    }

    func apply(lines: [ParallelTermLine], showsCaret: Bool, inset: NSSize) {
        if textView.textContainerInset != inset { textView.textContainerInset = inset }
        guard scrollView != nil else { return write(lines, showsCaret: showsCaret) }
        pending = (lines, showsCaret)
        ParallelOutputPump.shared.enqueue(self)
    }

    private func write(_ lines: [ParallelTermLine], showsCaret: Bool) {
        let step = cursor.advance(to: lines)
        if case .none = step, showsCaret == hasCaret { return }
        let style = ParallelOutputView.style
        let tail = NSMutableAttributedString()
        switch step {
        case .none: break
        case .rewrite: tail.append(ParallelOutputText.attributed(lines[...], style: style, continuing: false))
        case .append(let from): tail.append(ParallelOutputText.attributed(lines[from...], style: style, continuing: true))
        }
        let start = cursor.length
        cursor.length = start + tail.length
        if showsCaret {
            let caret = NSTextAttachment()
            caret.image = Self.caretImage
            tail.append(ParallelOutputText.caret(caret, style: style, continuing: cursor.length > 0))
        }
        hasCaret = showsCaret
        measured = nil
        adjusting {
            storage.replaceCharacters(in: NSRange(location: start, length: storage.length - start), with: tail)
            alignToTail()
        }
    }

    /// 全部内容在 `width` 宽度下的高度。内容没变就不再排一遍。
    func contentHeight(width: CGFloat) -> CGFloat {
        if let measured, measured.width == width, measured.length == storage.length { return measured.height }
        if textView.frame.width != width { textView.setFrameSize(NSSize(width: width, height: max(textView.frame.height, 1))) }
        layoutManager.ensureLayout(for: container)
        let height = ceil(layoutManager.usedRect(for: container).height) + textView.textContainerInset.height * 2
        measured = (width, storage.length, height)
        return height
    }

    // MARK: 分时写入

    /// 补排一次排多少字，约 2 毫秒。
    private static let fillLength = 2_000

    /// 写攒着的行，或者补排一小段没排过的。返回还有没有活。
    func pump(at now: CFTimeInterval) -> Bool {
        if let pending {
            guard now - lastWrite >= ParallelOutputPump.writeInterval else { return true }
            lastWrite = now
            self.pending = nil
            write(pending.lines, showsCaret: pending.showsCaret)
            return true
        }
        let unlaid = layoutManager.firstUnlaidCharacterIndex()
        guard unlaid < storage.length, scrollView != nil else { return false }
        adjusting {
            // 往上翻着看时，上面补排出来的高度变化要补到偏移上，眼前的字才不动。
            let reading = followsTail ? nil : topLine()
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: unlaid, length: min(Self.fillLength, storage.length - unlaid)))
            textView.sizeToFit()
            if followsTail {
                alignToTail()
            } else if let reading, let now = topLine(character: reading.character), abs(now.y - reading.y) > 0.5 {
                scroll(to: (scrollView?.contentView.bounds.minY ?? 0) + now.y - reading.y)
            }
        }
        return layoutManager.firstUnlaidCharacterIndex() < storage.length
    }

    /// 露出来的第一行：它的第一个字、行顶的纵坐标。给了 `character` 就查那个字所在的行。
    private func topLine(character: Int? = nil) -> (character: Int, y: CGFloat)? {
        guard storage.length > 0, let scrollView else { return nil }
        let glyph: Int
        if let character {
            glyph = layoutManager.glyphIndexForCharacter(at: character)
        } else {
            let top = scrollView.contentView.bounds.minY - textView.textContainerOrigin.y
            glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: top), in: container)
        }
        return (layoutManager.characterIndexForGlyph(at: glyph), layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY)
    }

    // MARK: 跟随末尾

    private func adjusting(_ body: () -> Void) {
        let outer = isAdjusting
        isAdjusting = true
        body()
        isAdjusting = outer
    }

    private func alignToTail() {
        guard followsTail, let scrollView, scrollView.contentSize.height > 0, storage.length > 0 else { return }
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: storage.length - 1, length: 1))
        textView.sizeToFit()
        // 滚过去才排出末尾那一屏、量准高度，差一点就再挪一次。
        for _ in 0..<3 {
            let bottom = max(0, textView.frame.height - scrollView.contentSize.height)
            guard abs(scrollView.contentView.bounds.minY - bottom) > 0.5 else { break }
            scroll(to: bottom)
        }
    }

    private func scroll(to y: CGFloat) {
        guard let scrollView else { return }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    @objc private func clipBoundsDidChange() {
        guard !isAdjusting, let scrollView else { return }
        followsTail = AgentScrollPolicy.isNearBottom(visibleMaxY: scrollView.documentVisibleRect.maxY,
                                                     contentHeight: textView.frame.height)
    }

    /// 颜色在画的那一刻按当前外观取，切深浅色不用重做。
    private static let caretImage: NSImage = {
        let image = NSImage(size: NSSize(width: 7, height: 13), flipped: false) { rect in
            NSColor(UD.accentInk).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
            return true
        }
        image.accessibilityDescription = String(localized: "运行中")
        return image
    }()
}

/// 复制、拖出、交给服务菜单的都是输出原文，不带行首标记和光标块。
final class ParallelOutputTextView: NSTextView {
    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let storage = textStorage else { return super.writeSelection(to: pasteboard, type: type) }
        let text = selectedRanges.map { ParallelOutputText.plainText(storage.attributedSubstring(from: $0.rangeValue)) }
            .joined(separator: "\n")
        return pasteboard.setString(text, forType: .string)
    }
}
#endif
