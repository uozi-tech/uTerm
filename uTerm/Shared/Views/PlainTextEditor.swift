import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// 多行纯文本编辑框：`NSTextView` / `UITextView`，字从左右各 5pt、上边 0 起，与 `TextEditor` 同位置，直接替换。
///
/// 不用 `TextEditor` 和 `TextField(axis: .vertical)`：每按一键它们都把全文在绑定与文本存储之间来回对一遍、量一遍，
/// 贴进 100 KB 的脚本后一键就是几十到上百毫秒（数字见 `docs/scroll-perf-findings.md`）。
/// uAppKit 的 `UDPlainTextEditor` 是同一个做法，但没有公开、也没有 iOS 版。
struct PlainTextEditor {
    @Binding var text: String
    var font: MarkdownPlatformFont
    var textColor: Color
    /// 随内容长高：最少、最多几行，再多就在框里滚。nil = 给多高占多高。
    var lines: ClosedRange<Int>?
    /// 高度自己定（随内容长高，或外面没给高度）时至少这么高。别在外面用 `.frame(minHeight:)` 垫：编辑框自己不够高，会被摆在正中间，空白处也点不进去。
    var minHeight: CGFloat = 0
    /// 文字上下各留多少，随内容滚。
    var verticalInset: CGFloat = 0
    /// 回车不换行（⌥回车换行），与 `TextField(axis: .vertical)` 一样。只管 macOS。
    var ignoresReturn = false
    #if canImport(UIKit)
    /// 键盘焦点。`@FocusState` 管不到 `UIViewRepresentable` 里的文本视图，用普通的绑定。
    var isFocused: Binding<Bool>?
    /// 外接键盘：不带 ⇧ / ⌥ 的回车做什么；nil = 照常换行。软键盘的回车总是换行。
    var onHardwareReturn: (() -> Void)?
    /// 外接键盘：esc 做什么；nil = 不接。
    var onEscape: (() -> Void)?
    #endif
    /// 读屏念的名字。直接设在文本视图上：挂 SwiftUI 的 `.accessibilityLabel` 会落到外面的滚动视图。
    var accessibilityName: String?

    @MainActor
    final class Coordinator: NSObject {
        var parent: PlainTextEditor
        /// 文本视图与绑定最后一次对齐时的文字。绑定与它不同才是外面改的，才写回文本视图。
        fileprivate var synced = ""
        fileprivate var styled: (font: MarkdownPlatformFont, color: Color)?

        init(_ parent: PlainTextEditor) { self.parent = parent }

        fileprivate func publish(_ text: String) {
            // 文本视图给的是桥接的 `NSString`，逐字符读要一次次过桥：转成原生的，下游（判空、修剪、比较）才快。
            var text = text
            text.makeContiguousUTF8()
            synced = text
            parent.text = text
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    private func size(for proposal: ProposedViewSize) -> CGSize {
        let width = min(max(proposal.width ?? 200, 0), 10_000)
        guard let lines else {
            let height = proposal.height ?? max(TextHeadMeasure.lineHeight(font).rounded(.up) + verticalInset * 2, minHeight)
            return CGSize(width: width, height: min(max(height, 0), 10_000))
        }
        let line = TextHeadMeasure.lineHeight(font)
        let height = TextHeadMeasure.height(of: text, font: font, width: width - 10, cap: line * CGFloat(lines.upperBound))
        let content = max(height, line * CGFloat(lines.lowerBound)).rounded(.up)
        return CGSize(width: width, height: max(content + verticalInset * 2, minHeight))
    }
}

/// 限高文本的量高：只排够填满上限的开头几行，与全文长度无关。
@MainActor
enum TextHeadMeasure {
    private static let content = NSTextContentStorage()
    private static let container: NSTextContainer = {
        let container = NSTextContainer(size: .zero)
        container.lineFragmentPadding = 0
        return container
    }()
    private static let layout: NSTextLayoutManager = {
        let layout = NSTextLayoutManager()
        layout.textContainer = container
        content.addTextLayoutManager(layout)
        return layout
    }()

