import AppKit
import SwiftUI
import UDesignKit

/// 历史会话的列表：顶上搜索框、「＋」、菜单，下面按组列出来（`AgentHistoryListTable`），最底下账号额度。
/// 还挂在 SwiftUI 里的地方（测试、画廊）用它，内容是 `AgentHistoryListPage`。
struct AgentHistorySessionList: View {
    let history: AgentHistoryModel
    var newSession: AgentHistoryNewSession? = nil
    var reveal: AgentHistoryReveal? = nil
    var running: AgentHistoryRunning? = nil
    var onCollapse: (() -> Void)? = nil
    var onResume: ((AgentHistorySessionFile) -> Void)? = nil
    var onNewConsole: (() -> Void)? = nil

    @Environment(\.preferencesStore) private var store

    var body: some View {
        AppKitHost {
            AgentHistoryListPage(history: history, store: store, newSession: newSession, reveal: { [reveal] in reveal }, running: running, showsDivider: true, onCollapse: onCollapse, onResume: onResume,
                                 topSection: nil, onNewConsole: onNewConsole)
        }
        .id(ObjectIdentifier(history))
    }
}

/// 会话列表顶部的尺寸。
enum AgentHistorySessionListMetrics {
    /// 顶上那一行控件的高度（搜索框的高度）。
    static let controlRowHeight: CGFloat = 32
    static let headerVerticalPadding: CGFloat = 6
    /// 列表顶部那一行的高度（不算分隔线）。Code 标签页右边跑着的会话顶上那一条与它等高，中间的竖线上下贯通。
    static let headerHeight: CGFloat = controlRowHeight + headerVerticalPadding * 2
}

/// 界面画廊与测试用：列表里的行一开始就当作鼠标悬在上面（悬停拍不到）。App 里始终为 none。
enum AgentHistoryRowActionsCatalog {
    enum Hover { case none, runs, all }
    static var hover = Hover.none

    static func hovers(isRun: Bool) -> Bool {
        switch hover {
        case .none: false
        case .runs: isRun
        case .all: true
        }
    }
}

final class AgentHistoryListPage: SettingsSectionView {
    private let history: AgentHistoryModel
    private let grouping: Preference<AgentHistoryGrouping>
    private let shownTools: Preference<String>
    private let newSession: AgentHistoryNewSession?
    private let onCollapse: (() -> Void)?
    private let onNewConsole: (() -> Void)?
    private let renaming = AgentHistoryRenaming()

    /// 只有一种工具时没有「工具」这种分组：存的是它就按默认的来。
    private var effectiveGrouping: AgentHistoryGrouping { AgentHistoryListPreferences.effectiveGrouping(grouping.value.rawValue, isMultiTool: history.isMultiTool) }

    init(history: AgentHistoryModel, store: UserDefaults, newSession: AgentHistoryNewSession?, reveal: @escaping () -> AgentHistoryReveal?, running: AgentHistoryRunning?, showsDivider: Bool,
         onCollapse: (() -> Void)?, onResume: ((AgentHistorySessionFile) -> Void)?, topSection: NSView?, onNewConsole: (() -> Void)?) {
        self.history = history
        self.newSession = newSession
        self.onCollapse = onCollapse
        self.onNewConsole = onNewConsole
        grouping = Preference(DefaultsKey.agentHistoryGrouping, default: .default, store: store)
        shownTools = Preference(DefaultsKey.agentHistoryShownTools, default: "", store: store)
        super.init()

        let table = AgentHistoryListTable(history: history, running: running, grouping: { [weak self] in self?.effectiveGrouping ?? .default }, reveal: reveal, renaming: renaming,
                                          onResume: onResume, onDelete: { [weak self] in self?.confirmDelete($0) })
        // 列表一直挂着，搜索结果换上来时只是藏起来：清空搜索后选中的会话、滚动位置都还在。
        let list = UDDialogStack.group([table, AgentHistoryAccountLimitsView(history: history)], spacing: 0)
        let notice = PageSlot(), search = PageSlot(), area = NSView()
        for view in [list, notice, search] as [NSView] { area.fill(with: view) }
        for view in [area, table] as [NSView] { view.setContentHuggingPriority(.init(1), for: .vertical) }
        let top = topSection.map { UDDialogStack.group([$0], spacing: 0) }
        let rows: [NSView?] = [header(), showsDivider ? FillView.hairline() : nil, top, area]
        fill(with: UDDialogStack.group(rows.compactMap { $0 }, spacing: 0))

        observe(distinct: { State(history, hasRuns: running?.rows().isEmpty == false) }, apply: { [weak self] state in
            notice.show(state.view(tools: history.configuredTools) { self?.reload() })
            list.isHidden = state != .list
        })
        observe(distinct: { history.search != nil }, apply: { isSearching in
            top?.isHidden = isSearching
            for view in [list, notice] as [NSView] {
                view.alphaValue = isSearching ? 0 : 1
                view.setAccessibilityHidden(isSearching)
            }
            search.show(isSearching ? AgentHistorySearchList(history: history) : nil)
        })
        observe { [weak self] in
            guard let self else { return }
            history.setShownTools(AgentHistoryListPreferences.decodeTools(shownTools.value))
        }
        // 别的窗口改了置顶：新置顶的那几个先读出来。
        observe(distinct: { history.pins?.keys ?? [] }, apply: { _ in history.readPinnedMetadata() })
        observe(distinct: { [renaming] in renaming.failure }, apply: { [weak self, renaming] failure in
            guard let failure else { return }
            renaming.failure = nil
            self?.explain(AgentHistoryText.renameFailedTitle, failure)
        })
        // 露着时隔几秒读一次主机上在跑的会话、隔一会儿重列；关了、最小化、App 藏起来就停。
        addSubview(WindowPresenceView { history.setListVisible($0) })
    }

