import AppKit
import SwiftUI
import UDesignKit

/// 「打开窗口」：那台 Mac 上能单独看的窗口排成一面带缩略图的墙（照 AltTab 的样子），点一个、或方向键选中按 ↩，
/// 就以独立窗口打开。没有窗口的 App 排在后面；打字还能搜到装了没启动的，选中就先打开它、等它的窗口出来。
/// 浮在屏幕中间，失去焦点或按 Esc 收起。
@MainActor
@Observable
final class RemoteWindowWallModel {
    typealias Item = RemoteWindowWallContent.Item

    @ObservationIgnored private let client: RemoteMacClient
    /// 要不要列没有窗口的 App（只能看、不能控制时打不开，不列）。
    @ObservationIgnored private let offersApps: Bool
    /// 那台 Mac 装着的 App：搜索、图标、打开。老版本的 Mac 列不出来时是空的。
    let launcher: RemoteAppLauncher
    private(set) var windows: [RemoteDesktopWindowSummary] = []
    private(set) var icons = RemoteDesktopWindowIcons()
    private(set) var thumbnails: [UInt32: NSImage] = [:]
    private(set) var content = RemoteWindowWallContent(windows: [], matched: [], query: "")
    private(set) var loading = true
    private(set) var note: String?
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            launcher.query = query
            updateContent()
            selection = content.items.first
            scrollTarget = selection
        }
    }
    var selection: Item?
    /// 只有键盘挪动选中项时才滚动，鼠标指到哪儿不滚。
    private(set) var scrollTarget: Item?
    /// 上次算数的鼠标位置。格子在鼠标底下换了（打字筛选、刚打开）也会报「移入」：鼠标没真的动过就不改选中项。
    @ObservationIgnored private var mouse = NSEvent.mouseLocation
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init(client: RemoteMacClient, offersApps: Bool = true) {
        self.client = client
        self.offersApps = offersApps
        launcher = RemoteAppLauncher(client: client)
    }

    func select(_ item: Item) {
        selection = item
        scrollTarget = item
    }

    func hover(_ item: Item) {
        let now = NSEvent.mouseLocation
        guard now != mouse else { return }
        mouse = now
        selection = item
    }

    func reload() {
        loadTask?.cancel()
        loadTask = Task { [weak self] in await self?.load() }
    }

    func stop() {
        loadTask?.cancel()
        loadTask = nil
        launcher.cancelLaunch()
    }

    /// 列表换了之后：选中的还在就不动，没了就选第一个。
    private func updateContent() {
        content = RemoteWindowWallContent(windows: windows, matched: launcher.results, query: query)
        let items = content.items
        if let selection, items.contains(selection) { return }
        selection = items.first
    }

    private func load() async {
        loading = true
        note = nil
        await client.connect()
        async let apps: Void = loadApps()
        do {
            let list = try await client.desktopWindows()
            guard !Task.isCancelled else { return }
            windows = list.windows
            note = list.message
            icons = RemoteDesktopWindowIcons(list)
            updateContent()
        } catch {
            guard !Task.isCancelled else { return }
            note = error.localizedDescription
        }
        loading = false
        await loadThumbnails()
        await apps
    }

    private func loadApps() async {
        guard offersApps, client.supportsDesktopApps else { return }
        await launcher.load()
        guard !Task.isCancelled else { return }
        updateContent()
    }

    /// 一批一批要，按显示顺序：先到的先看见。只要画得出来的那么大。
    private func loadThumbnails() async {
        let ordered = RemoteDesktopWindowGrouping.groups(windows).flatMap(\.windows)
        let height = RemoteWindowWallLayout.thumbnailHeight(count: ordered.count)
        for start in stride(from: 0, to: ordered.count, by: RemoteDesktopWindowListRequest.thumbnailBatch) {
            let batch = ordered[start..<min(ordered.count, start + RemoteDesktopWindowListRequest.thumbnailBatch)]
            let side = batch.map { max(height, RemoteWindowWallLayout.thumbnailWidth(window: $0.size, height: height)) }.max() ?? height
            guard let found = try? await client.desktopWindowThumbnails(batch.map(\.id), pixels: Int(side * 2)),
                  !Task.isCancelled else { return }
            for (id, data) in found { thumbnails[id] = NSImage(data: data) }
        }
    }
}

