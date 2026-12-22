import Foundation
import QuartzCore
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// 并行执行一台主机的输出怎么写成富文本。macOS（`ParallelOutputView`）与 iOS（`ParOutputView`）共用。
///
/// 一行输出一段：行首标记（`$` / `✓` / `✕`）、制表位、正文，折行从正文那一列续起。标记和收尾的光标块是画给人看的，
/// 复制时按 `decoration` 剔掉（见 `plainText`）。
@MainActor
struct ParallelOutputStyle {
    /// 某类行的颜色：行首标记、正文。
    struct Ink {
        let mark: MarkdownPlatformColor
        let text: MarkdownPlatformColor
    }

    let font: MarkdownPlatformFont
    let command: Ink
    let output: Ink
    let success: Ink
    let failure: Ink
    /// 每行上移多少。TextKit 1 把 `lineHeight` 比字体自己高出来的那一截全加在字的上面，要抬回去。
    var raise: CGFloat = 0

    /// 标记那一列加间距的宽度，折行也从这里起。
    var textColumn: CGFloat {
        ("$" as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 7
    }

    /// 一行的高度，与 SwiftUI `Text` 同值。
    var lineHeight: CGFloat { TextHeadMeasure.lineHeight(font) }

    /// 终端输出恒从左到右，不随界面语言翻转。
    fileprivate var paragraph: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = .left
        style.baseWritingDirection = .leftToRight
        style.minimumLineHeight = lineHeight
        // SwiftUI `Text` 的折行习惯：不让最后一行只剩一个词。
        style.lineBreakStrategy = .standard
        style.paragraphSpacing = 1
        style.headIndent = textColumn
        style.tabStops = [NSTextTab(textAlignment: .left, location: textColumn)]
        style.defaultTabInterval = 28
        return style
    }

    fileprivate func ink(_ kind: ParallelTermLine.Kind) -> Ink {
        switch kind {
        case .cmd: command
        case .out: output
        case .ok: success
        case .err: failure
        }
    }
}

@MainActor
enum ParallelOutputText {
    /// 画给人看、不属于输出原文的字：行首标记、光标块。
    static let decoration = NSAttributedString.Key("uTermParallelOutputDecoration")

    private static func mark(_ kind: ParallelTermLine.Kind) -> String {
        switch kind {
        case .cmd: "$"
        case .ok: "✓"
        case .err: "✕"
        case .out: " "
        }
    }

    /// `lines` 接在已有内容后面时 `continuing` 为 true：先换行再写。
    static func attributed(_ lines: ArraySlice<ParallelTermLine>, style: ParallelOutputStyle,
                           continuing: Bool) -> NSAttributedString {
        let paragraph = style.paragraph
        let output = NSMutableAttributedString()
        for (offset, line) in lines.enumerated() {
            let ink = style.ink(line.kind)
            let body: [NSAttributedString.Key: Any] = [.font: style.font, .paragraphStyle: paragraph,
                                                       .foregroundColor: ink.text, .baselineOffset: style.raise]
            if continuing || offset > 0 { output.append(NSAttributedString(string: "\n", attributes: body)) }
            var prefix = body
            prefix[.foregroundColor] = ink.mark
            prefix[decoration] = true
            output.append(NSAttributedString(string: mark(line.kind) + "\t", attributes: prefix))
            output.append(NSAttributedString(string: softened(line.text), attributes: body))
        }
        return output
    }

    /// 运行中末尾的光标块（不闪）。自成一段，新输出来时整段换掉。
    static func caret(_ attachment: NSTextAttachment, style: ParallelOutputStyle, continuing: Bool) -> NSAttributedString {
        attachment.bounds = CGRect(x: 0, y: style.font.descender.rounded(), width: 7, height: 13)
        let output = NSMutableAttributedString(string: continuing ? "\n" : "")
        output.append(NSAttributedString(attachment: attachment))
        output.addAttributes([.font: style.font, .paragraphStyle: style.paragraph, .baselineOffset: style.raise,
                              decoration: true],
                             range: NSRange(location: 0, length: output.length))
        return output
    }

    /// 选中的一段对应的原文。
    static func plainText(_ selection: NSAttributedString) -> String {
        let text = NSMutableAttributedString(attributedString: selection)
        text.enumerateAttribute(decoration, in: NSRange(location: 0, length: text.length), options: .reverse) { value, range, _ in
            if value != nil { text.deleteCharacters(in: range) }
        }
        return text.string.replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    /// 一条命令里可以有换行：换成行分隔符，整条仍是一段，折行对齐到正文那一列。
    private static func softened(_ text: String) -> String {
        guard text.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D }) else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\u{2028}")
            .replacingOccurrences(of: "\n", with: "\u{2028}")
            .replacingOccurrences(of: "\r", with: "\u{2028}")
    }
}

/// 已经写进文本视图的是哪些行。输出只在末尾追加，所以认首尾两行的 id 就知道是接着写还是从头写。
nonisolated struct ParallelOutputCursor {
    private var count = 0
    private var first: UUID?
    private var last: UUID?
    /// 那些行占的 UTF-16 长度，之后是光标块。
    var length = 0

    enum Step {
        case none
        /// 从头重写全部。
        case rewrite
        /// 从第几行起接着写。
        case append(from: Int)
    }

    mutating func advance(to lines: [ParallelTermLine]) -> Step {
        let continues = count > 0 && lines.count >= count && lines[0].id == first && lines[count - 1].id == last
        let from = count
        let unchanged = lines.count == count && (continues || count == 0)
        count = lines.count
        first = lines.first?.id
        last = lines.last?.id
        if unchanged { return .none }
        if continues { return .append(from: from) }
        length = 0
        return .rewrite
    }

    /// 换了字体或颜色：下次整个重写。
    mutating func reset() { self = ParallelOutputCursor() }
}

/// 往窗格里写输出要排队的一方。
@MainActor
protocol ParallelOutputPumped: AnyObject {
    /// 写攒着的行（或补一点别的活），返回还有没有活。
    func pump(at now: CFTimeInterval) -> Bool
}

/// 所有窗格共用一个写入节拍：每一帧最多用掉 `budget`，排在后面的下一帧再写。24 台一起回来几百行时，画面分几帧填满，
/// 而不是主线程停几百毫秒。
@MainActor
final class ParallelOutputPump {
    static let shared = ParallelOutputPump()

    /// 一个窗格两次写入至少隔这么久：一阵输出里新行来得比眼睛看得还密。
    static let writeInterval: CFTimeInterval = 0.05
    private static let budget: CFTimeInterval = 0.005
    private struct Waiting { weak var view: (any ParallelOutputPumped)? }
    private var queue: [Waiting] = []
    private var timer: Timer?

    func enqueue(_ view: any ParallelOutputPumped) {
        guard !queue.contains(where: { $0.view === view }) else { return }
        queue.append(Waiting(view: view))
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
            MainActor.assumeIsolated { ParallelOutputPump.shared.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func tick() {
        let start = CACurrentMediaTime()
        // 每个窗格一帧至多轮到一次；没轮到的留在队头，下一帧先来。
        for _ in 0..<queue.count {
            let next = queue.removeFirst()
            if let view = next.view, view.pump(at: start) { queue.append(next) }
            if CACurrentMediaTime() - start > Self.budget { break }
        }
        if queue.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }
}
