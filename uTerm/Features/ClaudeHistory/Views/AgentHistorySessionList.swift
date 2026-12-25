import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers

// MARK: - 会话列表

/// 会话列表：顶上搜索框、「＋」新会话、分组菜单、刷新；下面按分组列（组可以折起来），搜索时换成搜索结果。
struct AgentHistorySessionList<TopSection: View>: View {
    let history: AgentHistoryModel
    var newSession: AgentHistoryNewSession?
    var reveal: AgentHistoryReveal?
    /// Code 标签页里跑着的会话：在它那份记录平常的那一行上（没有记录的在最顶上），行上是它此刻的状态。
    var running: AgentHistoryRunning?
    /// 收起侧栏（Code 标签页，放在菜单里）；nil = 菜单里不出这一项。
    var onCollapse: (() -> Void)?
    /// 继续一个会话（行的右键菜单里那一项）；nil = 菜单里不出。
    var onResume: ((AgentHistorySessionFile) -> Void)?
    /// 列表上面另挂的一块（本机 Code 标签页的「控制台」一组）。搜索时不显示。泛型槽，不用 `AnyView` 擦类型；
    /// 没有这一块的调用处走下面 `TopSection == EmptyView` 的 init。
    let topSection: TopSection
    /// 「≡」菜单里的「新建控制台…」（本机 Code 标签页）；nil = 不出。
    var onNewConsole: (() -> Void)?

    init(history: AgentHistoryModel, newSession: AgentHistoryNewSession? = nil, reveal: AgentHistoryReveal? = nil,
         running: AgentHistoryRunning? = nil, onCollapse: (() -> Void)? = nil,
         onResume: ((AgentHistorySessionFile) -> Void)? = nil,
         @ViewBuilder topSection: () -> TopSection, onNewConsole: (() -> Void)? = nil) {
        self.history = history
        self.newSession = newSession
        self.reveal = reveal
        self.running = running
        self.onCollapse = onCollapse
        self.onResume = onResume
        self.topSection = topSection()
        self.onNewConsole = onNewConsole
    }

    @AppStorage(DefaultsKey.agentHistoryGrouping) private var groupingRaw = AgentHistoryGrouping.default.rawValue
    @AppStorage(DefaultsKey.agentHistoryShownTools) private var shownToolsRaw = ""
    /// 还没定位成功的那一次请求（组还没列出来）：列表有了变化再试。
    @State private var pendingReveal: AgentHistoryReveal?
    /// 拖动置顶的状态（只在这个列表里认）。
    @State private var pinDrag = AgentHistoryPinDragModel.forList()
    /// 选中的跑着的会话那份记录还没露出来（它那一组收着、还没列到）：列表变了再试，见 `tryRevealRun`。
    @State private var pendingRunReveal: String?
    /// 点了「删除会话…」、等确认的那一份。
    @State private var pendingDelete: AgentHistorySessionFile?
    /// 右键「重命名…」：那一行原地换成输入框（共用的 `AgentHistoryRenaming`）。
    @State private var renaming = AgentHistoryRenaming()
    /// 整表一个 tracking area 的悬停跟踪器：取代逐行 `.hoverGated` / `.onHover`（见 `UAppKitBridge/RowHoverTracker.swift`）。
    @State private var rowHover = RowHoverState()
    /// 窗口内盖着浮层（命令面板等）时暂停容器级拖拽监视器，免得在浮层里拖到下面那一行。
    @Environment(\.rowClicksSuspended) private var rowClicksSuspended

    /// 只有一种工具时没有「工具」这种分组：存的是它就按默认的来。
    private var grouping: AgentHistoryGrouping {
        AgentHistoryListPreferences.effectiveGrouping(groupingRaw, isMultiTool: history.isMultiTool)
    }

    private var groupingChoices: [AgentHistoryGrouping] {
        AgentHistoryListPreferences.groupingChoices(isMultiTool: history.isMultiTool)
    }

    @Environment(\.agentHistoryHeaderDivider) private var showsHeaderDivider