/// 在窗口墙上选了之后做什么，以及墙上要不要摆远程桌面窗口的那几样。
struct RemoteWindowWallActions {
    /// 从远程桌面窗口里打开时，它此刻看着的是什么。
    enum Current: Equatable { case screen, window(UInt32) }

    struct Option {
        let title: String
        let detail: String
        let isOn: () -> Bool
        let set: (Bool) -> Void
    }

    /// nil = 从「我的 Mac」打开，没有正在看的。
    var current: Current?
    var options: [Option] = []
    let onPick: (RemoteDesktopWindowSummary) -> Void
    let onOpenScreen: () -> Void
    /// 另开一扇窗口看它，这扇不换。nil = 不给这个按钮。
    var onOpenInNewWindow: ((RemoteDesktopWindowSummary) -> Void)?
    /// 收起时调，不论怎么收起的；在上面几个之前。
    var onDismiss: () -> Void = {}
}

/// 墙本身：搜索框和选项一行，下面是格子、等着打开的 App，或空着时的一句话。大小由面板按 `onHeight` 定。
final class RemoteWindowWall: SettingsSectionView {
    static let padding: CGFloat = 22
    static let cellPadding: CGFloat = 8
    static let titleHeight: CGFloat = 22
    static let spacing: CGFloat = 6
    static let headerHeight: CGFloat = 46
    /// 窗口和下面那些 App 之间比行距多出来的。
    static let sectionGap: CGFloat = 8
    static let appTile = CGSize(width: 108, height: 116)
    private static let noteHeight: CGFloat = 30

    /// 每格多宽、怎么分行。窗口在前、App 在后，下标接着数：方向键在两段之间直接走过去。
    struct Metrics {
        var items: [RemoteWindowWallModel.Item]
        var thumbnailHeight: CGFloat
        var widths: [CGFloat]
        var windowRows: [[Int]]
        var appRows: [[Int]]

        var rows: [[Int]] { windowRows + appRows }
        /// 这一格所在的那一行（认行里的第一格）。行是用到才建的，滚动只能找行。
        func row(of item: RemoteWindowWallModel.Item) -> RemoteWindowWallModel.Item? {
            guard let index = items.firstIndex(of: item) else { return nil }
            return rows.first { $0.contains(index) }?.first.map { items[$0] }
        }
        var rowHeight: CGFloat { thumbnailHeight + titleHeight + 6 + cellPadding * 2 }
        var height: CGFloat {
            func stack(_ count: Int, _ height: CGFloat) -> CGFloat { CGFloat(count) * height + CGFloat(max(0, count - 1)) * spacing }
            return stack(windowRows.count, rowHeight) + stack(appRows.count, appTile.height)
                + (windowRows.isEmpty || appRows.isEmpty ? 0 : spacing + sectionGap)
        }
    }

    /// `total`：没筛选时有几个窗口。缩略图的高按它定，打字筛选时格子不忽大忽小。
    static func metrics(_ content: RemoteWindowWallContent, total: Int, width: CGFloat) -> Metrics {
        let height = RemoteWindowWallLayout.thumbnailHeight(count: total)
        let windowWidths = content.windows.map {
            RemoteWindowWallLayout.thumbnailWidth(window: $0.size, height: height) + cellPadding * 2
        }
        let appWidths = content.apps.map { _ in appTile.width }
        func rows(_ widths: [CGFloat], from start: Int) -> [[Int]] {
            RemoteWindowWallLayout.rows(widths: widths, maxWidth: width - padding * 2, spacing: spacing).map { $0.map { $0 + start } }
        }
        return Metrics(items: content.items, thumbnailHeight: height, widths: windowWidths + appWidths,
                       windowRows: rows(windowWidths, from: 0), appRows: rows(appWidths, from: windowWidths.count))
    }

