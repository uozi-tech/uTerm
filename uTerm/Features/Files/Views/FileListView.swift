import AppKit
import SwiftUI
import UDesignKit

/// 远程文件列表：独立 SFTP 窗口的多列表格和工作区侧栏共用，只有看得见的几行是真的视图。
///
/// 第一下按下就选中，第二下打开，不等系统的双击间隔；⌘ 点按逐行加选；↑↓ 移动、回车打开；按住拖出去移动或存到 Finder。
final class FileListView: NSView {
    enum Style {
        /// 名称 / 所有者 / 权限 / 修改时间 / 大小，带列头；`..` 点一下就上一级。
        case table
        /// 名称与大小；`..` 和文件夹一样双击才进。
        case sidebar

        var rowHeight: CGFloat { self == .table ? 36 : 30 }
        var iconSize: CGFloat { self == .table ? 19 : 16 }
    }

    enum Row: Equatable {
        case parent
        case entry(RemoteEntry)

        var id: RemoteEntry.ID { if case .entry(let entry) = self { entry.id } else { RemoteRowSelection.parentRowID } }
    }

    let style: Style
    private(set) var selection = RemoteRowSelection()
    private(set) var rows: [Row] = []
    private(set) var columns = SFTPFileTableColumnWidths(containerWidth: 0)

    var onSelectionChange: (() -> Void)?
    /// 单击了一个文件（侧栏接着预览它）。
    var onPreview: ((RemoteEntry) -> Void)?
    var onActivate: ((RemoteEntry) -> Void)?
    var onUp: (() -> Void)?
    var menuForEntry: ((RemoteEntry) -> NSMenu?)?
    var menuForBackground: (() -> NSMenu?)?
    var dragWriter: ((RemoteEntry) -> any NSPasteboardWriting)?

    private(set) var table: ListTable<Row, FileRowView>!
    private let header: FileTableHeader?
    private var hasOwners = true
    /// 第一下选中的那一行；第二下落在别的行上（刚换了目录）不算双击。
    private var pressed: (id: RemoteEntry.ID, event: NSEvent)?

    init(style: Style, onSort: @escaping (FileBrowserModel.SortKey) -> Void = { _ in }) {
        self.style = style
        header = style == .table ? FileTableHeader(onSort: onSort) : nil
        super.init(frame: .zero)
        table = ListTable(rowHeight: style.rowHeight, make: { [weak self] in FileRowView(list: self) },
                          configure: { [weak self] cell, row in
                              cell.show(row, isSelected: self?.selection.contains(row.id) ?? false, columns: self?.columns)
                          })
        fill(with: UDDialogStack.group((header.map { [$0, FillView.hairline()] } ?? []) + [table], spacing: 0))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 内容

    func show(_ entries: [RemoteEntry], showsParent: Bool) {
        let rows = (showsParent ? [Row.parent] : []) + entries.map(Row.entry)
        guard rows != self.rows else { return }
        self.rows = rows
        hasOwners = entries.isEmpty || entries.contains(where: \.hasOwnerInfo)
        updateColumns()
        table.show(rows)
    }

    func showSort(_ key: FileBrowserModel.SortKey, ascending: Bool) { header?.showSort(key, ascending: ascending) }

    override func layout() {
        super.layout()
        updateColumns()
    }

    private func updateColumns() {
        guard style == .table else { return }
        let columns = SFTPFileTableColumnWidths(containerWidth: bounds.width, hasOwners: hasOwners)
        guard columns != self.columns else { return }
        self.columns = columns
        header?.columns = columns
        table.refresh()
    }

    // MARK: - 选中

    func select(_ id: RemoteEntry.ID) { change { $0.select(id) } }
    func deselect(_ entries: [RemoteEntry]) { change { $0.deselect(entries) } }
    func clearSelection() { change { $0.clear() } }

    private func change(_ edit: (inout RemoteRowSelection) -> Void) {
        let before = selection
        edit(&selection)
        guard selection != before else { return }
        table.refresh()
        onSelectionChange?()
    }

    private func activate(_ row: Row) {
        switch row {
        case .parent: onUp?()
        case .entry(let entry): onActivate?(entry)
        }
    }

    // MARK: - 鼠标

    fileprivate func mouseDown(on row: Row, _ event: NSEvent) {
        window?.makeFirstResponder(self)
        let isSecond = event.clickCount == 2 && !event.modifierFlags.contains(.command)
        if isSecond, selection.single == row.id { return activate(row) }
        guard event.clickCount == 1 || event.modifierFlags.contains(.command) else { return }
        pressed = (row.id, event)
        switch row {
        case .parent:
            guard !event.modifierFlags.contains(.command) else { return }
            if style == .table { onUp?() } else { select(row.id) }
        case .entry(let entry):
            var isPlain = false
            change { isPlain = $0.press(entry.id, modifiers: event.modifierFlags) }
            if isPlain, !entry.isDirectory { onPreview?(entry) }
        }
    }

    fileprivate func mouseDragged(on row: Row, view: NSView, _ event: NSEvent) {
        guard let start = pressed, start.id == row.id, case .entry(let entry) = row, let writer = dragWriter?(entry),
              hypot(event.locationInWindow.x - start.event.locationInWindow.x, event.locationInWindow.y - start.event.locationInWindow.y) > 4 else { return }
        pressed = nil
        let item = NSDraggingItem(pasteboardWriter: writer)
        item.setDraggingFrame(view.convert(view.bounds, to: self), contents: view.dragImage())
        beginDraggingSession(with: [item], event: start.event, source: self)
    }

    fileprivate func menu(on row: Row, _ event: NSEvent) -> NSMenu? {
        guard case .entry(let entry) = row else { return nil }
        return menuForEntry?(entry)
    }

    /// 行下面的空白处。
    override func menu(for event: NSEvent) -> NSMenu? { menuForBackground?() }

    // MARK: - 键盘

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let entries = rows.compactMap { if case .entry(let entry) = $0 { entry } else { nil } }
        switch event.keyCode {
        case 36, 76:
            guard let id = selection.single, let row = rows.first(where: { $0.id == id }) else { break }
            return activate(row)
        case 125, 126:
            guard !entries.isEmpty else { break }
            let step = event.keyCode == 125 ? 1 : -1
            let current = entries.firstIndex { $0.id == selection.lead }
            let next = current.map { max(0, min(entries.count - 1, $0 + step)) } ?? (step > 0 ? 0 : entries.count - 1)
            select(entries[next].id)
            return table.scrollTo(row: next + rows.count - entries.count)
        default: break
        }
        super.keyDown(with: event)
    }

