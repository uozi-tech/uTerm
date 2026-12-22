import SwiftUI
import UIKit

/// 大屏网格里一格的命令输出（iOS）。`UITextView`，自己滚、贴底跟随，只读、可跨行选中；与 macOS 的 `ParallelOutputView`
/// 共用排版、增量追加和写入节拍（`ParallelOutputText` / `ParallelOutputCursor` / `ParallelOutputPump`）。
///
/// 只用在定高的格子里。窄屏那一列格高随输出，要给高度就得先把整格排一遍，成本跟着行数走，仍用懒栈
///（数字见 `docs/scroll-perf-findings.md`）。
struct ParOutputView: UIViewRepresentable {
    let lines: [PLine]
    let accent: Color
    var inset = UIEdgeInsets.zero

    func makeUIView(context: Context) -> ParOutputHost { ParOutputHost() }

    func updateUIView(_ view: ParOutputHost, context: Context) {
        view.apply(lines: lines, accent: UIColor(accent), font: M.uiMono(12.5), inset: inset)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ParOutputHost, context: Context) -> CGSize? {
        CGSize(width: min(max(proposal.width ?? 300, 0), 10_000), height: min(max(proposal.height ?? 200, 0), 10_000))
    }
}

final class ParOutputHost: UIView, ParallelOutputPumped {
    let textView = ParOutputTextView()
    private var cursor = ParallelOutputCursor()
    private var ink: (accent: UIColor, font: UIFont)?
    private var pending: [PLine]?
    private var lastWrite: CFTimeInterval = 0

    init() {
        super.init(frame: .zero)
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(lines: [PLine], accent: UIColor, font: UIFont, inset: UIEdgeInsets) {
        if textView.textContainerInset != inset { textView.textContainerInset = inset }
        if ink?.accent != accent || ink?.font != font {
            ink = (accent, font)
            cursor.reset()
        }
        pending = lines
        ParallelOutputPump.shared.enqueue(self)
    }

    func pump(at now: CFTimeInterval) -> Bool {
        guard let pending else { return false }
        guard now - lastWrite >= ParallelOutputPump.writeInterval else { return true }
        lastWrite = now
        self.pending = nil
        write(pending)
        return true
    }

    private func write(_ lines: [PLine]) {
        guard let (accent, font) = ink else { return }
        let style = ParallelOutputStyle(font: font,
                                        command: .init(mark: accent, text: UIColor(M.text)),
                                        output: .init(mark: .clear, text: UIColor(M.text3)),
                                        success: .init(mark: UIColor(M.success), text: UIColor(M.text3)),
                                        failure: .init(mark: UIColor(M.danger), text: UIColor(M.danger)))
        let start: Int
        let tail: NSAttributedString
        switch cursor.advance(to: lines) {
        case .none: return
        case .rewrite:
            start = 0
            tail = ParallelOutputText.attributed(lines[...], style: style, continuing: false)
        case .append(let from):
            start = cursor.length
            tail = ParallelOutputText.attributed(lines[from...], style: style, continuing: true)
        }
        cursor.length = start + tail.length
        let storage = textView.textStorage
        storage.replaceCharacters(in: NSRange(location: start, length: storage.length - start), with: tail)
        textView.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if textView.frame != bounds { textView.frame = bounds }
    }
}

/// 停在底部时新输出来了、格子变了大小都跟着到底。用户往上翻就松开，翻回底部再接上。
final class ParOutputTextView: UITextView {
    /// 用户翻上去了。
    private var isReadingBack = false

    convenience init() {
        self.init(usingTextLayoutManager: true)
        isEditable = false
        isSelectable = true
        backgroundColor = .clear
        textContainer.lineFragmentPadding = 0
        contentInsetAdjustmentBehavior = .never
        // 终端输出：从右到左的界面语言下也按终端的方向排。
        semanticContentAttribute = .forceLeftToRight
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isReadingBack, !isTracking, !isDecelerating, bounds.height > 0 else { return }
        // 没排到的部分位置是估的，挪过去才量准，差一点就再挪一次。
        for _ in 0..<3 {
            let bottom = max(0, tailY - bounds.height)
            guard abs(contentOffset.y - bottom) > 0.5 else { break }
            contentOffset = CGPoint(x: 0, y: bottom)
            textLayoutManager?.textViewportLayoutController.layoutViewport()
        }
    }

    /// 最后一行的下沿（含下边距）。不看 `contentSize`：新输出刚接上时它还是旧的。
    private var tailY: CGFloat {
        guard let layout = textLayoutManager else { return contentSize.height }
        var y: CGFloat = 0
        layout.enumerateTextLayoutFragments(from: layout.documentRange.endLocation,
                                            options: [.reverse, .ensuresLayout, .ensuresExtraLineFragment]) { fragment in
            y = fragment.layoutFragmentFrame.maxY
            return false
        }
        return textContainerInset.top + y + textContainerInset.bottom
    }

    override var contentOffset: CGPoint {
        didSet {
            guard isTracking || isDecelerating else { return }
            isReadingBack = !AgentScrollPolicy.isNearBottom(visibleMaxY: contentOffset.y + bounds.height,
                                                            contentHeight: contentSize.height)
        }
    }

    /// 拷出去的是输出原文，不带行首标记。
    override func copy(_ sender: Any?) {
        guard selectedRange.length > 0 else { return super.copy(sender) }
        UIPasteboard.general.string = ParallelOutputText.plainText(textStorage.attributedSubstring(from: selectedRange))
    }
}