    private let model: RemoteWindowWallModel
    private let width: CGFloat
    private let maxHeight: CGFloat
    private let actions: RemoteWindowWallActions
    private let onOpenScreen: () -> Void
    private let onHeight: (CGFloat) -> Void
    private let search = UDSearchFieldView(placeholder: String(localized: "搜索 App 或窗口"))
    private let grid: RemoteWindowWallGrid
    private let status = SlotView()
    private let note = UDLabel(style: .note, color: UDNSColor.text2, lines: 1, yieldsWidth: true)
    private var bodyHeight: NSLayoutConstraint!

    /// - Parameters:
    ///   - width: 墙里能用的宽。
    ///   - onChoose: 选了一格；true = 另开一扇窗口看。
    init(model: RemoteWindowWallModel, width: CGFloat, maxHeight: CGFloat, actions: RemoteWindowWallActions,
         onChoose: @escaping (RemoteWindowWallModel.Item, Bool) -> Void, onOpenScreen: @escaping () -> Void, onHeight: @escaping (CGFloat) -> Void) {
        self.model = model
        self.width = width
        self.maxHeight = maxHeight
        self.actions = actions
        self.onOpenScreen = onOpenScreen
        self.onHeight = onHeight
        grid = RemoteWindowWallGrid(model: model, actions: actions, onChoose: onChoose)
        super.init()
        let content = NSView()
        content.fill(with: grid)
        status.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(status)
        NSLayoutConstraint.activate([status.centerXAnchor.constraint(equalTo: content.centerXAnchor), status.centerYAnchor.constraint(equalTo: content.centerYAnchor),
                                     status.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor)])
        bodyHeight = content.heightAnchor.constraint(equalToConstant: 96)
        bodyHeight.isActive = true
        let padding = Self.padding, stack = UDDialogStack.group([header(), content, note], spacing: 0)
        note.pinned(height: Self.noteHeight).alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        let card = FloatingCard(NSView(), radius: 24, insets: NSEdgeInsetsZero)
        fill(with: card, insets: RemoteOverlayShadow.insets)
        card.addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: card.topAnchor, constant: padding), stack.centerXAnchor.constraint(equalTo: card.centerXAnchor),
                                     stack.widthAnchor.constraint(equalToConstant: width - padding * 2)])
        observe { [weak self] in self?.refresh() }
        observe({ model.scrollTarget }, apply: { [grid] in if let target = $0 { grid.scroll(to: target) } })
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 打开就能直接打字。
        DispatchQueue.main.async { [weak self] in self?.search.focus() }
    }

    private func refresh() {
        let content = model.content, launching = model.launcher.launching
        let metrics = Self.metrics(content, total: model.windows.count, width: width)
        let text = launching == nil && !metrics.items.isEmpty ? model.launcher.note : nil
        note.text = text ?? ""
        note.isHidden = text == nil
        let noteHeight = text == nil ? 0 : Self.noteHeight
        let height: CGFloat = launching != nil ? 190 : metrics.items.isEmpty ? 96 : min(metrics.height, maxHeight - Self.headerHeight - noteHeight - Self.padding * 2)
        bodyHeight.constant = height
        grid.isHidden = launching != nil || metrics.items.isEmpty
        if !grid.isHidden { grid.show(content, metrics) }
        status.show(launching.map(waiting) ?? (metrics.items.isEmpty ? empty() : nil))
        onHeight(Self.headerHeight + height + noteHeight + Self.padding * 2)
    }

    /// 搜索框一直在正中；两边的东西不论有没有、多宽，都不把它挤偏。
    private func header() -> NSView {
        search.showsHotkeyChip = false
        search.onChange = { [model] in model.query = $0 }
        let reload = UDRefreshButtonView(accessibilityName: String(localized: "刷新")) { [model] in model.reload() }
        reload.toolTip = String(localized: "刷新")
        observe { [model] in reload.isRefreshing = model.loading }
        let center = UDDialogStack.row([search.pinned(width: min(380, width * 0.4)), reload], spacing: 8)
        var leading: [NSView] = []
        if let current = actions.current {
            leading.append(UDButtonView(String(localized: "整个屏幕"), style: current == .screen ? .primary : .secondary, systemImage: "display", onPress: onOpenScreen))
        }
        let options = actions.options.map { option in
            let box = UDCheckboxView(option.title, isOn: option.isOn())
            box.onChange = option.set
            box.toolTip = option.detail
            observe { [weak box] in box?.isOn = option.isOn() }
            return box
        }
        let sides = UDDialogStack.row(leading + [UDDialogStack.spacer()] + options, spacing: 8)
        let bar = NSView().pinned(height: Self.headerHeight)
        for view in [sides, center] {
            view.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(view)
            view.topAnchor.constraint(equalTo: bar.topAnchor).isActive = true
        }
        NSLayoutConstraint.activate([sides.leadingAnchor.constraint(equalTo: bar.leadingAnchor), sides.trailingAnchor.constraint(equalTo: bar.trailingAnchor), sides.heightAnchor.constraint(equalTo: center.heightAnchor),
                                     search.centerXAnchor.constraint(equalTo: bar.centerXAnchor)])
        return bar
    }

    /// 等那台 Mac 把窗口拿出来：快的不到一秒，大 App 十几秒。
    private func waiting(_ app: RemoteDesktopApp) -> NSView {
        let icon = model.launcher.icons[app.id].map { image in
            let view = NSImageView(image: image).pinned(width: 56, height: 56)
            view.imageScaling = .scaleProportionallyUpOrDown
            view.setAccessibilityElement(false)
            return view
        }
        let cancel = UDButtonView(String(localized: "取消"), style: .secondary) { [model] in model.launcher.cancelLaunch() }
        let stack = NSStackView(views: [icon, UDLabel(String(localized: "正在打开 \(app.name)…"), style: .emphasis, lines: 1), UDIndeterminateBarView().pinned(width: 160), cancel].compactMap { $0 as NSView? })
        stack.orientation = .vertical
        stack.spacing = 14
        return stack
    }

    private func empty() -> NSView {
        guard !model.loading, !model.launcher.isLoading else {
            let text = model.loading ? String(localized: "正在读取窗口…") : String(localized: "正在读取 App…")
            return UDDialogStack.row([UDIndeterminateBarView().pinned(width: 48), UDLabel(text, color: UDNSColor.text2, lines: 1)], spacing: 8)
        }
        let label = UDLabel(model.query.isEmpty ? model.note ?? String(localized: "没有可单独查看的窗口") : String(localized: "没有匹配「\(model.query)」的结果"),
                            color: UDNSColor.text2, yieldsWidth: true)
        label.alignment = .center
        let showsScreen = actions.current == nil && model.query.isEmpty
        let stack = NSStackView(views: [label] + (showsScreen ? [UDButtonView(String(localized: "整个屏幕"), style: .secondary, systemImage: "display", onPress: onOpenScreen)] : []))
        stack.orientation = .vertical
        stack.spacing = 10
        return stack
    }
}