    /// 一行的高度，与 SwiftUI `Text` 同值：macOS 上下两截各自取整再相加，iOS 就是字体自己的。
    nonisolated static func lineHeight(_ font: MarkdownPlatformFont) -> CGFloat {
        #if canImport(UIKit)
        font.lineHeight
        #else
        font.ascender.rounded() + (-font.descender).rounded(.up) + font.leading.rounded(.up)
        #endif
    }

    static func height(of text: String, font: MarkdownPlatformFont, width: CGFloat, cap: CGFloat) -> CGFloat {
        let line = lineHeight(font)
        guard !text.isEmpty, cap > line else { return line }
        let width = max(width, 1)
        let lines = Int((cap / line).rounded(.up)) + 1
        // 每个字符按至少 1pt 宽估：再窄的字也填得满这么多行。
        let head = head(of: text, maxLines: lines, maxUnits: lines * Int(min(width, 10_000).rounded(.up)))
        guard !head.isTruncated else { return cap }
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = line
        layout.textContainer?.size = CGSize(width: width, height: 0)
        content.attributedString = NSAttributedString(string: head.text, attributes: [.font: font, .paragraphStyle: style])
        defer { content.attributedString = nil }
        var height: CGFloat = 0
        layout.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout, .ensuresExtraLineFragment]) { fragment in
            height = fragment.layoutFragmentFrame.maxY
            return height < cap
        }
        return min(max(ceil(height), line), cap)
    }

    /// 开头最多这么多行、这么多个 UTF-16 单元；后面还有没有。只走到界限为止，不数全文。
    nonisolated static func head(of text: String, maxLines: Int, maxUnits: Int) -> (text: String, isTruncated: Bool) {
        let scalars = text.unicodeScalars
        var lines = 0
        var units = 0
        var index = scalars.startIndex
        while index < scalars.endIndex {
            guard lines < maxLines, units < maxUnits else { return (String(scalars[..<index]), true) }
            if scalars[index] == "\n" { lines += 1 }
            units += UTF16.width(scalars[index])
            index = scalars.index(after: index)
        }
        return (text, false)
    }
}

#if canImport(AppKit)
extension PlainTextEditor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PlainTextScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let editor = NSTextView(usingTextLayoutManager: true)
        editor.isRichText = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.focusRingType = .none
        editor.textContainerInset = NSSize(width: 0, height: verticalInset)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.delegate = context.coordinator
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        coordinator.parent = self
        if coordinator.styled?.font != font || coordinator.styled?.color != textColor {
            coordinator.styled = (font, textColor)
            editor.font = font
            editor.textColor = NSColor(textColor)
            editor.insertionPointColor = .controlAccentColor
        }
        if editor.isEditable != context.environment.isEnabled { editor.isEditable = context.environment.isEnabled }
        if editor.accessibilityLabel() != accessibilityName { editor.setAccessibilityLabel(accessibilityName) }
        // 正在用输入法选字时不从外面改：会把没上屏的拼音冲掉。清空除外：那是发出去了。
        guard text != coordinator.synced, text.isEmpty || !editor.hasMarkedText() else { return }
        coordinator.synced = text
        let caretWasAtEnd = NSMaxRange(editor.selectedRange()) >= (editor.string as NSString).length
        let caret = editor.selectedRange().location
        editor.string = text
        // 撤销栈里记的是旧文字的范围，留着会撤出错位的内容。
        editor.undoManager?.removeAllActions(withTarget: editor.textStorage as Any)
        let end = (text as NSString).length
        editor.setSelectedRange(NSRange(location: caretWasAtEnd ? end : min(caret, end), length: 0))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        size(for: proposal)
    }
}

/// 内容放得下时把滚轮交给外层：编辑框放在能滚的表单里，指针停在它上面表单也得滚得动。
private final class PlainTextScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if let documentView, documentView.frame.height > contentView.bounds.height + 1 {
            super.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

extension PlainTextEditor.Coordinator: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) {
        guard let editor = notification.object as? NSTextView else { return }
        publish(editor.string)
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        parent.ignoresReturn && selector == #selector(NSResponder.insertNewline(_:))
    }
}
#elseif canImport(UIKit)
extension PlainTextEditor: UIViewRepresentable {
    func makeUIView(context: Context) -> PlainTextInputView {
        let editor = PlainTextInputView(usingTextLayoutManager: true)
        editor.backgroundColor = .clear
        editor.textContainerInset = UIEdgeInsets(top: verticalInset, left: 0, bottom: verticalInset, right: 0)
        editor.contentInsetAdjustmentBehavior = .never
        editor.tintColor = UIColor(M.accent)
        editor.delegate = context.coordinator
        return editor
    }