    var body: some View {
        VStack(spacing: 0) {
            header
            if showsHeaderDivider { Rectangle().fill(UD.border).frame(height: 1) }
            if history.search == nil { topSection }
            // 搜索结果盖在列表上，列表一直挂着：清空搜索后选中的会话、滚动位置都还在。
            ZStack {
                content
                    .opacity(history.search == nil ? 1 : 0)
                    .allowsHitTesting(history.search == nil)
                    .accessibilityHidden(history.search != nil)
                if let search = history.search {
                    AgentHistorySearchResults(history: history, search: search)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { history.setShownTools(AgentHistoryListPreferences.decodeTools(shownToolsRaw)) }
        .onChange(of: shownToolsRaw) { _, raw in history.setShownTools(AgentHistoryListPreferences.decodeTools(raw)) }
        // 别的窗口改了置顶：新置顶的那几个先读出来。
        .onChange(of: history.pins?.keys) { _, _ in history.readPinnedMetadata() }
        .modifier(AgentHistoryDeletePrompt(history: history, file: $pendingDelete))
        .modifier(AgentHistoryRenameFailureAlert(renaming: renaming))
        .modifier(AgentHistoryListVisibility(history: history))
    }

    private var header: some View {
        @Bindable var history = history
        return VStack(alignment: .leading, spacing: 4) {
            // 只留三样：搜索框、「＋」、菜单。刷新、收起侧栏不常用，收进菜单，搜索框拿到这些宽度。
            HStack(spacing: 2) {
                // 不写占位文字（Mac 侧栏窄，放大镜就够说明）；读屏照旧读得出这是什么框。iOS 仍有占位文字。
                UDSearchField(text: $history.searchText, placeholder: "", showsHotkeyChip: false)
                    .accessibilityLabel(Text(AgentHistoryText.searchPlaceholder))
                    .onSubmit { history.submitSearch() }
                    .help(AgentHistoryText.searchHelp)
                    .padding(.trailing, 4)
                if let newSession { newSessionButton(newSession) }
                optionsMenu
            }
            .frame(height: AgentHistorySessionListMetrics.controlRowHeight)
            if let problem = history.searchProblem {
                Text(AgentHistoryText.searchProblem(problem))
                    .font(.system(size: 11))
                    .foregroundStyle(UD.warning)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, AgentHistorySessionListMetrics.headerVerticalPadding)
        .frame(minHeight: AgentHistorySessionListMetrics.headerHeight)
    }

    /// 「＋」：Code 标签页里叫出右边的起始页（在那里选目录、选工具）；独立的历史窗口里能新开的工具不止一种时先选工具，
    /// 只有一种就直接开。
    @ViewBuilder private func newSessionButton(_ newSession: AgentHistoryNewSession) -> some View {
        if let present = newSession.present {
            Button(action: present) {
                Image(systemName: "plus")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .iconButtonHover(cornerRadius: 6)
            .help(AgentHistoryText.newSession)
            .accessibilityLabel(Text(AgentHistoryText.newSession))
        } else {
            directNewSessionButton(newSession)
        }
    }

    @ViewBuilder private func directNewSessionButton(_ newSession: AgentHistoryNewSession) -> some View {
        let tools = history.newSessionTools(directory: newSession.directory)
        let help = tools.isEmpty && newSession.directory != nil
            ? String(localized: "这台主机上的编码工具都不能在终端里新开会话")
            : AgentHistoryText.newSessionHelp(directory: newSession.directory)
        if tools.count > 1, let directory = newSession.directory {
            Menu {
                Section(AgentHistoryText.newSessionTitle(directory: directory)) {
                    ForEach(tools) { tool in
                        Button(tool.displayName) { start(tool, in: directory, newSession) }
                    }
                }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
            .iconButtonHover(cornerRadius: 6)
            .help(help)
            .accessibilityLabel(Text(AgentHistoryText.newSession))
        } else {
            Button {
                if let tool = tools.first, let directory = newSession.directory { start(tool, in: directory, newSession) }
            } label: {
                Image(systemName: "plus")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .iconButtonHover(cornerRadius: 6)
            .disabled(tools.isEmpty)
            .help(help)
            .accessibilityLabel(Text(AgentHistoryText.newSession))
        }
    }

    private func start(_ tool: AgentHistoryTool, in directory: String, _ newSession: AgentHistoryNewSession) {
        guard let command = history.newSessionCommand(tool: tool, directory: directory) else { return }
        newSession.start(tool, command, directory)
    }

    /// 分组方式、只看哪几种工具、恢复默认。排序这一轮只有「最近更新」一种，不出。
    /// 分组方式、只看哪几种工具、恢复默认、刷新、收起侧栏。用 uAppKit 的浮层菜单（`UDDropdown` + `UDMenu`），不用系统菜单。
    /// `UDMenu` 只有顶上一个标题：「分组方式」写在那里，「显示」那一段用分隔线隔开。
    private var optionsMenu: some View {
        UDDropdown(anchor: .trailing) { _ in
            Image(systemName: "line.3.horizontal.decrease")
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
                .iconButtonHover(cornerRadius: 6)
        } content: {
            UDMenu(width: 200, head: String(localized: "分组方式", comment: "历史会话列表菜单：按什么分组"),
                   maxHeight: nil, items: optionsMenuItems)
        }
        .fixedSize()
        .help(String(localized: "分组与显示"))
        .accessibilityLabel(Text("分组与显示"))
    }

    private var optionsMenuItems: [UDMenuItem] {
        var items = groupingChoices.map { choice in
            UDMenuItem(label: AgentHistoryText.groupingName(choice), checked: choice == grouping) {
                groupingRaw = choice.rawValue
            }
        }
        if history.isMultiTool {
            items.append(.divider())
            let effective = history.effectiveTools
            for tool in history.availableTools {
                // 只剩这一种勾着时点了不变（`toggling` 不许一种都不勾）。
                items.append(UDMenuItem(label: tool.displayName, checked: effective.contains(tool)) {
                    let next = AgentHistoryListing.toggling(tool, shown: history.shownTools, available: history.availableTools)
                    shownToolsRaw = AgentHistoryListPreferences.encodeTools(next)
                })
            }
        }
        items.append(.divider())
        // 只管分组方式与「显示」，不清置顶。
        items.append(UDMenuItem(label: String(localized: "恢复默认")) {
            groupingRaw = AgentHistoryGrouping.default.rawValue
            shownToolsRaw = ""
        })
        if let onNewConsole {
            items.append(.divider())
            items.append(UDMenuItem(label: String(localized: "新建控制台…")) { onNewConsole() })
        }
        items.append(.divider())
        items.append(UDMenuItem(label: String(localized: "刷新")) { Task { await history.reload() } })
        if let onCollapse {
            items.append(UDMenuItem(label: String(localized: "收起侧栏", comment: "Code 标签页：收起左边的会话列表"),
                                    action: onCollapse))
        }
        return items
    }

    private var content: some View {
        let runs = running?.rows() ?? []
        return AgentHistoryListContent(history: history, hasRuns: !runs.isEmpty) {
            list(history.listSnapshot, runs: runs)
        }
    }

    private func list(_ snapshot: AgentHistoryListSnapshot, runs: [AgentHistoryRunRow]) -> some View {
        // 快照已按有效活跃时间排好序，分组结果由模型记忆化缓存（不在视图热路径重复 O(N) 排序与分组）。
        let listed = history.groups(by: grouping)
        let pinned = listed.first?.kind == .pinned ? listed[0].files : []
        // 跑着的会话不另起一块：有记录的在那一行上（置顶或它那一组）；还没有记录行的（刚开的新会话）在它那一组的最上面，
        // 哪一组都对不上的才在列表最顶上，它那一组排在前面。
        let placement = AgentHistoryRunPlacement(runs: runs, path: \.path, directory: \.directory, tool: \.tool,
                                                 groups: listed)
        // 主机上在跑的会话（在别处开的也算）：行右端标状态，和本设备跑着的两路合起来（`CodeRunStatus.merging`）。
        let host = snapshot.hostRunStatuses
        let groups = AgentHistoryListing.liftingNewRuns(listed, placement: placement, status: { $0.status.read() })
        let selectedRunPath = runs.first(where: \.isSelected)?.path
        // 选中的新会话放在哪一组（它那一组收着就打开）。
        let selectedLeadingGroup = placement.groupID(ofLeading: \.isSelected)
        let pins = history.pins
        // 拍平成一个数组：懒栈里一个 `ForEach`、每个元素一个视图（见 `AgentHistoryListRow`）。
        let children = running?.children() ?? .init()
        let rows = AgentHistoryListing.rows(groups: groups, placement: placement, tool: \.tool,
                                            collapsed: history.collapsedGroups, isMultiTool: history.isMultiTool,
                                            pinDropAnchor: pins != nil && pinned.isEmpty,
                                            children: { children.rows(run: $0?.id, path: $1) })
        let rowLayout = AgentHistoryRowLayout(rows: rows)
        let pinShift = AgentHistoryPinShiftLayout(rows: rows)
        return GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: AgentHistoryRowLayout.spacing) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                            listRow(item, placement: placement, host: host, pins: pins)
                                .modifier(AgentHistoryPinShift(drag: pinDrag, index: index, key: item.pinKey,
                                                               layout: pinShift, enabled: pins != nil))
                        }
                        AgentHistoryListFooter(history: history, listedCount: snapshot.visibleFiles.count)
                    }
                    // 容器级单拖拽源（取代逐行 `.dragSource`）：整表一个透明层 + 一个本地事件监视器，
                    // 与下方悬停跟踪器共用 `rowLayout`，挂在 `.padding(6)` 之前保证坐标原点对齐第 0 行。
                    .modifier(AgentHistoryRowDragModifier(
                        enabled: pins != nil && history.search == nil && !rowClicksSuspended,
                        layout: rowLayout,
                        history: history,
                        pinDrag: pinDrag,
                        canBegin: { renaming.editing?.path != $0.path },
                        // 跑着的会话那一行点了是回它的终端，不读记录。
                        onPress: { file in if placement.inList[file.path] == nil { history.prefetch(file) } }))
                    // 容器级单悬停跟踪器（取代逐行 `.hoverGated` / `.onHover`）：挂在 `.scrollHoverGate()` 里面、
                    // `.padding(6)` 之前，滚动期间零行级 hover 区域表扫描，停下后按光标补算一次。
                    .rowHoverTracker(rowHover, geometry: rowLayout.hoverGeometry)
                    .padding(6)
                    // 落点在列表的空白处也认（列表短、往下拖出「置顶」时）。
                    .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .top)
                    .contentShape(Rectangle())
                    .coordinateSpace(.named(AgentHistoryPinDragModel.space))
                    .modifier(AgentHistoryPinDropTarget(drag: pinDrag, pins: pins, pinned: pinned,
                                                        pinnedCollapsed: history.collapsedGroups.contains(AgentHistoryGroup.pinnedID),
                                                        layout: pinShift))
                    // 滚动期间行的悬停（右端的「⋯」与悬停提示）不跟着指针一行行亮起又灭，停下后光标底下那一行再亮。
                    .scrollHoverGate()
                }
                // 展开 / 收起分组时内容高度在变，滚动条一会儿出现一会儿消失，看着像列表在跳；侧栏不显示滚动条（`.never`：接着鼠标时 `.hidden` 仍会显示常驻滚动条）。
                .scrollIndicators(.never)
                .onAppear { pendingReveal = reveal }
                .onChange(of: reveal) { _, request in pendingReveal = request }
                .onChange(of: pendingReveal, initial: true) { _, _ in tryReveal(groups, proxy: proxy) }
                // 选中了一个跑着的会话（侧栏收起时从窄轨展开、重启后还原、新会话对上了记录……）：它那一组收着就打开。
                .onChange(of: selectedRunPath, initial: true) { _, path in
                    pendingRunReveal = path
                    tryRevealRun(groups, proxy: proxy)
                }
                .onChange(of: selectedLeadingGroup, initial: true) { _, id in
                    if let id { history.collapsedGroups.remove(id) }
                }
                .onChange(of: groups.map(\.id)) { _, _ in
                    tryReveal(groups, proxy: proxy)
                    tryRevealRun(groups, proxy: proxy)
                }
            }
        }
    }