/// 一行行居中的格子：窗口在前，没有窗口的 App 在后。露出来的行才建：App 可能上百个，图标跟着露出来的要。
private final class RemoteWindowWallGrid: NSView {
    struct Row {
        let content: RemoteWindowWallContent
        let cells: [Int]
        let metrics: RemoteWindowWall.Metrics
        /// 窗口和下面那些 App 之间比行距多出来的。
        let gap: CGFloat
    }

    private let table: VariedListTable<Row, Line>
    private var metrics: RemoteWindowWall.Metrics?

    init(model: RemoteWindowWallModel, actions: RemoteWindowWallActions, onChoose: @escaping (RemoteWindowWallModel.Item, Bool) -> Void) {
        table = VariedListTable(height: { row in
            (row.cells.first.map { $0 < row.content.windows.count } == true ? row.metrics.rowHeight : RemoteWindowWall.appTile.height) + row.gap + RemoteWindowWall.spacing
        }, make: { Line(model: model, actions: actions, onChoose: onChoose) }, configure: { $0.show($1) })
        super.init(frame: .zero)
        fill(with: table)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ content: RemoteWindowWallContent, _ metrics: RemoteWindowWall.Metrics) {
        self.metrics = metrics
        table.show(metrics.rows.map { cells in
            Row(content: content, cells: cells, metrics: metrics, gap: cells == metrics.appRows.first && !metrics.windowRows.isEmpty ? RemoteWindowWall.sectionGap : 0)
        })
    }