    private func reload() { Task { [history] in await history.reload() } }

    // MARK: - 列表区的几种样子

    private enum State: Equatable {
        case loading, none, filtered(hidden: Int), failed(String), list

        init(_ history: AgentHistoryModel, hasRuns: Bool) {
            switch history.phase {
            case .loading: self = .loading
            case .empty: self = .none
            case .failed(let message): self = .failed(message)
            case .ready:
                let isEmpty = history.visibleFiles.isEmpty && history.pinnedFiles.isEmpty && !hasRuns
                // 还在列目录，或者读过的那几份都不用列、后面还有没读的：接着等，别急着说「没有」。
                self = !isEmpty ? .list : history.isListing || history.hasMore ? .loading : .filtered(hidden: history.hiddenCount)
            }
        }

        @MainActor
        func view(tools: [AgentHistoryTool], retry: @escaping () -> Void) -> NSView? {
            switch self {
            case .loading: RemoteMacProgress(String(localized: "正在读取会话列表…"))
            case .none: EmptyStateView(symbol: "tray", title: String(localized: "没有历史会话"), message: AgentHistoryText.noHistoryDetail(tools: tools))
            case .filtered(let hidden): EmptyStateView(symbol: "tray", title: String(localized: "没有命令行会话"), message: AgentHistoryText.emptyListDetail(hidden: hidden))
            case .failed(let message): EmptyStateView(symbol: "exclamationmark.triangle", title: String(localized: "无法读取会话列表"), message: message, action: UDButtonView(String(localized: "重试"), onPress: retry))
            case .list: nil
            }
        }
    }

    // MARK: - 顶上那一行

    /// 只留三样：搜索框、「＋」、菜单。刷新、收起侧栏不常用，收进菜单，搜索框拿到这些宽度。
    private func header() -> NSView {
        // 不写占位文字：侧栏窄，放大镜就够说明；读屏照旧读得出这是什么框。
        let search = UDSearchFieldView(text: history.searchText, placeholder: "", showsHotkeyChip: false) { [history] in history.searchText = $0 }
        search.onSubmit = { [history] in history.submitSearch() }
        search.toolTip = AgentHistoryText.searchHelp
        search.setAccessibilityLabel(AgentHistoryText.searchPlaceholder)
        let problem = UDLabel(style: .label, color: UDNSColor.warning, yieldsWidth: true)
        observe { [history] in
            if search.text != history.searchText { search.text = history.searchText }
            FormParts.show(history.searchProblem.map(AgentHistoryText.searchProblem), in: problem)
        }
        let options = Self.iconButton("line.3.horizontal.decrease", String(localized: "分组与显示"))
        let menu = UDDropdownMenu(width: 200, head: String(localized: "分组方式", comment: "历史会话列表菜单：按什么分组"), alignment: .trailing) { [weak self] in self?.optionItems ?? [] }
        options.onPress = { [weak options] in options.map(menu.toggle(from:)) }
        let row = UDDialogStack.row([search, newSession.map(newSessionButton), options].compactMap { $0 }, spacing: 2)
        row.setCustomSpacing(6, after: search)
        let box = NSView()
        box.fill(with: UDDialogStack.group([row.pinned(height: AgentHistorySessionListMetrics.controlRowHeight), problem], spacing: 4),
                 insets: NSEdgeInsets(top: AgentHistorySessionListMetrics.headerVerticalPadding, left: 10, bottom: AgentHistorySessionListMetrics.headerVerticalPadding, right: 10))
        return box
    }

