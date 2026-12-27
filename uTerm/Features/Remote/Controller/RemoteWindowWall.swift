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
    private(set) var thumbnails: [UInt32: Image] = [:]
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
            for (id, data) in found { thumbnails[id] = Image(remoteImage: data) }
        }
    }
}

/// 在窗口墙上选了之后做什么，以及墙上要不要摆远程桌面窗口的那几样。
struct RemoteWindowWallActions {
    /// 从远程桌面窗口里打开时，它此刻看着的是什么。
    enum Current: Equatable { case screen, window(UInt32) }

    struct Option: Identifiable {
        let id: String
        let title: LocalizedStringKey
        let detail: LocalizedStringKey
        let isOn: Binding<Bool>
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

struct RemoteWindowWall: View {
    @Bindable var model: RemoteWindowWallModel
    /// 墙里能用的宽。
    let width: CGFloat
    let maxHeight: CGFloat
    let actions: RemoteWindowWallActions
    /// 选了一格；true = 另开一扇窗口看。
    let onChoose: (RemoteWindowWallModel.Item, Bool) -> Void
    let onOpenScreen: () -> Void
    let onHeight: (CGFloat) -> Void
    @State private var focusesSearch = false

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

    var body: some View {
        let content = model.content
        let metrics = Self.metrics(content, total: model.windows.count, width: width)
        let launching = model.launcher.launching
        let note = launching == nil && !metrics.items.isEmpty ? model.launcher.note : nil
        let noteHeight = note == nil ? 0 : Self.noteHeight
        let bodyHeight: CGFloat = launching != nil ? 190 : metrics.items.isEmpty ? 96
            : min(metrics.height, maxHeight - Self.headerHeight - noteHeight - Self.padding * 2)
        VStack(spacing: 0) {
            header
            if let launching {
                waiting(launching).frame(height: bodyHeight)
            } else if metrics.items.isEmpty {
                empty.frame(height: bodyHeight)
            } else {
                wall(content, metrics, scrolls: metrics.height > bodyHeight).frame(height: bodyHeight)
            }
            if let note {
                Text(verbatim: note).font(.system(size: 12)).foregroundStyle(UD.text2).lineLimit(1).truncationMode(.tail)
                    .frame(height: noteHeight, alignment: .bottom)
            }
        }
        .padding(Self.padding)
        .frame(width: width)
        .background {
            RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.regularMaterial)
            RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(UD.border, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .background { RemoteWindowWallShadow() }
        .padding(ControlScreenGrantIndicatorView.shadowInsets)
        .task {
            // 等墙进了窗口再要焦点：建的时候就要会丢。
            await Task.yield()
            focusesSearch = true
        }
        .onChange(of: Self.headerHeight + bodyHeight + noteHeight, initial: true) { _, height in onHeight(height + Self.padding * 2) }
    }

    /// 搜索框一直在正中、打开就能直接打字；两边的东西不论有没有、多宽，都不把它挤偏。
    private var header: some View {
        ZStack {
            HStack(spacing: 8) {
                if let current = actions.current {
                    UDButton(title: String(localized: "整个屏幕"), style: current == .screen ? .primary : .secondary,
                             systemImage: "display", action: onOpenScreen)
                }
                Spacer(minLength: 8)
                ForEach(actions.options) { option in
                    Toggle(isOn: option.isOn) { Text(option.title).font(.system(size: 12.5)).foregroundStyle(UD.text2) }
                        .toggleStyle(.checkbox)
                        .help(Text(option.detail))
                }
            }
            HStack(spacing: 8) {
                Color.clear.frame(width: 28, height: 1)
                UDSearchField(text: $model.query, placeholder: String(localized: "搜索 App 或窗口"), autoFocus: focusesSearch, showsHotkeyChip: false)
                    .frame(width: min(380, width * 0.4))
                UDIconButton(systemImage: "arrow.clockwise", label: Text("刷新")) { model.reload() }
                    .disabled(model.loading)
                    .help(Text("刷新"))
            }
        }
        .frame(height: Self.headerHeight, alignment: .top)
    }

    private func wall(_ content: RemoteWindowWallContent, _ metrics: Metrics, scrolls: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // 露出来的行才建：App 可能上百个，图标跟着露出来的要。
                LazyVStack(spacing: Self.spacing) {
                    ForEach(metrics.rows.map { (id: metrics.items[$0[0]], cells: $0) }, id: \.id) { row in
                        HStack(alignment: .top, spacing: Self.spacing) {
                            ForEach(row.cells, id: \.self) { index in
                                if index < content.windows.count {
                                    cell(content.windows[index], width: metrics.widths[index] - Self.cellPadding * 2, height: metrics.thumbnailHeight)
                                } else {
                                    tile(content.apps[index - content.windows.count])
                                }
                            }
                        }
                        .padding(.top, row.cells == metrics.appRows.first && !metrics.windowRows.isEmpty ? Self.sectionGap : 0)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(scrolls ? .automatic : .hidden)
            .scrollDisabled(!scrolls)
            .onChange(of: model.scrollTarget) { _, target in
                if let row = target.flatMap(metrics.row) { proxy.scrollTo(row) }
            }
        }
    }

    /// 等那台 Mac 把窗口拿出来：快的不到一秒，大 App 十几秒。
    private func waiting(_ app: RemoteDesktopApp) -> some View {
        VStack(spacing: 14) {
            if let icon = model.launcher.icons[app.id] {
                icon.resizable().interpolation(.high).frame(width: 56, height: 56).accessibilityHidden(true)
            }
            Text("正在打开 \(app.name)…").font(.system(size: 13.5, weight: .medium)).foregroundStyle(UD.text).lineLimit(1)
            UDIndeterminateBar().frame(width: 160)
            UDButton(title: String(localized: "取消"), style: .secondary) { model.launcher.cancelLaunch() }
        }
    }

    @ViewBuilder private var empty: some View {
        if model.loading || model.launcher.isLoading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                (model.loading ? Text("正在读取窗口…") : Text("正在读取 App…")).font(.system(size: 13)).foregroundStyle(UD.text3)
            }
        } else {
            VStack(spacing: 10) {
                Text(model.query.isEmpty ? model.note ?? String(localized: "没有可单独查看的窗口")
                                         : String(localized: "没有匹配「\(model.query)」的结果"))
                    .font(.system(size: 13))
                    .foregroundStyle(UD.text3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if actions.current == nil, model.query.isEmpty {
                    UDButton(title: String(localized: "整个屏幕"), style: .secondary, systemImage: "display", action: onOpenScreen)
                }
            }
        }
    }

    private func cell(_ window: RemoteDesktopWindowSummary, width: CGFloat, height: CGFloat) -> some View {
        let item = RemoteWindowWallModel.Item.window(window.id)
        let selected = model.selection == item
        let opensSeparately = selected && actions.onOpenInNewWindow != nil
        return Button {
            onChoose(item, false)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    RemoteDesktopWindowIconView(image: model.icons[window.app], side: 18)
                    Text(verbatim: window.menuTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(UD.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if actions.current == .window(window.id) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(UD.accentInk)
                            .accessibilityLabel(Text("正在查看"))
                    }
                    Spacer(minLength: opensSeparately ? 22 : 0)
                }
                .frame(width: width, height: Self.titleHeight)
                thumbnail(window, width: width, height: height)
            }
            .padding(Self.cellPadding)
            .background { highlight(selected) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .overlay(alignment: .topTrailing) {
            if opensSeparately {
                UDIconButton(systemImage: "arrow.up.right.square", size: Self.titleHeight, label: Text("在新窗口中打开")) { onChoose(item, true) }
                    .help(Text("在新窗口中打开"))
                    .padding(Self.cellPadding)
            }
        }
        .onHover { if $0 { model.hover(item) } }
        .accessibilityLabel(Text(verbatim: window.title.isEmpty ? window.app : "\(window.title), \(window.app)"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// 没有窗口的 App：大图标，在跑的底下有个点（和程序坞一样）。
    private func tile(_ app: RemoteDesktopApp) -> some View {
        let item = RemoteWindowWallModel.Item.app(app.id)
        let selected = model.selection == item
        return Button {
            onChoose(item, false)
        } label: {
            VStack(spacing: 6) {
                Group {
                    if let icon = model.launcher.icons[app.id] {
                        icon.resizable().interpolation(.high)
                    } else {
                        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.06)).padding(5)
                    }
                }
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
                Text(verbatim: app.name)
                    .font(.system(size: 12))
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Circle().fill(app.running ? UD.text3 : .clear).frame(width: 4, height: 4)
            }
            .padding(.horizontal, 6)
            .frame(width: Self.appTile.width, height: Self.appTile.height)
            .background { highlight(selected) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .onHover { if $0 { model.hover(item) } }
        .onAppear { model.launcher.needIcon(app) }
        .help(Text(verbatim: app.name))
        .accessibilityLabel(Text(verbatim: app.name))
        .accessibilityValue(app.running ? Text("运行中") : Text("未运行"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func highlight(_ selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(selected ? UD.accentTint : .clear)
        RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(selected ? UD.accentLine : .clear, lineWidth: 2)
    }

    @ViewBuilder
    private func thumbnail(_ window: RemoteDesktopWindowSummary, width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            if let image = model.thumbnails[window.id] {
                image.resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .shadow(color: .black.opacity(0.22), radius: 5, y: 2)
            } else {
                // 缩略图还没到（或那台 Mac 给不了）：先放图标占着。
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06))
                RemoteDesktopWindowIconView(image: model.icons[window.app], side: min(64, height * 0.4))
            }
        }
        .frame(width: width, height: height)
    }
}

/// 墙的阴影，和提示框同一档。材质是半透明的：阴影只留在外面，不垫在底下把它压暗。
private struct RemoteWindowWallShadow: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        // 投影的那块缩 1，挖空时圆角的抗锯齿边上才不留黑线。
        shape.inset(by: 1).fill(.black)
            .shadow(color: .black.opacity(RemoteOverlayShadow.opacity), radius: RemoteOverlayShadow.radius, y: RemoteOverlayShadow.offset)
            .overlay { shape.fill(.black).blendMode(.destinationOut) }
            .padding(ControlScreenGrantIndicatorView.shadowInsets)
            .compositingGroup()
            .padding(ControlScreenGrantIndicatorView.shadowInsets.negated)
            .allowsHitTesting(false)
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
        // 系统的窗口阴影沿轮廓自带一圈深色的线，边框显得很重：阴影在墙里自己画。
        hasShadow = false
        level = .floating
        animationBehavior = .utilityWindow
        contentView = NSHostingView(rootView: RemoteWindowWall(
            model: model, width: wallWidth, maxHeight: (visible.height * 0.86).rounded(), actions: actions,
            onChoose: { [weak self] in self?.choose($0, inNewWindow: $1) },
            onOpenScreen: { [weak self] in
                self?.dismiss()
                actions.onOpenScreen()
            },
            onHeight: { [weak self] in self?.fit(height: $0, in: visible) }))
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
        return NSRect(x: wall.minX - insets.left, y: wall.minY - insets.bottom,
                      width: wall.width + insets.left + insets.right, height: wall.height + insets.top + insets.bottom)
    }

    /// 点在阴影上等于点在墙外面。
    override func sendEvent(_ event: NSEvent) {
        let insets = RemoteOverlayShadow.insets
        let wall = NSRect(x: insets.left, y: insets.bottom, width: frame.width - insets.left - insets.right,
                          height: frame.height - insets.top - insets.bottom)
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

private extension EdgeInsets {
    var negated: EdgeInsets { EdgeInsets(top: -top, leading: -leading, bottom: -bottom, trailing: -trailing) }
}