    func scroll(to item: RemoteWindowWallModel.Item) {
        guard let metrics, let index = metrics.items.firstIndex(of: item), let row = metrics.rows.firstIndex(where: { $0.contains(index) }) else { return }
        table.scrollTo(row: row)
    }

    final class Line: NSView {
        private let make: () -> Cell
        private var cells: [Cell] = []
        private var row: Row?

        init(model: RemoteWindowWallModel, actions: RemoteWindowWallActions, onChoose: @escaping (RemoteWindowWallModel.Item, Bool) -> Void) {
            make = { Cell(model: model, actions: actions, onChoose: onChoose) }
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        func show(_ row: Row) {
            self.row = row
            while cells.count < row.cells.count {
                cells.append(make())
                addSubview(cells.last!)
            }
            let windows = row.content.windows
            for (position, cell) in cells.enumerated() {
                cell.isHidden = position >= row.cells.count
                guard position < row.cells.count else { continue }
                let index = row.cells[position]
                index < windows.count ? cell.show(windows[index], thumbnailHeight: row.metrics.thumbnailHeight) : cell.show(row.content.apps[index - windows.count])
            }
            needsLayout = true
        }

        override func layout() {
            super.layout()
            guard let row else { return }
            let widths = row.cells.map { row.metrics.widths[$0] }, spacing = RemoteWindowWall.spacing
            var x = ((bounds.width - widths.reduce(0, +) - spacing * CGFloat(widths.count - 1)) / 2).rounded()
            for (cell, width) in zip(cells, widths) {
                cell.frame = NSRect(x: userInterfaceLayoutDirection == .rightToLeft ? bounds.width - x - width : x, y: row.gap, width: width, height: bounds.height - row.gap - spacing)
                x += width + spacing
            }
        }
    }

    /// 一格：窗口（图标、标题、缩略图）或 App（大图标、名字，在跑的底下有个点，和程序坞一样）。
    final class Cell: NSView {
        private let model: RemoteWindowWallModel
        private let actions: RemoteWindowWallActions
        private let button = WallButton("")
        private let separate: UDIconButtonView
        private var item: RemoteWindowWallModel.Item?
        private var observation: UDObservation?

        init(model: RemoteWindowWallModel, actions: RemoteWindowWallActions, onChoose: @escaping (RemoteWindowWallModel.Item, Bool) -> Void) {
            self.model = model
            self.actions = actions
            separate = UDIconButtonView(systemImage: "arrow.up.right.square", side: RemoteWindowWall.titleHeight, accessibilityName: String(localized: "在新窗口中打开"))
            separate.toolTip = String(localized: "在新窗口中打开")
            super.init(frame: .zero)
            button.onPress = { [weak self] in if let item = self?.item { onChoose(item, false) } }
            button.onHoverChange = { [weak self] in if $0, let item = self?.item { model.hover(item) } }
            separate.onPress = { [weak self] in if let item = self?.item { onChoose(item, true) } }
            fill(with: button)
            separate.translatesAutoresizingMaskIntoConstraints = false
            addSubview(separate)
            NSLayoutConstraint.activate([separate.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -RemoteWindowWall.cellPadding),
                                         separate.topAnchor.constraint(equalTo: topAnchor, constant: RemoteWindowWall.cellPadding)])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func show(_ window: RemoteDesktopWindowSummary, thumbnailHeight: CGFloat) {
            let item = RemoteWindowWallModel.Item.window(window.id), isCurrent = actions.current == .window(window.id)
            self.item = item
            button.toolTip = nil
            button.setAccessibilityLabel(window.title.isEmpty ? window.app : "\(window.title), \(window.app)")
            button.setAccessibilityValue(isCurrent ? String(localized: "正在查看") : nil)
            let offersSeparate = actions.onOpenInNewWindow != nil
            observation = UDObservation { [weak self, model] in
                guard let self else { return }
                let isSelected = model.selection == item
                button.isSelected = isSelected
                separate.isHidden = !isSelected || !offersSeparate
                button.face = .window(title: window.menuTitle, icon: model.icons[window.app], thumbnail: model.thumbnails[window.id], thumbnailHeight: thumbnailHeight,
                                      isCurrent: isCurrent, trailing: separate.isHidden ? 0 : RemoteWindowWall.titleHeight + 4)
            }
        }