    /// 拍平后的一行。外面包一层 `VStack`：懒栈里每个元素是一个视图，不是裸 `switch`（裸的走慢路径）。
    private func listRow(_ item: AgentHistoryListRow<AgentHistoryRunRow>,
                         placement: AgentHistoryRunPlacement<AgentHistoryRunRow>, host: [String: CodeRunStatus],
                         pins: AgentHistoryPins?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            switch item {
            case .run(let run, let showsTool):
                unlistedRunRow(run, showsTool: showsTool, pins: pins)
            case .pinDropAnchor:
                // 落点的锚：零高度，一直在（拖动开始时不插进新的一行）。落点画在它下面、盖住接下来的那一截。
                // 拖动中、还没有置顶的会话：分组最上面盖一条落点。盖在上面、不占位置：出现消失都不推动列表，
                // 拖着的落点不跟着跳。拖动的状态只在这条里读（见 `AgentHistoryPinDropStripSlot`）。
                Color.clear.frame(height: 0)
                    .overlay(alignment: .top) { AgentHistoryPinDropStripSlot(drag: pinDrag) }
            case .header(let group, let collapsed):
                AgentHistoryGroupHeader(group: group, collapsed: collapsed, runs: {
                    guard collapsed else { return [] }
                    return placement.statuses(in: group, status: { $0.status.read() }, host: { host[$0] })
                }) {
                    toggle(group.id)
                }
                .modifier(AgentHistoryPinFrameProbe(drag: pinDrag, slot: group.kind == .pinned ? .pinnedHeader : nil))
            case .file(let file, let inPinned, let showsTool):
                row(file, inPinned: inPinned, showsTool: showsTool, pins: pins,
                    run: placement.inList[file.path], host: host[file.path])
            }
        }
        // 落点那一条盖在下面的行上。
        .zIndex(item.isPinDropAnchor ? 1 : 0)
    }

    /// 一行会话：点一下选中；Mac 上能拖进 / 拖出「置顶」（由列表容器级 `AgentHistoryRowDragModifier` 承接，带 12pt 死区），
    /// 右键「置顶」/「取消置顶」（同一件事，菜单好找）。
    /// `run`：这份记录正在 Code 标签页里跑着——行上写它此刻的状态，点一下回到它的终端，右键是跑着的会话那几样操作
    ///（含置顶），悬停出「⋯」。照样能拖进 / 拖出「置顶」。
    /// `host`：主机上那个会话此刻的状态（在别处开的也有）：只影响行右端的标记，操作照旧只对 `run` 有。
    @ViewBuilder
    private func row(_ file: AgentHistorySessionFile, inPinned: Bool, showsTool: Bool,
                     pins: AgentHistoryPins?, run: AgentHistoryRunRow?,
                     host: CodeRunStatus?) -> some View {
        let key = AgentHistoryPinKey(file)
        let base = AgentHistorySessionRow(history: history, file: file, metadata: history.metadata[file.path],
                                          showsTool: showsTool,
                                          isSelected: history.selectedFile?.path == file.path || run?.isSelected == true,
                                          status: { CodeRunStatus.merging(run?.status.read(), host: host) },
                                          renaming: renaming)
            .onTapGesture {
                if let run, let running { running.onSelect(run.id) } else { history.select(file) }
            }
        // 淡下去（`AgentHistoryPinDragRowState`）排在「⋯」外面：按钮和它后面不透明的垫底跟着这一行一起淡，
        // 不然淡入淡出的那几帧垫底还是实的，拖起来的那一行右端露出一块白底。
        if let pins {
            if inPinned {
                base
                    .modifier(AgentHistoryPinFrameProbe(drag: pinDrag, slot: .pinnedRow(key)))
                    .modifier(rowMenu(file, pins: pins, run: run,
                                      rowID: AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(file.path)))
                    .modifier(AgentHistoryPinDragRowState(
                        drag: pinDrag, key: key, inPinned: true,
                        rowID: AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(file.path)))
            } else {
                base
                    .modifier(rowMenu(file, pins: pins, run: run))
                    .modifier(AgentHistoryPinDragRowState(drag: pinDrag, key: key, inPinned: false, rowID: file.path))
            }
        } else {
            base.modifier(rowMenu(file, pins: nil, run: run))
        }
    }

    /// `rowID`：这一行在拍平列表里的 ID（悬停跟踪按它认行），置顶组里的不是路径（见 `AgentHistoryListRow.pinnedRecordID`）。
    private func rowMenu(_ file: AgentHistorySessionFile, pins: AgentHistoryPins?, run: AgentHistoryRunRow?,
                         rowID: String? = nil) -> AgentHistoryRowMenu {
        AgentHistoryRowMenu(file: file, pins: pins, run: run, actions: running?.actions,
                            drag: pins == nil ? nil : pinDrag, history: history, onResume: onResume,
                            onDelete: { pendingDelete = $0 }, onRename: { renaming.start($0) },
                            isSelected: history.selectedFile?.path == file.path || run?.isSelected == true,
                            rowHover: rowHover, rowID: rowID ?? file.path)
    }

    /// 跑着、列表里没有它记录行的会话那一行（列表最顶上，或者它那一组的最上面）。
    private func unlistedRunRow(_ row: AgentHistoryRunRow, showsTool: Bool, pins: AgentHistoryPins?) -> some View {
        AgentHistoryUnlistedRunRow(row: row, showsTool: showsTool)
            .modifier(AgentHistoryRunRowActions(row: row, file: nil, pins: pins, actions: running?.actions,
                                                rowHover: rowHover, rowID: "run:" + row.id.uuidString,
                                                helpText: { row.directory }))
            .onTapGesture { running?.onSelect(row.id) }
    }

    private func tryRevealRun(_ groups: [AgentHistoryGroup], proxy: ScrollViewProxy) {
        guard let path = pendingRunReveal, let id = AgentHistoryListing.groupID(ofRecord: path, in: groups) else { return }
        pendingRunReveal = nil
        guard history.collapsedGroups.contains(id) else { return }
        history.collapsedGroups.remove(id)
        // 行的 id 就是记录的路径（`AgentHistorySessionFile.id`）；置顶组里的另有一个（`pinnedRecordID`）。
        let rowID = id == AgentHistoryGroup.pinnedID ? AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(path) : path
        Task { @MainActor in proxy.scrollTo(rowID) }
    }

    /// 定位到终端当前目录那一组：展开它并滚过去。还没列到它就等列表变了再试。
    private func tryReveal(_ groups: [AgentHistoryGroup], proxy: ScrollViewProxy) {
        guard let request = pendingReveal, grouping == .project,
              let id = AgentHistoryListing.groupID(containing: request.directory, in: groups) else { return }
        pendingReveal = nil
        history.collapsedGroups.remove(id)
        Task { @MainActor in proxy.scrollTo(id, anchor: .top) }
    }

    private func toggle(_ id: String) {
        if history.collapsedGroups.contains(id) {
            history.collapsedGroups.remove(id)
        } else {
            history.collapsedGroups.insert(id)
        }
    }
}

