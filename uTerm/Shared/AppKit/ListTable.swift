import AppKit
import UDesignKit

/// 行数没有上限的列表：`NSTableView` 只建露出来的行，滚出去的拿来重用。行高固定；有几种高度的用 `VariedListTable`。
///
/// 选中、悬停、点按由单元格自己画、自己接（行里有按钮），表格只管排列与滚动。
class ListTable<Item, Cell: NSView>: NSScrollView, NSTableViewDataSource, NSTableViewDelegate, NSDraggingSource {
    fileprivate let table = NSTableView()
    private let make: () -> Cell
    private let configure: (Cell, Item) -> Void
    private(set) var items: [Item] = []

    /// - Parameter insets: 列表四周的留白，跟着一起滚。
    init(rowHeight: CGFloat, spacing: CGFloat = 0, insets: NSEdgeInsets = NSEdgeInsetsZero,
         make: @escaping () -> Cell, configure: @escaping (Cell, Item) -> Void) {
        self.make = make
        self.configure = configure
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.focusRingType = .none
        table.selectionHighlightStyle = .none
        table.intercellSpacing = NSSize(width: 0, height: spacing)
        table.rowHeight = rowHeight
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        documentView = table
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        automaticallyAdjustsContentInsets = false
        contentInsets = insets
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ items: [Item]) {
        let isSameCount = items.count == self.items.count && table.numberOfRows == items.count
        self.items = items
        // 行数没变就地换内容：按下选中时，正接着鼠标的那一行不能拆掉重建。
        isSameCount ? refresh() : table.reloadData()
    }

    /// 只有选中之类的外部状态变了：看得见的几行重新填一遍。
    func refresh() {
        table.enumerateAvailableRowViews { rowView, row in
            if self.items.indices.contains(row), let cell = rowView.view(atColumn: 0) as? Cell { self.configure(cell, self.items[row]) }
        }
    }

    /// 窗口里这一点落在第几行，不在行上是 -1。
    func row(atWindowPoint point: NSPoint) -> Int {
        let local = table.convert(point, from: nil)
        return table.visibleRect.contains(local) ? table.row(at: local) : -1
    }

    // MARK: - 拖行排序

    /// 设了就能拖：行里调 `beginReorder`，拖着经过别的行时立刻把它挪过去（参数：从第几行到第几行）。
    var onReorder: ((Int, Int) -> Void)? {
        didSet { if onReorder != nil { registerForDraggedTypes([Self.rowType]) } }
    }
    /// 哪些行能当落点；默认都行。
    var canReorderTo: (Int) -> Bool = { _ in true }
    private var draggingRow: Int?
    private static var rowType: NSPasteboard.PasteboardType { NSPasteboard.PasteboardType("com.uozi.uTerm.list-row") }

    /// - Parameter item: 还能拖到列表外面的，带上给那边认的载荷。
    func beginReorder(_ cell: NSView, event: NSEvent, item: NSPasteboardItem = NSPasteboardItem()) {
        let row = table.row(for: cell)
        guard onReorder != nil, row >= 0 else { return }
        draggingRow = row
        item.setString("", forType: Self.rowType)
        let dragged = NSDraggingItem(pasteboardWriter: item)
        dragged.setDraggingFrame(cell.convert(cell.bounds, to: self), contents: cell.dragImage())
        beginDraggingSession(with: [dragged], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { draggingRow = nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let row = table.row(at: table.convert(sender.draggingLocation, from: nil))
        guard draggingRow != nil, row < 0 || canReorderTo(row) else { return [] }
        dragged(overRow: row)
        return .move
    }

    private func dragged(overRow row: Int) {
        guard let from = draggingRow else { return }
        if row >= 0, row != from, canReorderTo(row) {
            draggingRow = row
            onReorder?(from, row)
        }
    }

    #if DEBUG
    var draggingRowForTests: Int? { get { draggingRow } set { draggingRow = newValue } }
    func dragForTests(overRow row: Int) { dragged(overRow: row) }
    #endif

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { draggingRow != nil }

    func scrollTo(row: Int) { if items.indices.contains(row) { table.scrollRowToVisible(row) } }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? Cell ?? make()
        cell.identifier = id
        configure(cell, items[row])
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
}

/// 几种固定高度的行混在一起（组头、带出错说明的行）。
final class VariedListTable<Item, Cell: NSView>: ListTable<Item, Cell> {
    private let height: (Item) -> CGFloat
    private var heights: [CGFloat] = []

    init(insets: NSEdgeInsets = NSEdgeInsetsZero, height: @escaping (Item) -> CGFloat, make: @escaping () -> Cell, configure: @escaping (Cell, Item) -> Void) {
        self.height = height
        super.init(rowHeight: 40, insets: insets, make: make, configure: configure)
    }

    override func show(_ items: [Item]) {
        let next = items.map(height)
        let changed = next.count == heights.count ? IndexSet(next.indices.filter { next[$0] != heights[$0] }) : []
        heights = next
        super.show(items)
        guard !changed.isEmpty else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            table.noteHeightOfRows(withIndexesChanged: changed)
        }
    }

    @objc func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { heights[row] }
}

extension NSView {
    func dragImage() -> NSImage {
        let image = NSImage(size: bounds.size)
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return image }
        cacheDisplay(in: bounds, to: rep)
        image.addRepresentation(rep)
        return image
    }
}

/// 圈着细边框的列表：行少时框跟着内容高，行多了撑到可用高度、在里面滚。
final class BoxedList: NSView {
    private let rowHeight: CGFloat
    private let padding: CGFloat
    private let height: NSLayoutConstraint

    init<Item, Cell: NSView>(_ table: ListTable<Item, Cell>, rowHeight: CGFloat, padding: CGFloat = 0, radius: CGFloat = 8) {
        self.rowHeight = rowHeight
        self.padding = padding
        let box = BorderedBox(table, insets: NSEdgeInsets(top: 1, left: 1, bottom: 1, right: 1), radius: radius)
        height = box.heightAnchor.constraint(equalToConstant: 0)
        height.priority = .init(240)
        super.init(frame: .zero)
        box.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: leadingAnchor), box.trailingAnchor.constraint(equalTo: trailingAnchor),
            box.topAnchor.constraint(equalTo: topAnchor), box.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor), height,
        ])
        setContentHuggingPriority(.init(1), for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func fit(rows: Int) { height.constant = CGFloat(rows) * rowHeight + padding * 2 + 2 }
}

/// 居中的空态：符号、标题、一两句说明，可带动作按钮。
final class EmptyStateView: NSView {
    init(symbol: String, title: String, message: String? = nil, action: NSView? = nil) {
        super.init(frame: .zero)
        var views: [NSView] = [UDSymbolView(symbol, size: 28, weight: .light, color: UDNSColor.text4),
                               UDLabel(title, style: UDTextStyle(size: 13, line: 18, weight: .medium), color: UDNSColor.text2)]
        if let message { views.append(UDLabel(message, style: .note, color: UDNSColor.text3, yieldsWidth: true)) }
        if let action { views.append(action) }
        for case let label as UDLabel in views { label.alignment = .center }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = 8
        if action != nil, let last = views.dropLast().last { stack.setCustomSpacing(16, after: last) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
        setContentHuggingPriority(.init(1), for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