        func show(_ app: RemoteDesktopApp) {
            let item = RemoteWindowWallModel.Item.app(app.id)
            self.item = item
            separate.isHidden = true
            button.toolTip = app.name
            button.setAccessibilityLabel(app.name)
            button.setAccessibilityValue(app.running ? String(localized: "运行中") : String(localized: "未运行"))
            model.launcher.needIcon(app)
            observation = UDObservation { [weak self, model] in
                guard let self else { return }
                button.isSelected = model.selection == item
                button.face = .app(name: app.name, icon: model.launcher.icons[app.id], isRunning: app.running)
            }
        }
    }

    private final class WallButton: HoverRow {
        enum Face {
            case window(title: String, icon: NSImage?, thumbnail: NSImage?, thumbnailHeight: CGFloat, isCurrent: Bool, trailing: CGFloat)
            case app(name: String, icon: NSImage?, isRunning: Bool)
        }
        var face: Face? { didSet { needsDisplay = true } }

        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            if isSelected {
                let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 11, yRadius: 11)
                NSColor(UD.accentTint).setFill()
                path.fill()
                path.lineWidth = 2
                UDNSColor.accentLine.setStroke()
                path.stroke()
            }
            NSGraphicsContext.current?.imageInterpolation = .high
            switch face {
            case .window(let title, let icon, let thumbnail, let height, let isCurrent, let trailing):
                drawWindow(title, icon, thumbnail, height, isCurrent, trailing)
            case .app(let name, let icon, let isRunning): drawApp(name, icon, isRunning)
            case nil: break
            }
        }

        private func drawWindow(_ title: String, _ icon: NSImage?, _ thumbnail: NSImage?, _ height: CGFloat, _ isCurrent: Bool, _ trailing: CGFloat) {
            let inner = bounds.insetBy(dx: RemoteWindowWall.cellPadding, dy: RemoteWindowWall.cellPadding)
            let isRTL = userInterfaceLayoutDirection == .rightToLeft
            func mirrored(_ rect: NSRect) -> NSRect { isRTL ? NSRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect }
            var x = inner.minX
            let middle = inner.minY + RemoteWindowWall.titleHeight / 2
            if let icon {
                draw(icon, in: mirrored(NSRect(x: x, y: middle - 9, width: 18, height: 18)))
                x += 24
            }
            let check: CGFloat = isCurrent ? 20 : 0, room = inner.maxX - x - trailing - check
            let used = draw(title, size: 13, weight: .medium, in: NSRect(x: x, y: middle - 9, width: room, height: 18), alignment: isRTL ? .right : .left, mirrored: mirrored)
            if isCurrent, let mark = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular).applying(.init(paletteColors: [.white, UDNSColor.accentInk]))) {
                draw(mark, in: mirrored(NSRect(x: x + used + 6, y: middle - 7, width: 14, height: 14)))
            }

            let area = NSRect(x: inner.minX, y: inner.minY + RemoteWindowWall.titleHeight + 6, width: inner.width, height: height)
            guard let thumbnail, thumbnail.size.width > 0, thumbnail.size.height > 0 else {
                // 缩略图还没到（或那台 Mac 给不了）：先放图标占着。
                UDNSColor.border.setStroke()
                NSBezierPath(roundedRect: area.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6).stroke()
                let side = min(64, height * 0.4)
                if let icon { draw(icon, in: NSRect(x: area.midX - side / 2, y: area.midY - side / 2, width: side, height: side)) }
                return
            }
            let scale = min(area.width / thumbnail.size.width, area.height / thumbnail.size.height)
            let size = NSSize(width: thumbnail.size.width * scale, height: thumbnail.size.height * scale)
            let frame = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
            let shape = NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6)
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            draw(thumbnail, in: frame)
            NSGraphicsContext.restoreGraphicsState()
            UDNSColor.border.setStroke()
            NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 5.5, yRadius: 5.5).stroke()
        }

        private func drawApp(_ name: String, _ icon: NSImage?, _ isRunning: Bool) {
            let frame = NSRect(x: bounds.midX - 32, y: 10, width: 64, height: 64)
            if let icon {
                draw(icon, in: frame)
            } else {
                UDNSColor.border.setStroke()
                NSBezierPath(roundedRect: frame.insetBy(dx: 5.5, dy: 5.5), xRadius: 14, yRadius: 14).stroke()
            }
            draw(name, size: 12, weight: .regular, in: NSRect(x: 6, y: 80, width: bounds.width - 12, height: 17), alignment: .center, mirrored: { $0 })
            guard isRunning else { return }
            UDNSColor.text3.setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - 2, y: 102, width: 4, height: 4)).fill()
        }

        private func draw(_ image: NSImage, in rect: NSRect) {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }

        /// 返回实际占了多宽。
        @discardableResult
        private func draw(_ text: String, size: CGFloat, weight: NSFont.Weight, in rect: NSRect, alignment: NSTextAlignment, mirrored: (NSRect) -> NSRect) -> CGFloat {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = alignment
            paragraph.lineBreakMode = .byTruncatingTail
            let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: UDNSColor.text, .paragraphStyle: paragraph])
            string.draw(with: mirrored(rect), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            return min(ceil(string.size().width), rect.width)
        }
    }
}

