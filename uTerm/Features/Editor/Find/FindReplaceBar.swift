import AppKit
import SwiftUI
import UDesignKit

/// 浮在编辑器右上角的查找与替换。
struct FindReplaceBar: View {
    let controller: FindReplaceController
    let onClose: () -> Void

    var body: some View { AppKitInlineHost { FindBar(controller: controller, onClose: onClose) }.id(ObjectIdentifier(controller)) }
}

private final class FindBar: SettingsSectionView {
    init(controller: FindReplaceController, onClose: @escaping () -> Void) {
        super.init()
        func button(_ symbol: String, _ help: String, _ run: @escaping () -> Void) -> UDIconButtonView {
            let button = UDIconButtonView(systemImage: symbol, side: 24, accessibilityName: help, onPress: run)
            button.toolTip = help
            return button
        }
        let query = UDTextFieldView(placeholder: String(localized: "查找"), text: controller.query, monospaced: true) { controller.query = $0 }
        query.onSubmit = { controller.next() }
        let replacement = UDTextFieldView(placeholder: String(localized: "替换"), text: controller.replacement, monospaced: true) { controller.replacement = $0 }
        let count = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
        count.alignment = .right
        count.widthAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
        func option(_ mark: String, _ name: String, _ path: WritableKeyPath<Flags, Bool>) -> NSView {
            let chip = OptionChip(mark, name) {
                var flags = Flags(controller.options)
                flags[keyPath: path].toggle()
                controller.options = flags.options
            }
            observe { chip.isSelected = Flags(controller.options)[keyPath: path] }
            return chip
        }
        let options = UDDialogStack.row([option("Aa", String(localized: "区分大小写"), \.caseSensitive), option(".*", String(localized: "正则表达式"), \.regex),
                                         option("W", String(localized: "全词匹配"), \.wholeWord)], spacing: 2)
        let disclosure = button("chevron.forward", String(localized: "显示替换")) { controller.isReplaceShown.toggle() }
        let close = button("xmark", String(localized: "关闭"), onClose)
        close.toolTip = String(localized: "关闭（esc）")
        close.keyEquivalent = "\u{1b}"
        let replaceAll = button("text.badge.checkmark", String(localized: "全部替换")) { controller.replaceAll() }
        replaceAll.toolTip = String(localized: "全部替换（⌘↩）")
        let replaceRow = UDDialogStack.row([NSView().pinned(width: 24), replacement, button("arrow.turn.up.left", String(localized: "替换")) { controller.replaceCurrent() }, replaceAll], spacing: 6)
        observe {
            let shown = controller.isReplaceShown
            replaceRow.isHidden = !shown
            disclosure.systemImage = shown ? "chevron.down" : "chevron.forward"
            disclosure.accessibilityName = shown ? String(localized: "隐藏替换") : String(localized: "显示替换")
            disclosure.toolTip = disclosure.accessibilityName
            count.text = controller.matches.isEmpty ? String(localized: "无结果") : "\(controller.activeIndex + 1) / \(controller.matches.count)"
            query.errorMessage = nil
            query.toolTip = controller.errorMessage
            count.color = controller.errorMessage == nil ? UDNSColor.text3 : UDNSColor.danger
            if query.text != controller.query { query.text = controller.query }
        }
        let rows = UDDialogStack.group([UDDialogStack.row([disclosure, query, options, count, close], spacing: 6), replaceRow], spacing: 6)
        fill(with: FloatingCard(rows, radius: 8, insets: NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)).pinned(width: 380),
             insets: NSEdgeInsets(top: 2, left: 14, bottom: 16, right: 2))
    }

    private struct Flags {
        var caseSensitive, regex, wholeWord: Bool

        init(_ options: FindMatcher.Options) {
            caseSensitive = options.caseSensitive
            regex = options.regex
            wholeWord = options.wholeWord
        }

        var options: FindMatcher.Options { .init(caseSensitive: caseSensitive, regex: regex, wholeWord: wholeWord) }
    }

    /// 按钮上是符号，不翻译；名字给读屏和悬停提示。
    private final class OptionChip: HoverRow {
        private let label: UDLabel

        init(_ mark: String, _ name: String, onPress: @escaping () -> Void) {
            label = UDLabel(mark, style: UDTextStyle(size: 11, line: 15, weight: .medium), color: UDNSColor.text3, lines: 1)
            super.init(name, onPress: onPress)
            toolTip = name
            radius = 4
            label.alignment = .center
            label.setAccessibilityElement(false)
            fill(with: label, insets: NSEdgeInsets(top: 4, left: 2, bottom: 4, right: 2))
            _ = pinned(width: 24)
        }

        override func stateChanged() {
            super.stateChanged()
            label.color = isSelected ? UDNSColor.accentInk : UDNSColor.text3
        }
    }
}