    static func iconButton(_ symbol: String, _ help: String) -> UDIconButtonView {
        let button = UDIconButtonView(systemImage: symbol, side: 26, accessibilityName: help)
        button.toolTip = help
        return button
    }

    /// 「＋」：Code 标签页里叫出右边的起始页（在那里选目录、选工具）；独立的历史窗口里能新开的工具不止一种时先选工具，
    /// 只有一种就直接开。
    private func newSessionButton(_ newSession: AgentHistoryNewSession) -> NSView {
        let button = Self.iconButton("plus", AgentHistoryText.newSession)
        if let present = newSession.present {
            button.onPress = present
            return button
        }
        let start = { [history] (tool: AgentHistoryTool, directory: String) in
            guard let command = history.newSessionCommand(tool: tool, directory: directory) else { return }
            newSession.start(tool, command, directory)
        }
        let menu = UDDropdownMenu(width: 200, head: newSession.directory.map(AgentHistoryText.newSessionTitle), alignment: .trailing) { [history] in
            history.newSessionTools(directory: newSession.directory).map { tool in UDMenuItem(label: tool.displayName) { newSession.directory.map { start(tool, $0) } } }
        }
        button.onPress = { [weak button, history] in
            let tools = history.newSessionTools(directory: newSession.directory)
            guard let button, let directory = newSession.directory, let first = tools.first else { return }
            if tools.count > 1 { menu.toggle(from: button) } else { start(first, directory) }
        }
        observe { [history] in
            let isEmpty = history.newSessionTools(directory: newSession.directory).isEmpty
            button.isEnabled = !isEmpty
            button.toolTip = isEmpty && newSession.directory != nil ? String(localized: "这台主机上的编码工具都不能在终端里新开会话") : AgentHistoryText.newSessionHelp(directory: newSession.directory)
        }
        return button
    }

    /// 分组方式、只看哪几种工具、恢复默认、刷新、收起侧栏。菜单只有顶上一个标题：「分组方式」写在那里，「显示」那一段用分隔线隔开。
    private var optionItems: [UDMenuItem] {
        let current = effectiveGrouping
        var items = AgentHistoryListPreferences.groupingChoices(isMultiTool: history.isMultiTool).map { choice in
            UDMenuItem(label: AgentHistoryText.groupingName(choice), checked: choice == current) { [grouping] in grouping.value = choice }
        }
        if history.isMultiTool {
            items.append(.divider())
            let effective = history.effectiveTools
            for tool in history.availableTools {
                // 只剩这一种勾着时点了不变（`toggling` 不许一种都不勾）。
                items.append(UDMenuItem(label: tool.displayName, checked: effective.contains(tool)) { [history, shownTools] in
                    shownTools.value = AgentHistoryListPreferences.encodeTools(AgentHistoryListing.toggling(tool, shown: history.shownTools, available: history.availableTools))
                })
            }
        }
        // 只管分组方式与「显示」，不清置顶。
        items += [.divider(), UDMenuItem(label: String(localized: "恢复默认")) { [grouping, shownTools] in
            grouping.value = .default
            shownTools.value = ""
        }]
        if let onNewConsole { items += [.divider(), UDMenuItem(label: String(localized: "新建控制台…"), action: onNewConsole)] }
        items += [.divider(), UDMenuItem(label: String(localized: "刷新")) { [weak self] in self?.reload() }]
        if let onCollapse { items.append(UDMenuItem(label: String(localized: "收起侧栏", comment: "Code 标签页：收起左边的会话列表"), action: onCollapse)) }
        return items
    }

    // MARK: - 删除

    private func confirmDelete(_ file: AgentHistorySessionFile) {
        let title = AgentHistoryText.sessionTitle(file, metadata: history.metadata[file.path])
        confirm(AgentHistoryText.deleteConfirmTitle, AgentHistoryText.deleteConfirmMessage(title: title), action: AgentHistoryText.deleteConfirmButton, destructive: true) { [weak self, history] in
            Task {
                do {
                    try await history.delete(file)
                } catch {
                    self?.explain(AgentHistoryText.deleteFailedTitle, FriendlyError.describe(error))
                }
            }
        }
    }
}

/// 看得见时报 true：在窗口里、窗口没最小化、App 没隐藏。被别的窗口挡住也算看得见。
final class WindowPresenceView: NSView {
    private let onChange: (Bool) -> Void
    private var isPresent: Bool?

    init(_ onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
        let center = NotificationCenter.default
        for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            center.addObserver(self, selector: #selector(update), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        update()
    }

    @objc private func update() {
        let next = window.map { !$0.isMiniaturized && !NSApp.isHidden } ?? false
        guard next != isPresent, next || isPresent != nil else { return }
        isPresent = next
        onChange(next)
    }
}