/// 组标题：折叠箭头、标题、会话数。点一下折起 / 展开。收起时组里有跑着的会话，会话数前面一个状态点（`CodeRunGroupMark`）。
// MARK: - 运行中

/// 跑着、但列表里没有它那份记录的会话那一行（多半是还没写出记录的新会话）：在它那一组的最上面，对不上任何一组时
/// 在列表最顶上（见 `AgentHistoryRunPlacement`）。
/// 同会话那一行（`AgentHistoryTitleRow`）：名字（新会话就是「新会话」），右端状态圆点；工具名与目录放进悬停提示与读屏。
/// 点一下回到它的终端。
private struct AgentHistoryUnlistedRunRow: View {
    let row: AgentHistoryRunRow
    /// 这台主机上不止一种工具：名字前面一个工具标记（「新会话」本身看不出是哪种）。
    let showsTool: Bool

    var body: some View {
        AgentHistoryTitleRow(title: row.title, tool: showsTool ? row.tool : nil, isSelected: row.isSelected,
                             indicator: AgentHistoryRunIndicator(row.status.read()), detail: detail) {
            if let task = row.task {
                Text(verbatim: "\(task.tool.displayName) · \(AgentSessionText.status(task.status))")
                    .font(.system(size: 11))
                    .foregroundStyle(task.status == .failed || task.status == .interrupted ? UD.danger : UD.text3)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        // 派出的任务缩进在主会话下面；底色跟着缩，一眼看得出是谁的。
        .padding(.leading, row.task == nil ? 0 : 16)
    }

    private var detail: String {
        let place = (row.directory as NSString).lastPathComponent
        return showsTool ? "\(row.tool.displayName) · \(place)" : place
    }
}

/// 跑着的会话那一行的操作：菜单（右键与悬停时右端的「⋯」，见 `AgentHistoryRowActions`）里跑着的会话那几样
///（「查看记录」/「返回终端」、「移到新标签页」）在共用的条目前面，最后是「结束会话」。
/// 有记录的那一行在置顶或它那一组里，照样能拖进 / 拖出「置顶」；最顶上没有记录的那几行不能置顶。
struct AgentHistoryRunRowActions: ViewModifier {
    let row: AgentHistoryRunRow
    let file: AgentHistorySessionFile?
    let pins: AgentHistoryPins?
    let actions: AgentHistoryRunActions?
    /// 这一行能拖动置顶时那个列表的拖动状态：拖起来的时候不出「⋯」。
    var drag: AgentHistoryPinDragModel? = nil
    /// 供弹出菜单时懒查标题与 `canRename`；独立调用点可为 nil。
    var history: AgentHistoryModel? = nil
    /// 这一行显示的名字（「拷贝会话名」）；为 nil 时在菜单弹出时按 `history` / `row.title` 现算。
    var title: String? = nil
    /// 能改名时「重命名…」点了交给列表弹输入框；nil = 不出这一项。
    var onRename: ((AgentHistorySessionFile) -> Void)? = nil
    /// 容器级悬停跟踪器；nil 时退回逐行 `.hoverGated`。
    var rowHover: RowHoverState? = nil
    /// 行在 `rowHover` 里的标识。
    var rowID: String? = nil
    /// 悬停提示文案（仅在悬停时求值并挂 `.help`）。
    var helpText: (() -> String)? = nil
    /// 这一行画成选中的没有（「⋯」后面垫的底色跟它一样）。有记录的那一行选中的是记录或会话都算，
    /// 和行底色同一个判断；nil = 只看会话（`row.isSelected`）。
    var isSelected: Bool? = nil

    func body(content: Content) -> some View {
        if let actions {
            content.modifier(AgentHistoryRowActions(isSelected: isSelected ?? row.isSelected, isLifted: isLifted,
                                                    isRun: true,
                                                    rowHover: rowHover, rowID: rowID, helpText: helpText) {
                menu(actions)
            })
        } else if let helpText {
            content.modifier(AgentHistoryRowHoverHelp(rowHover: rowHover, rowID: rowID, helpText: helpText))
        } else {
            content
        }
    }

    private var endTitle: String {
        guard let task = row.task else { return AgentHistoryText.endSession }
        return task.status.isFinished ? AgentSessionText.removeTask : AgentSessionText.cancelTask
    }

    private var isLifted: Bool {
        guard let drag, let file else { return false }
        return drag.isLifted(AgentHistoryPinKey(file))
    }

    /// 跑着的会话那几样放在共用的菜单前面（`AgentHistoryRowMenuContent`），只在菜单弹出时求值。
    private func menu(_ actions: AgentHistoryRunActions) -> some View {
        let allowRename = onRename != nil && (file.flatMap { history?.canRename($0) } ?? true)
        let resolvedTitle = title ?? file.map {
            AgentHistoryText.sessionTitle($0, metadata: history?.metadata[$0.path])
        } ?? row.title
        let items = AgentHistorySessionMenuItem.items(
            hasRecord: file != nil, canResume: false, canPin: pins != nil && file != nil,
            isPinned: file.map { pins?.isPinned($0) ?? false } ?? false, isRunning: true, canDelete: false,
            canRename: allowRename)
        return AgentHistoryRowMenuContent(items: items, file: file, title: resolvedTitle, pins: pins,
                                          onRename: { onRename?($0) }, onEnd: { actions.end(row.id) }, endTitle: endTitle) {
            if row.canShowRecord {
                if row.showsRecord {
                    Button(AgentHistoryText.backToTerminal) { actions.showTerminal(row.id) }
                } else {
                    Button(AgentHistoryText.viewRecord) { actions.showRecord(row.id) }
                }
            }
            if row.hasTerminal, let move = actions.moveToTab {
                Button(AgentHistoryText.moveToTerminalWindow) { move(row.id) }
            }
        }
    }
}

/// 列表里一行记录的菜单（右键与悬停的「⋯」）与悬停提示：在跑的（`run`）是跑着的会话那几样操作，否则是
/// `AgentHistorySessionMenuItem` 那几项（继续、置顶、重命名、拷贝、删除）。
///
/// 菜单条目（`resumeCommand` / `isPinned` / `canDelete` / `canRename` / 标题）与 tooltip 文案全部延迟到
/// 菜单弹出或实际悬停时求值，滚动构建行体时零计算开销。
private struct AgentHistoryRowMenu: ViewModifier {
    let file: AgentHistorySessionFile
    let pins: AgentHistoryPins?
    let run: AgentHistoryRunRow?
    let actions: AgentHistoryRunActions?
    /// 能拖动置顶时这个列表的拖动状态：这一行被拖起来时不出「⋯」。
    var drag: AgentHistoryPinDragModel? = nil

    let history: AgentHistoryModel
    /// 继续这个会话；nil = 菜单里不出这一项。
    var onResume: ((AgentHistorySessionFile) -> Void)? = nil
    /// 点了「删除会话…」：交给列表去确认。
    var onDelete: (AgentHistorySessionFile) -> Void = { _ in }
    /// 点了「重命名…」：交给列表弹输入框。
    var onRename: (AgentHistorySessionFile) -> Void = { _ in }
    /// 这一行选中着（悬停时「⋯」后面垫的底色跟它一样）。
    var isSelected = false
    /// 容器级悬停跟踪器。
    var rowHover: RowHoverState? = nil
    /// 这一行在拍平列表里的 ID（悬停跟踪按它认行）。
    var rowID: String? = nil

    func body(content: Content) -> some View {
        let help: () -> String = {
            AgentHistoryText.sessionRowHelp(file, metadata: history.metadata[file.path],
                                            activity: history.liveActivity(of: file))
        }
        if let run, actions != nil {
            content.modifier(AgentHistoryRunRowActions(
                row: run, file: file, pins: pins, actions: actions, drag: drag,
                history: history, onRename: onRename, rowHover: rowHover, rowID: rowID ?? file.path, helpText: help,
                isSelected: isSelected))
        } else {
            content.modifier(AgentHistoryRowActions(isSelected: isSelected,
                                                    isLifted: drag?.isLifted(AgentHistoryPinKey(file)) ?? false,
                                                    rowHover: rowHover, rowID: rowID ?? file.path, helpText: help) {
                let items = AgentHistorySessionMenuItem.items(
                    hasRecord: true, canResume: onResume != nil && history.resumeCommand(for: file) != nil,
                    canPin: pins != nil, isPinned: pins?.isPinned(file) ?? false, isRunning: false,
                    canDelete: history.canDelete(file), canRename: history.canRename(file))
                AgentHistoryRowMenuContent(items: items, file: file,
                                           title: AgentHistoryText.sessionTitle(file, metadata: history.metadata[file.path]),
                                           pins: pins, onResume: onResume, onRename: onRename, onDelete: onDelete)
            })
        }
    }
}

/// 列表一行的操作（同 Claude Code Desktop）：右键弹菜单；鼠标悬在这一行上时右端出「⋯」，点它弹同一份菜单；
/// 悬停提示同样按悬停门控（`help(whenHovering:)`），滚动期间整表零常驻 tooltip 区域。
/// 跑着的和没在跑的会话、还没对上记录的新会话都一样。「⋯」盖在行上、不占位置：出现消失这一行的字不挪。
/// 拖起来的那一行不出（那一行整个淡下去，连同这里的按钮与垫底，见 `AgentHistorySessionList.row`）。
struct AgentHistoryRowActions<Menu: View>: ViewModifier {
    let isSelected: Bool
    var isLifted = false
    /// 跑着的会话那一行（画廊与测试只把这种行摆成悬停时用）。
    var isRun = false
    /// 容器级悬停跟踪器；nil 时 `.rowHover` 退回逐行 `.hoverGated`。
    var rowHover: RowHoverState? = nil
    /// 本行在 `rowHover` 里的标识。
    var rowID: String? = nil
    /// 悬停提示文案（仅在悬停时求值）。
    var helpText: (() -> String)? = nil
    @ViewBuilder let menu: () -> Menu

    @State private var hovered = false

    func body(content: Content) -> some View {
        let isHovered = hovered || AgentHistoryRowActionsCatalog.hovers(isRun: isRun)
        // 拖起来的那一行不出「⋯」：只把它藏掉（透明、不接点击），视图的结构不跟着「拖没拖起来」变。
        // 以前是 `if isHovered, !isLifted` 加 `.help(whenHovering: isHovered && !isLifted)`：拖起来的那一下（带着让开的动画）
        // 整行换了一个分支，换下来的那一份（还带着「⋯」）停在原地慢慢淡掉，而这一行已经被挪去让开了——同一行字画了两份
        // （2026-12-11 用户录屏；`AgentHistoryPinDragMotionTests.testDraggingIntoPinnedNeverDoublesTheRow`）。
        // 悬停提示不用管拖没拖起来：拖动中系统不弹提示。
        let withOverlay = content
            .overlay(alignment: .trailing) {
                if isHovered {
                    AgentHistoryRowMoreButton(isSelected: isSelected, menu: menu)
                        .opacity(isLifted ? 0 : 1)
                        .allowsHitTesting(!isLifted)
                        .transaction(value: isLifted) { $0.animation = nil }
                }
            }
            .help(whenHovering: isHovered, helpText?() ?? "")
            .agentHistoryRowMenu(menu)
        if let rowID {
            withOverlay.rowHover(rowHover, id: rowID) { self.hovered = $0 }
        } else {
            withOverlay.hoverGated { self.hovered = $0 }
        }
    }
}

/// 没有菜单操作但仍需悬停提示的行（例如独立预览里不带 `actions` 的未落盘运行中会话）。
private struct AgentHistoryRowHoverHelp: ViewModifier {
    let rowHover: RowHoverState?
    let rowID: String?
    let helpText: () -> String
    @State private var hovered = false

    func body(content: Content) -> some View {
        let base = content.help(whenHovering: hovered, helpText())
        if let rowID {
            base.rowHover(rowHover, id: rowID) { hovered = $0 }
        } else {
            base.hoverGated { hovered = $0 }
        }
    }
}

/// 界面画廊与测试用：`AgentHistoryRowActions` 建出来的行一开始就当作鼠标悬在上面（悬停拍不到）。App 里始终为 false。
/// 单独一个类型：泛型的 `AgentHistoryRowActions` 不能有存储的静态属性。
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

/// 行右端的「⋯」：点了弹这一行的菜单，在这一行里上下居中。它后面垫一条整行高、颜色同这一行的底，盖住名字的行尾；
/// 悬在按钮上时那一块再深一点。
struct AgentHistoryRowMoreButton<Items: View>: View {
    let isSelected: Bool
    @ViewBuilder let menu: () -> Items
    @State private var hovered = false

    var body: some View {
        SwiftUI.Menu(content: menu) {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovered ? UD.text : UD.text2)
                .frame(width: 22, height: 22)
                .background { RoundedRectangle(cornerRadius: 5).fill(hovered ? UD.panelHover : Color.clear) }
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .hoverGated { hovered = $0 }
        .help(String(localized: "更多操作"))
        .accessibilityLabel(Text(String(localized: "更多操作")))
        .padding(.horizontal, 5)
        .frame(maxHeight: .infinity)
        .background {
            // 右边两个角同这一行选中底色的圆角（6）。
            let strip = UnevenRoundedRectangle(bottomTrailingRadius: 6, topTrailingRadius: 6)
            strip.fill(UD.card).overlay { strip.fill(isSelected ? AgentHistoryRowBackground.selected : Color.clear) }
        }
    }
}

extension AgentHistorySessionList where TopSection == EmptyView {
    /// 列表上面不另挂东西（独立的历史窗口、测试）。
    init(history: AgentHistoryModel, newSession: AgentHistoryNewSession? = nil, reveal: AgentHistoryReveal? = nil,
         running: AgentHistoryRunning? = nil, onCollapse: (() -> Void)? = nil,
         onResume: ((AgentHistorySessionFile) -> Void)? = nil, onNewConsole: (() -> Void)? = nil) {
        self.init(history: history, newSession: newSession, reveal: reveal, running: running, onCollapse: onCollapse,
                  onResume: onResume, topSection: { EmptyView() }, onNewConsole: onNewConsole)
    }
}
