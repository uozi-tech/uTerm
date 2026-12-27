import AppKit
import SwiftUI
import UDesignKit

/// 欢迎窗口里的「Provider」：各个 Provider 给这台设备列出的目标。
struct ProviderPane: View {
    @Environment(ProviderDirectory.self) private var directory
    @Environment(ProviderEnrollment.self) private var enrollment: ProviderEnrollment?

    var body: some View {
        AppKitHost { ProviderPage(directory: directory, enrollment: enrollment) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(UD.panel)
            // 目录自己按间隔限流（协议第 4 节：至多每 60 秒一次）。
            .task { await directory.refresh() }
    }
}

/// 一个 Provider 一段，一个目标一张卡片。
/// 点卡片打开它的第一个入口（有画面开屏幕窗口，没有画面开终端，再没有开文件，见 `ProviderTarget.entryPoints`），
/// 终端、文件另在卡片尾部各有一个图标按钮，右键菜单列出全部入口。终端是终端窗口里的一个标签，文件一扇窗口。
/// 添加、重新授权、移除 Provider 在齿轮后面的管理面板里（`ProviderSettingsGroup`）。
private final class ProviderPage: SettingsSectionView {
    @MainActor @Observable
    fileprivate final class State {
        var isRefreshing = false
        /// 一行放几张卡片，跟着宽度变。
        var columns = 1
    }

    fileprivate enum Line {
        case title(ProviderDirectory.Section, problem: String?), kind(String), note(String), cards([ProviderDirectory.Row], columns: Int)
    }

    private let directory: ProviderDirectory
    private let enrollment: ProviderEnrollment?
    private let openWindow = AppWindowOpener()
    private let state = State()
    private weak var managing: RemoteManageSheet?

    init(directory: ProviderDirectory, enrollment: ProviderEnrollment?) {
        self.directory = directory
        self.enrollment = enrollment
        super.init()
        let content = UDDialogStack.group([header(), list()], spacing: 0), empty = emptyState()
        fill(with: UDDialogStack.group([content, empty], spacing: 0))
        observe {
            content.isHidden = directory.accounts.isEmpty
            empty.isHidden = !directory.accounts.isEmpty
        }
        on(NSApplication.didBecomeActiveNotification) { Task { await directory.refresh() } }
        // 从链接或命令行来的添加：确认与核对码都在管理面板里，替用户打开它。
        observe({ enrollment?.needsAttention == true }, apply: { [weak self] in if $0 { self?.manage() } })
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            if let self, enrollment?.needsAttention == true { manage() }
        }
    }

    override func layout() {
        super.layout()
        let columns = ProviderCardsLine.columns(width: bounds.width)
        if columns != state.columns { state.columns = columns }
    }

    // MARK: - 列表