    // MARK: - 拖进来

    /// 远端条目拖到窗口里这一点时移进哪个目录；nil 是不收（文件行、空白处）。
    func directory(atWindowPoint point: NSPoint, in path: String) -> String? {
        let index = table.row(atWindowPoint: point)
        guard rows.indices.contains(index) else { return nil }
        switch rows[index] {
        case .parent: return FileBrowserModel.parent(of: path)
        case .entry(let entry): return entry.isDirectory ? FileBrowserModel.join(path, entry.name) : nil
        }
    }
}

extension FileListView: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.move, .copy] : .copy
    }
}

// MARK: - 行

/// 一行整个自绘：滚动时每行只有一个视图。
final class FileRowView: NSView {
    private weak var list: FileListView?
    private(set) var row: FileListView.Row?
    private var isSelected = false
    private var columns: SFTPFileTableColumnWidths?
    private var isHovering = false { didSet { if isHovering != oldValue { needsDisplay = true } } }

    init(list: FileListView?) {
        self.list = list
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ row: FileListView.Row, isSelected: Bool, columns: SFTPFileTableColumnWidths?) {
        guard row != self.row || isSelected != self.isSelected || columns != self.columns else { return }
        self.row = row
        self.isSelected = isSelected
        self.columns = columns
        needsDisplay = true
        setAccessibilitySelected(isSelected)
        switch row {
        case .parent:
            toolTip = nil
            setAccessibilityLabel(String(localized: "上级目录"))
            setAccessibilityValue(nil)
        case .entry(let entry):
            toolTip = list?.style == .table ? "\(entry.name)\n\(entry.symbolicText)" : entry.name
            setAccessibilityLabel(entry.name)
            var parts = [entry.kind.label]
            if !entry.isDirectory, entry.size != nil { parts.append(entry.sizeText) }
            if let modified = entry.modifiedAt { parts.append(UFormat.dateTime(modified)) }
            setAccessibilityValue(parts.joined(separator: String(localized: "，", comment: "无障碍朗读值里各项之间的分隔符")))
        }
    }

