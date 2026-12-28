import AppKit
import UDesignKit

/// 终端的查找栏（Mac）：浮在终端右上角，不占窗格高度（高度一变就是一次 SIGWINCH，全屏程序会整屏重画）。
/// 状态与引擎之间的往来在两端共用的 `TerminalSearch`；高亮由 surface 自己画。
///
/// 键位：↩ / ⌘G 往上找（更早的输出），⇧↩ / ⇧⌘G 往下找，⌘F 选中查找框里的字，esc 关掉并把键盘还给终端。
/// 终端有焦点时的 ⌘F / ⌘G / ⇧⌘G / ⌘E 由终端视图接（`GhosttySurfaceView.findCommand`）。
final class TerminalFindBar: SettingsSectionView, NSTextFieldDelegate {
    private let search: TerminalSearch
    /// 关掉之后把键盘焦点还给终端。
    private let onDismiss: () -> Void
    let field = NSTextField()

    init(search: TerminalSearch, onDismiss: @escaping () -> Void) {
        self.search = search
        self.onDismiss = onDismiss
        super.init()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.textColor = UDNSColor.text
        field.placeholderString = String(localized: "查找")
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.setAccessibilityLabel(String(localized: "查找"))
        let counter = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
        let row = UDDialogStack.row([
            UDSymbolView("magnifyingglass", size: 11, weight: .semibold, color: UDNSColor.text3), field.pinned(width: 180), counter,
            Self.button("chevron.up", String(localized: "往上找（↩ 或 ⌘G）")) { search.next() }, Self.button("chevron.down", String(localized: "往下找（⇧↩ 或 ⇧⌘G）")) { search.previous() },
            Self.button("xmark", String(localized: "关闭（esc）")) { [weak self] in self?.close() },
        ], spacing: 6)
        fill(with: FloatingCard(row, radius: 8, insets: NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 6)), insets: NSEdgeInsets(top: 6, left: 14, bottom: 8, right: 14))
        observe { [field] in
            if field.stringValue != search.query { field.stringValue = search.query }
            counter.isHidden = search.counterText == nil
            counter.text = search.counterText ?? ""
            counter.color = search.total == 0 ? UDNSColor.danger : UDNSColor.text3
        }
        observe({ search.focusRequest }, apply: { [weak self] _ in self?.focusField() })
    }

    /// 这个响应者（查找框的字段编辑器）里有没有还没上屏的输入法组字。
    static func isComposing(_ responder: NSResponder?) -> Bool { (responder as? NSTextInputClient)?.hasMarkedText() ?? false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusField()
    }

    private static func button(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> NSView {
        let button = UDIconButtonView(systemImage: symbol, side: 22, weight: .semibold, accessibilityName: help, onPress: action)
        button.toolTip = help
        return button
    }

    /// 再打开 / 再按 ⌘F 时整段选中，直接打字就是换关键词。
    private func focusField() {
        guard let window else { return }
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private func close() {
        search.dismiss()
        onDismiss()
    }

    /// 查找框有焦点时的 ⌘G / ⇧⌘G / ⌘F。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard field.currentEditor() != nil, window?.firstResponder === field.currentEditor() else { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
        case ("g", .command): search.next()
        case ("g", [.command, .shift]): search.previous()
        case ("f", .command): search.present()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    func controlTextDidChange(_ notification: Notification) { search.query = field.stringValue }

    /// 输入法还在组字（拼音没上屏）时 ↩ 归输入法，走不到这里。
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { search.previous() } else { search.next() }
        case #selector(NSResponder.cancelOperation(_:)): close()
        default: return false
        }
        return true
    }
}