    private func header() -> NSView {
        let title = SlotView()
        title.setHuggingPriority(.init(1), for: .horizontal)
        // 只有一个 Provider 时名字就放在这一行，下面不再重复一遍。
        observe({ [weak self] in self?.directory.sections.count == 1 ? self?.directory.sections.first.map { ($0, self?.problem($0)) } : nil }, apply: { sole in
            guard let (section, problem) = sole else {
                title.show(UDLabel(String(localized: "Provider", comment: "设置分组：提供远程目标的服务"), style: FormParts.sectionTitle, color: UDNSColor.text3, lines: 1, yieldsWidth: true))
                return
            }
            let view = ProviderTitle()
            view.show(section, problem: problem)
            title.show(view)
        })
        func button(_ symbol: String, _ name: String, _ action: @escaping () -> Void) -> UDIconButtonView {
            let button = UDIconButtonView(systemImage: symbol, accessibilityName: name, onPress: action)
            button.toolTip = name
            return button
        }
        let refresh = UDRefreshButtonView(accessibilityName: String(localized: "刷新列表")) { [weak self] in self?.refresh() }
        refresh.toolTip = String(localized: "刷新列表")
        observe { [state] in refresh.isRefreshing = state.isRefreshing }
        let bar = NSView().pinned(height: 44)
        bar.fill(with: UDDialogStack.row([
            title, refresh, button("plus", String(localized: "添加 Provider")) { [weak self] in self?.manage(adding: true) },
            button("gearshape", String(localized: "管理 Provider")) { [weak self] in self?.manage() },
        ], spacing: 8), insets: NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16))
        return bar
    }

    private func list() -> NSView {
        let table = VariedListTable<Line, ProviderLineView>(insets: NSEdgeInsets(top: 0, left: 0, bottom: 16, right: 0), height: {
            switch $0 {
            case .title: 40
            case .kind: 30
            case .note: 28
            case .cards: ProviderCardsLine.cardHeight + ProviderCardsLine.spacing
            }
        }, make: { [weak self] in
            let line = ProviderLineView()
            line.cards.onOpen = { self?.open($0, $1) }
            line.cards.menuItems = { self?.menuItems($0) ?? [] }
            return line
        }, configure: { $0.show($1) })
        observe({ [weak self] in self?.lines ?? [] }, apply: { table.show($0) })
        return table
    }

    private var lines: [Line] {
        let sections = directory.sections, columns = state.columns
        return sections.flatMap { section -> [Line] in
            let title: [Line] = sections.count > 1 ? [.title(section, problem: problem(section))] : []
            guard !section.rows.isEmpty else { return title + [.note(String(localized: "此 Provider 未向这台设备提供目标。"))] }
            let groups = ProviderTargetGroup.groups(of: section.rows)
            return title + groups.flatMap { group -> [Line] in
                // 只有一种目标时图标已经说明白了，不另加标题。
                (groups.count > 1 ? [.kind("\(group.title)  \(group.rows.count)")] : []) + stride(from: 0, to: group.rows.count, by: columns).map {
                    .cards(Array(group.rows[$0..<min($0 + columns, group.rows.count)]), columns: columns)
                }
            }
        }
    }

    private func problem(_ section: ProviderDirectory.Section) -> String? {
        directory.problems[section.account.id] ?? (section.unreachable ? String(localized: "无法连接此 Provider，显示的是上次获取的目标。") : nil)
    }

    private func menuItems(_ row: ProviderDirectory.Row) -> [NSMenuItem] {
        var items = row.target.entryPoints.map { entry in
            NSMenuItem.run(entry.actionTitle, symbol: entry.systemImage, isEnabled: row.offers(entry)) { [weak self] in self?.open(row, entry) }
        }
        if !items.isEmpty { items.append(.separator()) }
        // 命令行的 `run --sudo` 走命令通道：没有它的目标不给这一项。
        if row.target.has(.exec) {
            items.append(.run(String(localized: "命令行自动 sudo…"), symbol: "lock.shield") { [weak self] in
                guard let self else { return }
                ProviderSudoForm(directory: directory, scope: .target(row)).present(on: window)
            })
        }
        items.append(.run(String(localized: "刷新列表")) { [weak self] in self?.refresh() })
        return items
    }

    private func emptyState() -> NSView {
        let notice = UDLabel(ProviderCopy.trustNotice, style: .note, color: UDNSColor.text3, yieldsWidth: true)
        notice.alignment = .center
        let docs = UDButtonView(String(localized: "查看协议文档"), style: .link) { NSWorkspace.shared.open(ProviderCopy.protocolDocURL) }
        let action = NSStackView(views: [notice, UDButtonView(String(localized: "添加 Provider…"), systemImage: "plus") { [weak self] in self?.manage(adding: true) }, docs])
        action.orientation = .vertical
        action.spacing = 12
        return EmptyStateView(symbol: "server.rack", title: String(localized: "还没有添加 Provider"),
                              message: String(localized: "添加 Provider 后，可打开它提供的 Mac、iOS 虚拟机与主机的屏幕、终端和文件。"), action: action)
    }

    // MARK: - 动作

    private func refresh() {
        guard !state.isRefreshing else { return }
        state.isRefreshing = true
        Task { [directory, state] in
            await directory.refresh(force: true)
            state.isRefreshing = false
        }
    }

    /// `entry` 为 nil 是点了卡片：开第一个入口。打开前的本机验证：屏幕、文件在各自的窗口里验，终端在这里验
    ///（标签开进已有的终端窗口，没有单独的窗口可以先打开）。
    private func open(_ row: ProviderDirectory.Row, _ entry: ProviderEntryPoint?) {
        guard let entry = entry ?? row.primaryEntry, row.offers(entry) else { return }
        switch entry {
        case .screen: openWindow(value: ProviderViewerWindowID(rowID: row.id))
        case .terminal:
            Task { [directory, openWindow] in
                guard await directory.confirmOpening(row.target, for: .terminal) else { return }
                TerminalWindowRouter.shared.openTab(serverID: row.hostID) { openWindow(value: $0) }
            }
        case .files: openWindow(value: ProviderFilesWindowID(hostID: row.hostID))
        }
    }

    private func manage(adding: Bool = false) {
        guard let enrollment, let window, managing == nil, window.attachedSheet == nil else { return }
        let sheet = RemoteManageSheet(title: String(localized: "管理 Provider"), content: ProviderSettingsGroup(directory: directory, enrollment: enrollment, startsAdding: adding))
        managing = sheet
        sheet.present(on: window)
    }
}