/// 装窗口墙的浮动面板。四周有一圈画阴影的留白，`frame` 比看得见的墙大一圈。
final class RemoteWindowWallPanel: NSPanel {
    private static var current: RemoteWindowWallPanel?
    private let model: RemoteWindowWallModel
    private let actions: RemoteWindowWallActions
    private let wallWidth: CGFloat
    private var keyMonitor: Any?
    private var launchTask: Task<Void, Never>?
    /// 窗口列出来那一刻定下的上沿：之后筛选、App 补进来只往下长，搜索框不跟着上下跳。
    private var top: CGFloat?

    static func present(_ model: RemoteWindowWallModel, over parent: NSWindow?, actions: RemoteWindowWallActions) {
        current?.dismiss()
        guard let screen = parent?.screen ?? NSScreen.main else { return actions.onDismiss() }
        let panel = RemoteWindowWallPanel(model: model, screen: screen, actions: actions)
        // 远程桌面独占全屏时窗口在很高的层级上：墙要在它上面。
        if let parent, parent.level.rawValue >= panel.level.rawValue { panel.level = NSWindow.Level(parent.level.rawValue + 1) }
        if case .window(let id) = actions.current { model.select(.window(id)) }
        current = panel
        panel.makeKeyAndOrderFront(nil)
        model.reload()
    }

    init(model: RemoteWindowWallModel, screen: NSScreen, actions: RemoteWindowWallActions) {
        self.model = model
        self.actions = actions
        let visible = screen.visibleFrame
        wallWidth = min(1560, visible.width - 96)
        let start = NSRect(x: visible.midX - wallWidth / 2, y: visible.midY - 80, width: wallWidth, height: 160)
        super.init(contentRect: Self.frame(around: start), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false   // 系统窗口阴影会沿轮廓多描一圈深色线，卡片自己画
        level = .floating
        animationBehavior = .utilityWindow
        contentView = RemoteWindowWall(
            model: model, width: wallWidth, maxHeight: (visible.height * 0.86).rounded(), actions: actions,
            onChoose: { [weak self] in self?.choose($0, inNewWindow: $1) },
            onOpenScreen: { [weak self] in
                self?.dismiss()
                actions.onOpenScreen()
            },
            onHeight: { [weak self] in self?.fit(height: $0, in: visible) })
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self else { return event }
            return self.handle(event) ? nil : event
        }
    }

