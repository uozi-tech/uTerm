#if canImport(AppKit)
import AppKit
import SwiftUI
import UDesignKit

/// 弹窗里挑主机的列表：跳板机（单选）、快捷命令的目标主机（多选、可整组选）、新建转发选主机（点一台就走）共用。
///
/// 列的是全部主机，用 `NSTableView` 只建看得见的几行。原来三处都是 `VStack { ForEach(hosts) }`：弹窗一开就把
/// 每台的按钮全建出来，多选那处每勾一下还要全部重算（数字见 `docs/scroll-perf-findings.md`）。
struct HostPickerList: NSViewRepresentable {
    struct Host: Equatable {
        let id: UUID
        let name: String
        let endpoint: String
        /// 行尾的分组小标签；已经按组分区的列表不用。
        var groupTag: String?
    }

    enum Row: Equatable {
        /// 分组标题。`members` 非空时可以点它整组选 / 取消。
        case group(name: String, members: [UUID])
        case host(Host)
    }

    enum Kind: Equatable {
        /// 单选：选中行淡底加勾。
        case single
        /// 多选：行首复选框。
        case multiple
        /// 点一台就在它上面做事：行尾加号。
        case action
    }

    let rows: [Row]
    let kind: Kind
    var selected: Set<UUID> = []
    /// 内容不够高时贴内容，够高时封在这里、自己滚。
    let maxHeight: CGFloat
    let onPick: (UUID) -> Void
    var onToggleGroup: ([UUID]) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = HostPickerTableView()
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: HostPickerMetrics.gap(kind))
        table.selectionHighlightStyle = .none
        table.usesAutomaticRowHeights = false
        table.focusRingType = .none
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("host"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.onActivate = { [weak coordinator = context.coordinator] in coordinator?.activate(row: $0) }

        let scroll = HostPickerScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        let insets = HostPickerMetrics.insets(kind)
        scroll.contentInsets = insets
        scroll.scrollerInsets = NSEdgeInsets(top: -insets.top, left: 0, bottom: -insets.bottom, right: -insets.right)
        scroll.documentView = table
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(to: self)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let content = rows.reduce(0) { $0 + HostPickerMetrics.height(of: $1, kind: kind) + HostPickerMetrics.gap(kind) }
        let insets = HostPickerMetrics.insets(kind)
        return CGSize(width: min(max(proposal.width ?? 300, 0), 10_000),
                      height: min(content + insets.top + insets.bottom, maxHeight))
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var parent: HostPickerList
        weak var table: HostPickerTableView?

        init(_ parent: HostPickerList) { self.parent = parent }

        func update(to next: HostPickerList) {
            let old = parent
            parent = next
            guard let table else { return }
            if old.rows != next.rows || old.kind != next.kind || table.numberOfRows != next.rows.count {
                table.reloadData()
            } else if old.selected != next.selected {
                // 只有勾选变了：看得见的几行重画，滚动位置和键盘停的那一行不动。
                table.enumerateAvailableRowViews { rowView, row in
                    guard let cell = rowView.view(atColumn: 0) as? HostPickerCell else { return }
                    self.configure(cell, row: row)
                }
            }
        }

        func activate(row: Int) {
            guard parent.rows.indices.contains(row) else { return }
            switch parent.rows[row] {
            case .host(let host): parent.onPick(host.id)
            case .group(_, let members): if !members.isEmpty { parent.onToggleGroup(members) }
            }
        }

        private func configure(_ cell: HostPickerCell, row: Int) {
            cell.show(parent.rows[row], kind: parent.kind, selected: parent.selected)
            cell.onPress = { [weak self] in self?.activate(row: row) }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.rows.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            HostPickerMetrics.height(of: parent.rows[row], kind: parent.kind)
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { HostPickerRowView() }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("cell")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? HostPickerCell ?? HostPickerCell()
            cell.identifier = id
            configure(cell, row: row)
            return cell
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            guard parent.rows.indices.contains(row) else { return false }
            if case .group(_, let members) = parent.rows[row] { return !members.isEmpty }
            return true
        }
    }
}