/// 同一个 Provider 的目标按种类分开排：Mac 一组、iOS 虚拟机一组、不认识的放最后。组内顺序跟着 Provider。
struct ProviderTargetGroup: Identifiable {
    let kind: ProviderTargetKind?
    let rows: [ProviderDirectory.Row]

    var id: String { kind?.rawValue ?? "" }

    var title: String {
        switch kind {
        case .mac: "Mac"
        case .host: String(localized: "主机")
        case .iosVM: String(localized: "iOS 虚拟机", comment: "Provider 目标的种类")
        case nil: String(localized: "其他", comment: "Provider 目标的种类：这个版本不认识的")
        }
    }

    static func groups(of rows: [ProviderDirectory.Row]) -> [ProviderTargetGroup] {
        [ProviderTargetKind.mac, .iosVM, .host, nil].compactMap { kind in
            let matching = rows.filter { $0.target.knownKind == kind }
            return matching.isEmpty ? nil : ProviderTargetGroup(kind: kind, rows: matching)
        }
    }
}

/// Provider 的名字；连不上时带一个警示符号，悬停看原因。
private final class ProviderTitle: NSView {
    private let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .semibold), lines: 1)
    private let warning = UDSymbolView("exclamationmark.triangle.fill", size: 11, color: UDNSColor.caution)

    init() {
        super.init(frame: .zero)
        fill(with: UDDialogStack.row([name, warning, UDDialogStack.spacer()], spacing: 6))
        name.markAsHeading()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ section: ProviderDirectory.Section, problem: String?) {
        name.text = section.account.name
        warning.isHidden = problem == nil
        warning.toolTip = problem
        name.setAccessibilityHelp(problem)
    }
}

/// 列表里的一行：Provider 的名字、一类目标的小标题、一句说明，或并排的几张卡片。
private final class ProviderLineView: NSView {
    let cards = ProviderCardsLine()
    private let title = ProviderTitle()
    private let label = UDLabel(lines: 1, yieldsWidth: true)

    init() {
        super.init(frame: .zero)
        let inset: CGFloat = 16
        fill(with: cards, insets: NSEdgeInsets(top: 0, left: inset, bottom: ProviderCardsLine.spacing, right: inset))
        for (view, bottom) in [(title, CGFloat(8)), (label, 6)] as [(NSView, CGFloat)] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset), view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
                                         view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottom)])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ line: ProviderPage.Line) {
        title.isHidden = true
        label.isHidden = true
        cards.isHidden = true
        switch line {
        case .title(let section, let problem):
            title.isHidden = false
            title.show(section, problem: problem)
        case .kind(let text), .note(let text):
            label.isHidden = false
            label.text = text
            if case .kind = line {
                label.style = FormParts.sectionTitle
                label.color = UDNSColor.text3
            } else {
                label.style = .note
                label.color = UDNSColor.text2
            }
        case .cards(let rows, let columns):
            cards.isHidden = false
            cards.show(rows, columns: columns)
        }
    }
}

/// 等宽并排的几张卡片。
private final class ProviderCardsLine: NSView {
    static let cardHeight: CGFloat = 58, spacing: CGFloat = 8
    /// 最窄也放得下「型号 · 系统版本」那一行（如「Mac16,10 · macOS 27.2.1」）。
    private static let minimumWidth: CGFloat = 232, maximumWidth: CGFloat = 360

    var onOpen: ((ProviderDirectory.Row, ProviderEntryPoint?) -> Void)?
    var menuItems: ((ProviderDirectory.Row) -> [NSMenuItem])?
    private var cards: [ProviderTargetCard] = []
    private var columns = 1