    override var canBecomeKey: Bool { true }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }

    private func fit(height: CGFloat, in visible: NSRect) {
        let centered = visible.midY + height / 2 + visible.height * 0.04
        if top == nil, !model.loading { top = centered }
        let y = max(visible.minY + 12, (top ?? centered) - height).rounded()
        let frame = Self.frame(around: NSRect(x: visible.midX - wallWidth / 2, y: y, width: wallWidth, height: height))
        if frame != self.frame { setFrame(frame, display: true) }
    }

    private static func frame(around wall: NSRect) -> NSRect {
        let insets = RemoteOverlayShadow.insets
        return NSRect(x: wall.minX - insets.left, y: wall.minY - insets.bottom, width: wall.width + insets.left + insets.right, height: wall.height + insets.top + insets.bottom)
    }

    /// 点在阴影上等于点在墙外面。
    override func sendEvent(_ event: NSEvent) {
        let insets = RemoteOverlayShadow.insets
        let wall = NSRect(x: insets.left, y: insets.bottom, width: frame.width - insets.left - insets.right, height: frame.height - insets.top - insets.bottom)
        if event.type == .leftMouseDown || event.type == .rightMouseDown, !wall.contains(event.locationInWindow) { return dismiss() }
        super.sendEvent(event)
    }

    /// 方向键、↩、Esc。搜索框里正在组字（输入法）时不拦；带 ⌘ / ⌥ 的方向键留给它挪光标。
    func handle(_ event: NSEvent) -> Bool {
        if TerminalFindBar.isComposing(firstResponder) { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isLaunching = model.launcher.launching != nil
        let move: RemoteWindowWallLayout.Move
        switch event.keyCode {
        case 53:
            if isLaunching { model.launcher.cancelLaunch() } else { dismiss() }
            return true
        case 36, 76:
            // ⌘↩：另开一扇窗口看。
            if let selection = model.selection { choose(selection, inNewWindow: modifiers.contains(.command)) }
            return true
        case 123: move = .left
        case 124: move = .right
        case 125: move = .down
        case 126: move = .up
        default: return false
        }
        guard modifiers.isEmpty else { return false }
        let metrics = RemoteWindowWall.metrics(model.content, total: model.windows.count, width: wallWidth)
        guard !isLaunching, !metrics.items.isEmpty else { return true }
        let index = metrics.items.firstIndex { $0 == model.selection } ?? 0
        model.select(metrics.items[RemoteWindowWallLayout.move(move, from: index, rows: metrics.rows, widths: metrics.widths,
                                                              spacing: RemoteWindowWall.spacing)])
        return true
    }

    /// 选了一格。没有窗口的 App 先打开，等它的窗口出来再接着走；等的时候收起 = 不要了（App 照样在那台 Mac 上开着）。
    private func choose(_ item: RemoteWindowWallModel.Item, inNewWindow: Bool) {
        guard model.launcher.launching == nil else { return }
        switch item {
        case .window(let id):
            if let window = model.windows.first(where: { $0.id == id }) { finish(window, inNewWindow: inNewWindow) }
        case .app(let id):
            guard let app = model.content.apps.first(where: { $0.id == id }) else { return }
            // 用着「独立键鼠」时，不让 App 成为那台 Mac 的当前 App。
            let staysInBackground = RemoteWindowProxyHub.prefersIndependentInput()
            launchTask = Task { [weak self, launcher = model.launcher] in
                guard let window = await launcher.launch(app, activate: !staysInBackground), !Task.isCancelled else { return }
                self?.finish(window, inNewWindow: inNewWindow)
            }
        }
    }

    private func finish(_ window: RemoteDesktopWindowSummary, inNewWindow: Bool) {
        dismiss()
        (inNewWindow ? actions.onOpenInNewWindow ?? actions.onPick : actions.onPick)(window)
    }

    func dismiss() {
        // 收起会再触发一次 `resignKey`。
        guard let keyMonitor else { return }
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
        if Self.current === self { Self.current = nil }
        launchTask?.cancel()
        model.stop()
        orderOut(nil)
        actions.onDismiss()
    }
}
