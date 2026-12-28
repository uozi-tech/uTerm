import AppKit
import SwiftUI
import UDesignKit

/// 命令面板：搜索框、按类分组的结果、键位提示。没打字时只有搜索框，打了字结果区跟着内容长高，最高 380，再多就滚。
///
/// 高亮只跟键盘走，鼠标经过不改；↑↓ 只滚到目标刚好完整可见。
final class CommandPaletteCard: SettingsSectionView, NSTextFieldDelegate {
    enum Row {
        case header(String)
        case item(CommandPaletteItem)
    }

    static let maxResultsHeight: CGFloat = 380
    private let model: CommandPaletteModel
    let field = NSTextField()
    private let results: VariedListTable<Row, CommandPaletteCell>
    private let empty = SlotView()
    private let resultsHeight: NSLayoutConstraint
    private var rows: [Row] = []

    init(model: CommandPaletteModel) {
        self.model = model
        results = VariedListTable(insets: NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6), height: Self.height, make: { CommandPaletteCell() }, configure: { cell, row in
            cell.show(row, query: model.query, isSelected: { if case .item(let item) = row { item.id == model.selectedItemID } else { false } }()) { model.execute(itemID: $0) }
        })
        let area = NSView()
        resultsHeight = area.heightAnchor.constraint(equalToConstant: 0)
        super.init()

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 15)
        field.textColor = UDNSColor.text
        field.placeholderString = String(localized: "搜索主机、文件、命令…")
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.setContentHuggingPriority(.init(1), for: .horizontal)
        field.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        field.setAccessibilityRole(.textField)
        field.setAccessibilitySubrole(.searchField)
        field.setAccessibilityLabel(String(localized: "搜索主机、文件、命令"))
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let search = NSView().pinned(height: 48)
        search.fill(with: UDDialogStack.row([UDSymbolView("magnifyingglass", size: 13, color: UDNSColor.text3), field, spinner, UDBadgeView(key: "⌘K")], spacing: 10),
                    insets: NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16))

        area.fill(with: results)
        area.fill(with: empty)
        results.setAccessibilityLabel(String(localized: "搜索结果"))
        resultsHeight.priority = .init(900)
        resultsHeight.isActive = true
        let resultsLine = FillView.hairline()

        func hint(_ keys: [String], _ text: String) -> NSView {
            UDDialogStack.row(keys.map { UDBadgeView(key: $0) } + [UDLabel(text, style: .label, color: UDNSColor.text3, lines: 1)], spacing: 5)
        }
        let footer = NSView().pinned(height: 34)
        footer.fill(with: UDDialogStack.row([hint(["↑", "↓"], String(localized: "移动")), hint(["↵"], String(localized: "选择")), UDDialogStack.spacer(), hint(["esc"], String(localized: "取消"))], spacing: 12),
                    insets: NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 14))
        fill(with: FloatingCard(UDDialogStack.group([search, resultsLine, area, FillView.hairline(), footer], spacing: 0), radius: 14, insets: NSEdgeInsetsZero))

        observe { [weak self, model] in
            guard let self else { return }
            let query = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
            if field.stringValue != model.query { field.stringValue = model.query }
            rows = model.sections.flatMap { [.header($0.label)] + $0.items.map(Row.item) }
            results.isHidden = rows.isEmpty
            results.show(rows)
            empty.show(rows.isEmpty && !query.isEmpty ? CommandPaletteEmpty(query: query) : nil)
            area.isHidden = query.isEmpty
            resultsLine.isHidden = query.isEmpty
            resultsHeight.constant = min(Self.maxResultsHeight, rows.isEmpty ? 120 : rows.reduce(12) { $0 + Self.height($1) })
        }
        observe({ model.isSearching }, apply: { $0 ? spinner.startAnimation(nil) : spinner.stopAnimation(nil) })
    }

    private static func height(_ row: Row) -> CGFloat {
        switch row {
        case .header: 28
        case .item(let item): item.detail.isEmpty ? 38 : 50
        }
    }

    // MARK: - 键盘

    func controlTextDidChange(_ notification: Notification) {
        model.setQuery(field.stringValue)
        results.scrollTo(row: 0)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(moveUp(_:)): move(by: -1)
        case #selector(moveDown(_:)): move(by: 1)
        case #selector(insertNewline(_:)): model.executeSelected()
        case #selector(cancelOperation(_:)): model.close()
        default: return false
        }
        return true
    }

    private func move(by delta: Int) {
        model.moveSelection(by: delta)
        results.refresh()
        guard let id = model.selectedItemID, let row = rows.firstIndex(where: { if case .item(let item) = $0 { item.id == id } else { false } }) else { return }
        // 选到第一项时把组名也露出来。
        if row == 1 { results.scrollTo(row: 0) }
        results.scrollTo(row: row)
    }
}