extension HostPickerList.Row {
    /// 按分组分区：组标题后面跟这一组的主机，组与主机都按出现顺序。
    static func grouped(_ refs: [QuickCommandHostRef], selectsGroups: Bool) -> [HostPickerList.Row] {
        QuickCommandLogic.grouped(refs).flatMap { group in
            [.group(name: group.group, members: selectsGroups ? group.hosts.map(\.id) : [])]
                + group.hosts.map { .host(.init(id: $0.id, name: $0.name, endpoint: $0.endpoint)) }
        }
    }
}

private enum HostPickerMetrics {
    static func gap(_ kind: HostPickerList.Kind) -> CGFloat { kind == .multiple ? 0 : 2 }
    /// 分组和上一组之间多空的一截，算在标题行里（没有行距的那种才需要）。
    static func groupLead(_ kind: HostPickerList.Kind) -> CGFloat { kind == .multiple ? 2 : 0 }

    /// 四边各留 4。行距有一半在第一行上面、一半在最后一行下面，标题行自带的那一截也在上面，都从留白里扣掉。
    static func insets(_ kind: HostPickerList.Kind) -> NSEdgeInsets {
        NSEdgeInsets(top: 4 - gap(kind) / 2 - groupLead(kind), left: 4, bottom: 4 - gap(kind) / 2, right: 4)
    }

    static func height(of row: HostPickerList.Row, kind: HostPickerList.Kind) -> CGFloat {
        switch row {
        case .host: kind == .single ? 46 : 44
        case .group: (kind == .multiple ? 28 : 23) + groupLead(kind)
        }
    }
}

/// 刚出现时停在最顶上、留白露出来：`NSScrollView` 自己从内容的 0 开始，第一行会贴着上边。
private final class HostPickerScrollView: NSScrollView {
    private var isPlaced = false

    override func layout() {
        super.layout()
        guard !isPlaced, contentSize.height > 0 else { return }
        isPlaced = true
        contentView.scroll(to: NSPoint(x: -contentInsets.left, y: -contentInsets.top))
        reflectScrolledClipView(contentView)
    }
}

/// 点一行就触发；键盘 ↑↓ 移动、空格 / 回车触发。表格自己的「选中行」只用来记键盘停在哪一行。
final class HostPickerTableView: NSTableView {
    var onActivate: ((Int) -> Void)?

    /// 视口变高时按行高重新定高：文档视图默认跟着视口等量加高，滚到底会露出一截空白。
    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        tile()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let pressed = row(at: convert(event.locationInWindow, from: nil))
        guard pressed >= 0, let window else { return }
        // 按下、抬起在同一行才算点；中间拖开不算。不进表格自己的选择循环，免得点一下就画出键盘那一行。
        window.trackEvents(matching: [.leftMouseUp, .leftMouseDragged], timeout: .infinity, mode: .eventTracking) { event, stop in
            guard let event, event.type == .leftMouseUp else { return }
            stop.pointee = true
            if row(at: convert(event.locationInWindow, from: nil)) == pressed { onActivate?(pressed) }
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case " ", "\r", "\u{3}":
            if selectedRow >= 0 { onActivate?(selectedRow) }
        default:
            super.keyDown(with: event)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted, selectedRow < 0, numberOfRows > 0 {
            let first = (0..<numberOfRows).first { delegate?.tableView?(self, shouldSelectRow: $0) ?? true }
            if let first { selectRowIndexes([first], byExtendingSelection: false) }
        }
        enumerateAvailableRowViews { rowView, _ in rowView.needsDisplay = true }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        enumerateAvailableRowViews { rowView, _ in rowView.needsDisplay = true }
        return super.resignFirstResponder()
    }
}

/// 键盘停在这一行、且列表有焦点时画一圈描边。
private final class HostPickerRowView: NSTableRowView {
    override var isSelected: Bool { didSet { needsDisplay = true } }
    override var isEmphasized: Bool { didSet { needsDisplay = true } }

    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawBackground(in dirtyRect: NSRect) {
        guard isSelected, isEmphasized else { return }
        NSColor(UD.accentLine).setStroke()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        path.stroke()
    }
}