    // MARK: 鼠标

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }
    override func mouseDown(with event: NSEvent) { if let row { list?.mouseDown(on: row, event) } }
    override func mouseDragged(with event: NSEvent) { if let row { list?.mouseDragged(on: row, view: self, event) } }
    override func menu(for event: NSEvent) -> NSMenu? { row.flatMap { list?.menu(on: $0, event) } }

    /// 列表滚动把这一行从指针下挪走时收不到 exited。
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if isHovering, let window, !visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) { isHovering = false }
    }

    override func accessibilityPerformPress() -> Bool {
        switch row {
        case .parent: list?.onUp?()
        case .entry(let entry): list?.onActivate?(entry)
        case nil: return false
        }
        return true
    }

    // MARK: 画

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func setFrameSize(_ size: NSSize) {
        if size != frame.size { needsDisplay = true }
        super.setFrameSize(size)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let row, let style = list?.style else { return }
        if isSelected || isHovering {
            (isSelected ? NSColor(UD.rowSelected) : UDNSColor.rowHover).setFill()
            bounds.fill()
        }
        switch row {
        case .parent:
            let icon = drawIcon(.folder, isUp: true, style)
            drawText("..", .body, UDNSColor.text2, x: icon, width: bounds.width - icon - 16)
        case .entry(let entry):
            let start = drawIcon(entry.kind, isUp: false, style)
            if style == .table, let columns { drawColumns(entry, columns, from: start) } else { drawSidebar(entry, from: start) }
        }
    }

    /// 返回图标后面文字从哪儿开始。
    private func drawIcon(_ kind: BrowserFileKind, isUp: Bool, _ style: FileListView.Style) -> CGFloat {
        let leading: CGFloat = style == .table ? SFTPFileTableColumnWidths.horizontalPadding : 10
        let slot: CGFloat = style == .table ? SFTPFileTableColumnWidths.iconWidth : 22, size = style.iconSize
        FileIconDrawing.draw(kind, isUp: isUp, in: mirrored(NSRect(x: leading + (slot - size) / 2, y: (bounds.height - size) / 2, width: size, height: size)))
        return leading + slot + (style == .table ? SFTPFileTableColumnWidths.spacing : 9)
    }

    private func drawSidebar(_ entry: RemoteEntry, from start: CGFloat) {
        let size = entry.isDirectory || entry.size == nil ? "" : entry.sizeText
        let sizeWidth = size.isEmpty ? 0 : ceil(NSAttributedString(string: size, attributes: UDTextStyle.metric.attributes(color: .black)).size().width) + 1
        drawText(size, .metric, UDNSColor.text3, x: bounds.width - 10 - sizeWidth, width: sizeWidth)
        drawText(entry.name, .body, UDNSColor.text, x: start, width: bounds.width - 10 - sizeWidth - (size.isEmpty ? 0 : 8) - start, truncation: .byTruncatingMiddle)
    }

    private func drawColumns(_ entry: RemoteEntry, _ columns: SFTPFileTableColumnWidths, from start: CGFloat) {
        let mono = UDTextStyle(size: 12, line: 17, isMonospaced: true), gap = SFTPFileTableColumnWidths.spacing
        var x = start
        drawText(entry.name, .body, UDNSColor.text, x: x, width: columns.name, truncation: .byTruncatingMiddle)
        x += columns.name + gap
        if columns.showsOwner {
            drawText(entry.ownerDisplayText, mono, UDNSColor.text2, x: x, width: columns.owner)
            x += columns.owner + gap
        }
        if columns.showsPermissions {
            drawText(entry.octalText, mono, UDNSColor.text2, x: x, width: columns.permissions)
            x += columns.permissions + gap
        }
        drawText(entry.modifiedAt.map { UFormat.dateTime($0) } ?? UFormat.placeholder, mono, UDNSColor.text3, x: x, width: columns.modified)
        x += columns.modified + gap
        drawText(entry.sizeText, mono, (entry.size ?? 0) > 0 ? UDNSColor.text2 : UDNSColor.text4, x: x, width: columns.size, toEnd: true)
    }

    private func drawText(_ text: String, _ style: UDTextStyle, _ color: NSColor, x: CGFloat, width: CGFloat,
                          truncation: NSLineBreakMode = .byTruncatingTail, toEnd: Bool = false) {
        guard width > 0, !text.isEmpty else { return }
        var attributes = style.attributes(color: color)
        let paragraph = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        paragraph.lineBreakMode = truncation
        paragraph.alignment = (userInterfaceLayoutDirection == .rightToLeft) == toEnd ? .left : .right
        attributes[.paragraphStyle] = paragraph
        let height = style.line
        (text as NSString).draw(with: mirrored(NSRect(x: x, y: ((bounds.height - height) / 2).rounded(), width: width, height: height)),
                                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }

    /// 从右到左的界面语言下整行镜像。
    private func mirrored(_ rect: NSRect) -> NSRect {
        guard userInterfaceLayoutDirection == .rightToLeft else { return rect }
        return NSRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
    }
}