    func updateUIView(_ editor: PlainTextInputView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        editor.onHardwareReturn = onHardwareReturn
        editor.onEscape = onEscape
        if coordinator.styled?.font != font || coordinator.styled?.color != textColor {
            coordinator.styled = (font, textColor)
            editor.font = font
            editor.textColor = UIColor(textColor)
        }
        let correction: UITextAutocorrectionType = context.environment.autocorrectionDisabled ? .no : .default
        if editor.autocorrectionType != correction {
            editor.autocorrectionType = correction
            // 不要纠错的都是私钥、命令：直引号、双连字符也得原样。
            editor.smartQuotesType = correction == .no ? .no : .default
            editor.smartDashesType = correction == .no ? .no : .default
            editor.autocapitalizationType = correction == .no ? .none : .sentences
        }
        if editor.isEditable != context.environment.isEnabled { editor.isEditable = context.environment.isEnabled }
        if editor.accessibilityLabel != accessibilityName { editor.accessibilityLabel = accessibilityName }
        syncFocus(editor)
        // 正在用输入法选字时不从外面改：会把没上屏的拼音冲掉。清空除外：那是发出去了。
        guard text != coordinator.synced, text.isEmpty || editor.markedTextRange == nil else { return }
        coordinator.synced = text
        let caretWasAtEnd = NSMaxRange(editor.selectedRange) >= editor.textStorage.length
        let caret = editor.selectedRange.location
        editor.text = text
        let end = editor.textStorage.length
        editor.selectedRange = NSRange(location: caretWasAtEnd ? end : min(caret, end), length: 0)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PlainTextInputView, context: Context) -> CGSize? {
        size(for: proposal)
    }

    /// 绑定改了焦点才动文本视图。放到下一轮主循环：键盘一动就同步发通知，听的人会在这次视图更新里改状态。
    private func syncFocus(_ editor: PlainTextInputView) {
        guard let isFocused, isFocused.wrappedValue != editor.isFirstResponder else { return }
        Task { @MainActor [weak editor] in
            guard let editor, editor.window != nil, isFocused.wrappedValue != editor.isFirstResponder else { return }
            _ = isFocused.wrappedValue ? editor.becomeFirstResponder() : editor.resignFirstResponder()
        }
    }
}

extension PlainTextEditor.Coordinator: UITextViewDelegate {
    func textViewDidChange(_ editor: UITextView) { publish(editor.text) }
    func textViewDidBeginEditing(_ editor: UITextView) { focus(true) }
    func textViewDidEndEditing(_ editor: UITextView) { focus(false) }

    private func focus(_ focused: Bool) {
        guard let binding = parent.isFocused, binding.wrappedValue != focused else { return }
        binding.wrappedValue = focused
    }
}

/// 外接键盘的回车与 esc 走 `keyCommands`：优先于系统的「插入换行」，又不影响软键盘的回车。
final class PlainTextInputView: UITextView {
    fileprivate var onHardwareReturn: (() -> Void)?
    fileprivate var onEscape: (() -> Void)?

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        // 输入法正在选字：回车是上屏，esc 是取消选字。
        guard markedTextRange == nil else { return commands }
        if onHardwareReturn != nil {
            commands += [[], .command, .control].map { command("\r", $0, #selector(hardwareReturn)) }
        }
        if onEscape != nil { commands.append(command(UIKeyCommand.inputEscape, [], #selector(escape))) }
        return commands
    }

    private func command(_ input: String, _ modifiers: UIKeyModifierFlags, _ action: Selector) -> UIKeyCommand {
        let command = UIKeyCommand(input: input, modifierFlags: modifiers, action: action)
        command.wantsPriorityOverSystemBehavior = true
        return command
    }

    @objc private func hardwareReturn() { onHardwareReturn?() }
    @objc private func escape() { onEscape?() }
}
#endif