/// 一行整个自绘：名称、端点、复选框 / 勾 / 加号。
final class HostPickerCell: NSView {
    private var row: HostPickerList.Row?
    private var kind = HostPickerList.Kind.single
    private var selected: Set<UUID> = []
    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }

    func show(_ row: HostPickerList.Row, kind: HostPickerList.Kind, selected: Set<UUID>) {
        self.row = row
        self.kind = kind
        self.selected = selected
        needsDisplay = true
    }

    private var isOn: Bool {
        switch row {
        case .host(let host): selected.contains(host.id)
        case .group(_, let members): !members.isEmpty && members.allSatisfy(selected.contains)
        case nil: false
        }
    }

    // MARK: 画

    private static let nameFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    private static let endpointFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let groupFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    private static let countFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
    private static let smallFont = NSFont.systemFont(ofSize: 10.5)
    private static let tagFont = NSFont.systemFont(ofSize: 10)

    override func draw(_ dirtyRect: NSRect) {
        switch row {
        case .host(let host): drawHost(host)
        case .group(let name, let members): drawGroup(name, members: members)
        case nil: break
        }
    }

    private func drawHost(_ host: HostPickerList.Host) {
        var pen = Pen(bounds: bounds, isRightToLeft: userInterfaceLayoutDirection == .rightToLeft)
        if isOn, kind != .action {
            NSColor(UD.accentSoft).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        pen.leading = kind == .multiple ? 14 : 10
        pen.trailing = 10
        if kind == .multiple {
            drawCheckbox(in: pen.takeLeading(16, height: 16), symbol: isOn ? ("checkmark", 8) : nil)
        } else {
            NSColor(UD.accentInk).setFill()
            NSBezierPath(ovalIn: pen.takeLeading(6, height: 6)).fill()
        }
        pen.leading += 10
        switch kind {
        case .single:
            if isOn {
                Self.drawSymbol("checkmark", size: 11, weight: .semibold, color: UD.accentInk, in: pen.takeTrailing(11, height: 11))
                pen.trailing += 10
            }
        case .action:
            Self.drawSymbol("plus.circle.fill", size: 12.5, weight: .regular, color: UD.text4, in: pen.takeTrailing(15, height: 15))
            pen.trailing += 10
        case .multiple: break
        }
        if let tag = host.groupTag {
            let width = ceil((tag as NSString).size(withAttributes: [.font: Self.tagFont]).width) + 12
            let chip = pen.takeTrailing(min(width, 110), height: 15)
            NSColor(UD.fillFaint).setFill()
            NSBezierPath(roundedRect: chip, xRadius: 3, yRadius: 3).fill()
            Self.drawText(tag, font: Self.tagFont, color: UD.text4, in: chip.insetBy(dx: 6, dy: 1), align: .center)
            pen.trailing += 10
        }
        // 字和右边的东西之间至少再留 10。
        pen.trailing += 10
        // 两行字作为一块居中：名称 15、间隔 1、端点 14。
        let top = (bounds.height - 30) / 2
        let align: NSTextAlignment = pen.isRightToLeft ? .right : .left
        Self.drawText(host.name, font: Self.nameFont, color: UD.text, in: pen.rest(y: top, height: 15), align: align)
        Self.drawText(host.endpoint, font: Self.endpointFont, color: UD.text4, in: pen.rest(y: top + 16, height: 14),
                      align: align, truncation: kind == .single ? .byTruncatingTail : .byTruncatingMiddle)
    }

    private func drawGroup(_ name: String, members: [UUID]) {
        var pen = Pen(bounds: bounds, isRightToLeft: userInterfaceLayoutDirection == .rightToLeft)
        let align: NSTextAlignment = pen.isRightToLeft ? .right : .left
        pen.leading = 8
        pen.trailing = 8
        guard kind == .multiple else {
            Self.drawText(name.uppercased(), font: Self.groupFont, color: UD.text3,
                          in: pen.rest(y: bounds.height - 15, height: 13), align: align, kern: 0.5)
            return
        }
        pen.top = HostPickerMetrics.groupLead(kind)
        let picked = members.reduce(0) { $0 + (selected.contains($1) ? 1 : 0) }
        let all = picked == members.count
        drawCheckbox(in: pen.takeLeading(16, height: 16), symbol: all ? ("checkmark", 8) : (picked > 0 ? ("minus", 9) : nil))
        pen.leading += 9
        let action = all ? String(localized: "取消整组") : String(localized: "选择整组")
        let actionWidth = ceil((action as NSString).size(withAttributes: [.font: Self.smallFont]).width) + 1
        Self.drawText(action, font: Self.smallFont, color: picked > 0 ? UD.accentInk : UD.text4,
                      in: pen.takeTrailing(actionWidth, height: 13), align: .center)
        pen.trailing += 9
        let count = "\(picked)/\(members.count)"
        let countWidth = ceil((count as NSString).size(withAttributes: [.font: Self.countFont]).width) + 1
        let title = name.uppercased()
        let titleWidth = ceil((title as NSString).size(withAttributes: [.font: Self.groupFont, .kern: 0.5]).width)
        let titleRect = pen.takeLeading(min(titleWidth, pen.room - countWidth - 9), height: 13)
        Self.drawText(title, font: Self.groupFont, color: UD.text3, in: titleRect, align: align, kern: 0.5)
        pen.leading += 9
        Self.drawText(count, font: Self.countFont, color: UD.text4, in: pen.takeLeading(countWidth, height: 13), align: align)
    }

    private func drawCheckbox(in rect: NSRect, symbol: (name: String, size: CGFloat)?) {
        (symbol == nil ? NSColor(UD.fillMed) : NSColor(UD.accent)).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        if let symbol { Self.drawSymbol(symbol.name, size: symbol.size, weight: .bold, color: .white, in: rect) }
    }

    private static func drawText(_ text: String, font: NSFont, color: Color, in rect: NSRect, align: NSTextAlignment,
                                 truncation: NSLineBreakMode = .byTruncatingTail, kern: CGFloat = 0) {
        guard rect.width > 0 else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = align
        style.lineBreakMode = truncation
        (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [.font: font, .foregroundColor: NSColor(color), .paragraphStyle: style, .kern: kern])
    }

    private static func drawSymbol(_ name: String, size: CGFloat, weight: NSFont.Weight, color: Color, in rect: NSRect) {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight)) else { return }
        // 整个符号染一种颜色、镂空处照样透明（`paletteColors` 会把 `plus.circle.fill` 里的加号也填上）。
        let ink = NSColor(color)
        let image = NSImage(size: symbol.size, flipped: false) { frame in
            symbol.draw(in: frame)
            ink.setFill()
            frame.fill(using: .sourceIn)
            return true
        }
        image.draw(in: NSRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2,
                              width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// 从两头往中间排一行；从右到左的界面语言下整行镜像。
    private struct Pen {
        let bounds: NSRect
        let isRightToLeft: Bool
        var leading: CGFloat = 0
        var trailing: CGFloat = 0
        /// 顶上让出多少，剩下的高度里居中。
        var top: CGFloat = 0

        var room: CGFloat { max(0, bounds.width - leading - trailing) }

        mutating func takeLeading(_ width: CGFloat, height: CGFloat) -> NSRect {
            defer { leading += width }
            return place(x: leading, y: top + (bounds.height - top - height) / 2, width: width, height: height)
        }

        mutating func takeTrailing(_ width: CGFloat, height: CGFloat) -> NSRect {
            trailing += width
            return place(x: bounds.width - trailing, y: top + (bounds.height - top - height) / 2, width: width, height: height)
        }

        func rest(y: CGFloat, height: CGFloat) -> NSRect { place(x: leading, y: y, width: room, height: height) }

        private func place(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> NSRect {
            NSRect(x: isRightToLeft ? bounds.width - x - width : x, y: y, width: max(0, width), height: height)
        }
    }

    // MARK: 读屏

    override func isAccessibilityElement() -> Bool { row != nil }

    override func accessibilityRole() -> NSAccessibility.Role? {
        if case .group = row, kind != .multiple { return .staticText }
        return .button
    }

    override func accessibilityLabel() -> String? {
        switch row {
        case .host(let host): [host.name, host.endpoint, host.groupTag].compactMap { $0 }
            .joined(separator: String(localized: "，", comment: "无障碍标签里主机别名与标记之间的分隔符"))
        case .group(let name, let members):
            kind == .multiple
                ? "\(name) \(members.count(where: selected.contains))/\(members.count) \(isOn ? String(localized: "取消整组") : String(localized: "选择整组"))"
                : name
        case nil: nil
        }
    }

    override func isAccessibilitySelected() -> Bool { kind != .action && isOn }

    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }
}
#endif