/// 一行：组名，或一条结果（类型图标、名字、说明、右侧提示）。
final class CommandPaletteCell: NSView {
    private let header = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private let row = CommandPaletteRow()

    init() {
        super.init(frame: .zero)
        fill(with: header, insets: NSEdgeInsets(top: 8, left: 12, bottom: 4, right: 12))
        fill(with: row)
        header.markAsHeading()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ content: CommandPaletteCard.Row, query: String, isSelected: Bool, onExecute: @escaping (String) -> Void) {
        switch content {
        case .header(let title):
            header.text = title
            header.isHidden = false
            row.isHidden = true
        case .item(let item):
            header.isHidden = true
            row.isHidden = false
            row.show(item, query: query, isSelected: isSelected)
            row.onPress = { onExecute(item.id) }
        }
    }
}

final class CommandPaletteRow: HoverRow {
    private let icon = SlotView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let hint = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private var kind: CommandPaletteKind?

    init() {
        super.init("")
        refusesFirstResponder = true   // 焦点一直留在搜索框
        for label in [name, detail] {
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        }
        hint.setContentHuggingPriority(.required, for: .horizontal)
        fill(with: UDDialogStack.row([icon, UDDialogStack.group([name, detail], spacing: 2), hint], spacing: 12), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        icon.setHuggingPriority(.required, for: .horizontal)
    }

    func show(_ item: CommandPaletteItem, query: String, isSelected: Bool) {
        self.isSelected = isSelected
        if kind != item.kind {
            kind = item.kind
            icon.show(SymbolTile(item.kind.symbol, side: 26, tint: item.kind == .host ? UDNSColor.accentInk : UDNSColor.text2))
        }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let ink = UDNSColor.accentInk, fill = NSColor(UD.accentSoft)
        name.attributedStringValue = .highlighting(item.title, query, UDTextStyle(size: 13, line: 18, weight: .medium), UDNSColor.text, .byTruncatingTail, ink: ink, fill: fill)
        detail.attributedStringValue = .highlighting(item.detail, query, UDTextStyle(size: 12, line: 16, isMonospaced: item.kind == .host || item.kind == .file), UDNSColor.text3, .byTruncatingMiddle, ink: ink, fill: fill)
        detail.isHidden = item.detail.isEmpty
        hint.text = item.hint
        setAccessibilityLabel([item.title, item.detail, item.hint].filter { !$0.isEmpty }.joined(separator: String(localized: "，", comment: "读屏文字里各段之间的分隔符")))
    }
}

private final class CommandPaletteEmpty: NSView {
    init(query: String) {
        super.init(frame: .zero)
        let title = UDLabel(String(localized: "没有匹配「\(query)」的结果"), style: .body, color: UDNSColor.text2, lines: 2, yieldsWidth: true)
        let example = UDLabel(String(localized: "试试 host、md、导入"), style: .label, color: UDNSColor.text3, lines: 1)
        for label in [title, example] { label.alignment = .center }
        let stack = UDDialogStack.group([title, example], spacing: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