    static func columns(width: CGFloat) -> Int { max(1, Int((width - 32 + spacing) / (minimumWidth + spacing))) }

    func show(_ rows: [ProviderDirectory.Row], columns: Int) {
        self.columns = columns
        while cards.count < rows.count {
            let card = ProviderTargetCard()
            card.onOpen = { [weak self] in self?.onOpen?($0, $1) }
            card.menuItems = { [weak self] in self?.menuItems?($0) ?? [] }
            cards.append(card)
            addSubview(card)
        }
        for (index, card) in cards.enumerated() {
            card.isHidden = index >= rows.count
            if index < rows.count { card.show(rows[index]) }
        }
        needsLayout = true
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = min(Self.maximumWidth, (bounds.width - Self.spacing * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
        for (index, card) in cards.enumerated() {
            let x = CGFloat(index) * (width + Self.spacing)
            card.frame = NSRect(x: userInterfaceLayoutDirection == .rightToLeft ? bounds.width - x - width : x, y: 0, width: width, height: bounds.height)
        }
    }
}

/// 一个目标的卡片：头像与「我的 Mac」「主机」同一个（圆角方块 + 右下角镂空的状态点），右边是名字与说明，
/// 尾部是终端、文件的图标按钮（有才放）。打不开的头像灰掉，点了没反应。和页面同底，细边框圈出来。
private final class ProviderTargetCard: NSView {
    /// 入口为 nil = 点了卡片本身（开第一个入口）。
    var onOpen: ((ProviderDirectory.Row, ProviderEntryPoint?) -> Void)?
    var menuItems: ((ProviderDirectory.Row) -> [NSMenuItem])?

    private let button = BorderedRow("")
    private let avatar = SymbolAvatarView(size: 32)
    private let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, yieldsWidth: true)
    private let caption = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let quick = NSStackView()
    private var entries: [ProviderEntryPoint] = []
    private var row: ProviderDirectory.Row?

    init() {
        super.init(frame: .zero)
        button.onPress = { [weak self] in
            if let self, let row { onOpen?(row, nil) }
        }
        button.radius = 10
        fill(with: button)
        quick.spacing = 0
        quick.setHuggingPriority(.required, for: .horizontal)
        // 按钮不能套在按钮里：文字和尾部按钮叠在整张卡的按钮上面，文字那块不接鼠标。
        let text = PassthroughView()
        text.fill(with: UDDialogStack.row([avatar, UDDialogStack.group([name, caption], spacing: 2)], spacing: 12))
        fill(with: UDDialogStack.row([text, quick], spacing: 4), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 8))
        for view in [name, caption] { view.setAccessibilityElement(false) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ row: ProviderDirectory.Row) {
        self.row = row
        let symbol = switch row.target.knownKind {
        case .mac: "desktopcomputer"
        case .host: "server.rack"
        case .iosVM: "iphone"
        case nil: "questionmark.square.dashed"
        }
        avatar.show(symbol, tint: row.canOpen ? UDNSColor.accentInk : UDNSColor.text4, dot: row.canOpen ? UDNSColor.success : UDNSColor.text4)
        name.text = row.target.name
        name.color = row.canOpen ? UDNSColor.text : UDNSColor.text3
        caption.text = row.cardCaption ?? ""
        caption.isHidden = caption.text.isEmpty
        // 不停用整颗按钮：「为什么打不开」还要能悬停看全文。
        button.toolTip = row.canOpen ? row.target.detail : row.status
        button.setAccessibilityLabel([row.target.name, caption.text].filter { !$0.isEmpty }.joined(separator: " "))
        // 角标是给眼睛看的：读屏靠这一句知道可不可用。
        button.setAccessibilityValue(row.status)
        guard row.quickEntries != entries else { return }
        entries = row.quickEntries
        quick.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for entry in entries {
            let open = UDIconButtonView(systemImage: entry.systemImage, side: 26, accessibilityName: entry.actionTitle) { [weak self] in
                if let self, let row = self.row { onOpen?(row, entry) }
            }
            open.toolTip = entry.actionTitle
            quick.addArrangedSubview(open)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let row, let items = menuItems?(row), !items.isEmpty else { return nil }
        let menu = NSMenu()
        menu.items = items
        return menu
    }
}