// MARK: - 列头

/// 名称、修改时间、大小点一下排序，再点反过来。列宽和行里同一份。
private final class FileTableHeader: NSView {
    var columns = SFTPFileTableColumnWidths(containerWidth: 0) { didSet { needsLayout = true } }
    private var cells: [(view: NSView, width: (SFTPFileTableColumnWidths) -> CGFloat, toEnd: Bool)] = []
    private var sortable: [(key: FileBrowserModel.SortKey, cell: SortCell)] = []

    init(onSort: @escaping (FileBrowserModel.SortKey) -> Void) {
        super.init(frame: .zero)
        _ = pinned(height: 38)
        func sort(_ title: String, _ key: FileBrowserModel.SortKey) -> SortCell {
            let cell = SortCell(title) { onSort(key) }
            sortable.append((key, cell))
            return cell
        }
        func plain(_ title: String) -> UDLabel { UDLabel(title, style: SortCell.style, color: UDNSColor.text3, lines: 1) }
        cells = [
            (sort(String(localized: "名称", comment: "文件列表列头"), .name), \.name, false),
            (plain(String(localized: "所有者", comment: "文件列表列头")), \.owner, false),
            (plain(String(localized: "权限", comment: "文件列表列头")), \.permissions, false),
            (sort(String(localized: "修改时间", comment: "文件列表列头"), .modified), \.modified, false),
            (sort(String(localized: "大小", comment: "文件列表列头"), .size), \.size, true),
        ]
        for cell in cells {
            cell.view.frame = NSRect(x: 0, y: 0, width: 80, height: 20)
            addSubview(cell.view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func showSort(_ key: FileBrowserModel.SortKey, ascending: Bool) {
        for item in sortable { item.cell.direction = item.key == key ? ascending : nil }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let gap = SFTPFileTableColumnWidths.spacing
        // 和图标后面的文件名对齐。
        var x = SFTPFileTableColumnWidths.horizontalPadding + SFTPFileTableColumnWidths.iconWidth + gap
        for cell in cells {
            let width = cell.width(columns)
            cell.view.isHidden = width == 0
            guard width > 0 else { continue }
            let size = cell.view.fittingSize
            let fitted = min(size.width, width), start = cell.toEnd ? x + width - fitted : x
            cell.view.frame = NSRect(x: userInterfaceLayoutDirection == .rightToLeft ? bounds.width - start - fitted : start,
                                     y: (bounds.height - size.height) / 2, width: fitted, height: size.height)
            x += width + gap
        }
    }

    private final class SortCell: HoverRow {
        static let style = UDTextStyle(size: 11, line: 15, weight: .medium)
        private let label: UDLabel
        private let arrow = SlotView()
        /// 升序 / 降序；nil 不是按这一列排的。
        var direction: Bool? { didSet { if direction != oldValue { directionChanged() } } }

        init(_ title: String, onPress: @escaping () -> Void) {
            label = UDLabel(title, style: Self.style, color: UDNSColor.text3, lines: 1)
            let help = String(localized: "按\(title)排序", comment: "参数是列名")
            super.init(help, onPress: onPress)
            toolTip = help
            radius = 4
            label.setAccessibilityElement(false)
            fill(with: UDDialogStack.row([label, arrow], spacing: 5), insets: NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0))
        }

        private func directionChanged() {
            label.color = direction == nil ? UDNSColor.text3 : UDNSColor.text2
            arrow.show(direction.map { UDSymbolView($0 ? "chevron.up" : "chevron.down", size: 8, weight: .semibold, color: UDNSColor.text3) })
            setAccessibilityValue(direction.map { $0 ? String(localized: "升序") : String(localized: "降序") })
        }

        override func draw(_ dirtyRect: NSRect) {}
    }
}
