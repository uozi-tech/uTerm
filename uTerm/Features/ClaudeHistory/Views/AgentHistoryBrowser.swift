import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers

/// 在 Code 标签页里跑着的会话（`CodeTabModel.runs`）：不另起一块「正在运行」，列表里有它那份记录的就在那份记录平常的
/// 位置（置顶了在「置顶」，否则在它那一组），行上是它此刻的状态（`CodeRunStatus`）；列表里没有记录的（还没对上记录的
/// 新会话等）放在它那一组的最上面，对不上任何一组的在列表最顶上。规则见 `AgentHistoryRunPlacement`。独立的历史窗口没有。
struct AgentHistoryRunning {
    /// 在 Code 标签页里跑着（或已结束、留着画面）的会话，按起来的先后。
    let rows: () -> [AgentHistoryRunRow]
    let onSelect: (UUID) -> Void
    /// 行上的操作（右键菜单、悬停的 ×）。nil = 没有（只能点一下回到它）。
    var actions: AgentHistoryRunActions? = nil
}

/// 跑着的会话那一行的操作（右键菜单与悬停的 ×）。
struct AgentHistoryRunActions {
    /// 「结束会话」（右键菜单与悬停的 ×）。前台还有程序在跑时先问，由宿主管。
    let end: (UUID) -> Void
    /// 「查看记录」：有记录的会话右边看它的记录。
    let showRecord: (UUID) -> Void
    /// 「返回终端」：右边正看着它的记录时回到它的终端。
    let showTerminal: (UUID) -> Void
    /// 「移到新标签页」；nil = 不出这一项。
    let moveToTab: ((UUID) -> Void)?
}

/// 一个跑着的会话。列表里有它那份记录的，那一行（在置顶或它那一组里）画成跑着的样子；没有的（还没写出记录的新会话）
/// 在列表最顶上，写标题与目录。行上的状态见 `AgentHistoryRunStatus`。
struct AgentHistoryRunRow: Identifiable {
    let id: UUID
    let title: String
    let tool: AgentHistoryTool
    let directory: String
    let isSelected: Bool
    /// 对上的记录；新会话还没对上为 nil。
    let path: String?
    let status: AgentHistoryRunStatus
    /// 右边正看着它的记录（右键菜单里是「返回终端」，否则「查看记录」）。
    var showsRecord = false
    /// 能切到看它的记录（`CodeTabModel.canShowRecord`）：右键菜单里出不出「查看记录」。
    var canShowRecord = false
}

/// 一个跑着的会话此刻的状态（规则见 `CodeRunStatus`）。`read` 在显示它的那一小块视图里调：状态变了只重画那一行，
/// 不让整个列表重算。
struct AgentHistoryRunStatus {
    let read: @MainActor () -> CodeRunStatus
}

/// 历史会话的内容：左边会话列表（可拖宽），右边选中会话的对话。独立的历史窗口用它；Code 标签页另摆（`CodeTabView`），
/// 用的是同样的列表与对话。
struct AgentHistoryBrowser: View {
    let history: AgentHistoryModel
    let onResume: (AgentHistorySessionFile) -> Void
    var newSession: AgentHistoryNewSession? = nil
    var reveal: AgentHistoryReveal? = nil

    @Environment(\.scenePhase) private var scenePhase
    /// 列表的宽度：外面给了就记在外面（Code 模式换主机时不变），没给记在这里。
    @State private var ownWidth: Double
    private let externalWidth: Binding<Double>?
    private var sidebarWidth: Binding<Double> { externalWidth ?? $ownWidth }

    /// 列表的宽度范围；窗口窄时上限再收，给对话留出 `minimumDetailWidth`。
    static let sidebarRange = 220.0...420.0
    static let minimumDetailWidth = 420.0

    init(history: AgentHistoryModel, onResume: @escaping (AgentHistorySessionFile) -> Void,
         newSession: AgentHistoryNewSession? = nil, reveal: AgentHistoryReveal? = nil,
         sidebarWidth: Binding<Double>? = nil) {
        self.history = history
        self.onResume = onResume
        self.newSession = newSession
        self.reveal = reveal
        externalWidth = sidebarWidth
        _ownWidth = State(initialValue: 300)
    }

    var body: some View {
        GeometryReader { proxy in
            let upper = max(Self.sidebarRange.lowerBound,
                            min(Self.sidebarRange.upperBound, Double(proxy.size.width) - Self.minimumDetailWidth))
            HStack(spacing: 0) {
                AgentHistorySessionList(history: history, newSession: newSession, reveal: reveal, onResume: onResume)
                    .frame(width: min(max(sidebarWidth.wrappedValue, Self.sidebarRange.lowerBound), upper))
                ColumnResizer(width: sidebarWidth, range: Self.sidebarRange.lowerBound...upper, sign: 1)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // 实时跟随只在看得见时查：窗口关了、缩进程序坞 / App 隐藏（场景进了后台）、切走了模式就停，回来马上查一次。
        .onAppear { history.setTranscriptVisible(scenePhase != .background) }
        .onDisappear { history.setTranscriptVisible(false) }
        .onChange(of: scenePhase) { _, phase in history.setTranscriptVisible(phase != .background) }
    }

    @ViewBuilder private var detail: some View {
        if history.transcript != nil {
            AgentHistoryTranscriptStack(history: history, onResume: onResume)
        } else {
            AgentHistorySelectPrompt(history: history)
        }
    }
}

/// 还没选会话时右边的空态。
struct AgentHistorySelectPrompt: View {
    let history: AgentHistoryModel

    var body: some View {
        AgentHistoryStateView(icon: .conversation, title: String(localized: "选择一个会话"),
                              detail: AgentHistoryText.selectSessionDetail(tools: listedTools))
    }

    private var listedTools: [AgentHistoryTool] {
        history.availableTools.isEmpty ? history.configuredTools : history.availableTools
    }
}

/// 选中会话的只读对话：主对话与点进去的一层层子代理记录都挂着，只露出最里面那层（返回上一层时滚动位置、展开的块都还在）。
struct AgentHistoryTranscriptStack: View {
    let history: AgentHistoryModel
    let onResume: (AgentHistorySessionFile) -> Void
    /// 这个会话正在 Code 标签页里跑着：「继续这个会话」的位置换成「返回终端」（`onResume` 回到它的终端）。
    var isRunning: (AgentHistorySessionFile) -> Bool = { _ in false }

    /// 上一次画出来的那几层。换了一份对话、新的第一页还没读回来时接着画它，不先换成「读取中」那一行再换成内容
    ///（本机读第一页只要二三十毫秒，中间那一下看着就是闪）。
    @State private var presented: [AgentTranscriptModel] = []
    /// 等过头了的那一份：读得慢（SSH 主机、断线）就照常露出「读取中」，不一直停在旧的上面。
    @State private var waitedOut: ObjectIdentifier?

    /// 新的一份最多等这么久。
    static var holdLimit: Duration { .milliseconds(150) }

    var body: some View {
        if let current = history.transcript {
            let isHolding = Self.holds(presented: presented.first, current: current, waitedOut: waitedOut)
            let levels = isHolding ? presented : [current] + history.subagentStack
            stack(levels)
                // 旧的那份只是垫着：不接点按（「继续这个会话」会开错会话）。
                .allowsHitTesting(!isHolding)
                .task(id: ObjectIdentifier(current)) {
                    guard (try? await Task.sleep(for: Self.holdLimit)) != nil else { return }
                    if isHolding, !current.hasFirstPage { waitedOut = ObjectIdentifier(current) }
                }
                .onChange(of: isHolding ? [] : levels.map(ObjectIdentifier.init), initial: true) { _, shown in
                    if !shown.isEmpty { presented = levels }
                }
        } else {
            // 没有选中的了：垫着的那份不留，之后再选一份时不拿它出来垫。
            Color.clear.frame(width: 0, height: 0).onAppear { presented = [] }
        }
    }

    /// 要不要接着画上一份：换了主对话、新的第一页还没回来也没出错、还没等过头。
    static func holds(presented: AgentTranscriptModel?, current: AgentTranscriptModel, waitedOut: ObjectIdentifier?) -> Bool {
        guard let presented, presented !== current else { return false }
        return awaitsFirstPage(current, waitedOut: waitedOut)
    }

    /// 这一份还值得等：第一页没回来、没出错、还没等过头。Code 标签页从终端 / 控制台切到记录时也按它等（`CodeTabDetailHold`）。
    static func awaitsFirstPage(_ transcript: AgentTranscriptModel, waitedOut: ObjectIdentifier?) -> Bool {
        !transcript.hasFirstPage && transcript.errorMessage == nil && waitedOut != ObjectIdentifier(transcript)
    }

    @ViewBuilder private func stack(_ levels: [AgentTranscriptModel]) -> some View {
        if let transcript = levels.first {
            let top = levels.last?.path
            ZStack {
                ForEach(levels, id: \.path) { level in
                    let isTop = level.path == top
                    AgentTranscriptPane(transcript: level,
                                        metadata: history.metadata[level.file.path],
                                        canResume: history.resumeCommand(for: level.file) != nil,
                                        isRunning: level.subagent == nil && isRunning(level.file),
                                        onResume: { onResume(level.file) },
                                        onBack: level.subagent == nil ? nil : { history.closeSubagent() },
                                        onOpenSubagent: { history.openSubagent($0) },
                                        onJumpToLatest: { history.jumpToLatest() },
                                        continuation: level.subagent == nil ? history.continuationLink(of: level.file) : nil,
                                        onOpenPart: { history.select($0) })
                        .opacity(isTop ? 1 : 0)
                        .allowsHitTesting(isTop)
                        .accessibilityHidden(!isTop)
                }
            }
            // 换了一份对话（含「跳到最新」把从命中处打开的换成从末尾打开的）就是新的视图：滚动位置、展开的块重来。
            .id(ObjectIdentifier(transcript))
        }
    }
}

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
        let rows = AgentHistoryListing.rows(groups: groups, placement: placement, tool: \.tool,
                                            collapsed: history.collapsedGroups, isMultiTool: history.isMultiTool,
                                            pinDropAnchor: pins != nil && pinned.isEmpty)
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
                             indicator: AgentHistoryRunIndicator(row.status.read()), detail: detail)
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
                                          onRename: { onRename?($0) }, onEnd: { actions.end(row.id) }) {
            if row.canShowRecord {
                if row.showsRecord {
                    Button(AgentHistoryText.backToTerminal) { actions.showTerminal(row.id) }
                } else {
                    Button(AgentHistoryText.viewRecord) { actions.showRecord(row.id) }
                }
            }
            if let move = actions.moveToTab {
                Button(AgentHistoryText.moveToTab) { move(row.id) }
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

// MARK: - 行几何与容器级拖拽源

/// 侧栏拍平列表在 Mac 上的定高行几何：悬停跟踪（`RowHoverTracker`）与容器级拖拽源
/// （`AgentHistoryRowDragLayerView`）共用同一份坐标算术，行高改一次两层一起对。
///
/// Mac 上 `.run` / `.file` 定高 30pt，`.header` 定高 26pt + 顶部 4pt 内距 = 30pt，
/// `.pinDropAnchor` 高度 0pt（前后仍各占 `LazyVStack` 的 2pt 间距），`AgentHistoryListFooter` 排在所有行之后不影响行偏移。
struct AgentHistoryRowLayout {
    static let spacing: CGFloat = 2
    static let rowHeight: CGFloat = AgentHistoryListStyle.platform.rowMinHeight
    static let headerHeight: CGFloat = AgentHistoryListStyle.platform.headerHeight + 4
    static let anchorHeight: CGFloat = 0

    let rows: [AgentHistoryListRow<AgentHistoryRunRow>]
    let anchorIndex: Int?

    init(rows: [AgentHistoryListRow<AgentHistoryRunRow>]) {
        self.rows = rows
        self.anchorIndex = rows.firstIndex(where: \.isPinDropAnchor)
    }

    /// 第 `index` 行在行容器自身坐标系（y 自顶部向下）里的纵坐标区间。
    func yRange(at index: Int) -> ClosedRange<CGFloat> {
        let stride = Self.rowHeight + Self.spacing
        let minY: CGFloat
        if let anchor = anchorIndex, index > anchor {
            minY = CGFloat(anchor) * stride + Self.spacing + CGFloat(index - anchor - 1) * stride
        } else {
            minY = CGFloat(index) * stride
        }
        let h: CGFloat = rows[index].isPinDropAnchor ? Self.anchorHeight : Self.rowHeight
        return minY...(minY + h)
    }

    /// 落点纵坐标 `y` 命中哪一行下标；落在容器外、行间距或零高锚点上返回 nil。
    func index(atY y: CGFloat) -> Int? {
        guard y >= 0, !rows.isEmpty else { return nil }
        let stride = Self.rowHeight + Self.spacing
        if let anchor = anchorIndex {
            let anchorY = CGFloat(anchor) * stride
            if y < anchorY {
                let i = Int((y / stride).rounded(.down))
                guard i >= 0, i < anchor, y - CGFloat(i) * stride < Self.rowHeight else { return nil }
                return i
            }
            let afterAnchorStart = anchorY + Self.spacing
            guard y >= afterAnchorStart else { return nil }
            let offset = y - afterAnchorStart
            let rel = Int((offset / stride).rounded(.down))
            let i = anchor + 1 + rel
            guard i < rows.count, offset - CGFloat(rel) * stride < Self.rowHeight else { return nil }
            return i
        } else {
            let i = Int((y / stride).rounded(.down))
            guard i >= 0, i < rows.count, y - CGFloat(i) * stride < Self.rowHeight else { return nil }
            return i
        }
    }

    /// 给 `RowHoverTracker` 用的几何闭包：只命中会话行与未落盘运行中行（组标题与落点锚不触发行悬停）。
    var hoverGeometry: RowGeometry {
        let layout = self
        return RowGeometry { y, _ in
            guard let i = layout.index(atY: y) else { return nil }
            switch layout.rows[i] {
            case .file, .run: return layout.rows[i].id
            case .header, .pinDropAnchor: return nil
            }
        }
    }

    /// 落点纵坐标 `y` 命中的可拖动会话行（只有 `.file` 能拖进 / 拖出置顶）。
    func draggableFile(atY y: CGFloat) -> (file: AgentHistorySessionFile, showsTool: Bool, yRange: ClosedRange<CGFloat>)? {
        guard let i = index(atY: y) else { return nil }
        guard case .file(let file, _, let showsTool) = rows[i] else { return nil }
        return (file, showsTool, yRange(at: i))
    }
}

/// 整表**一个**带位移死区的拖拽源：取代逐行 `.dragSource`。
///
/// 逐行 `.dragSource` 每滚动露出一行就常驻一个 `DragSourceProbeView` + 一个 `AppKitPlatformViewHost` +
/// 一个 `NSEvent` 本地监视器（滚过 200 行后整棵树攒出上百个 NSView，帧尾 9~13ms）。
/// 换成整表一个透明层（同 `RowClickLayerView` / `RowHoverTrackerView`）：
/// - 整份列表恒为 1 个 NSView + 1 个本地事件监视器，与行数无关；
/// - 拖过 `deadZone`（12pt）才起 `NSDraggingSession` 且此时才按需渲染 `AgentHistorySessionRowPreview`；
/// - 命中测试完全透明（`hitTest` 返回 nil）、原样放行事件，不干扰点击、右键菜单与滚动。
final class AgentHistoryRowDragLayerView: NSView, NSDraggingSource {
    struct DragHit {
        let file: AgentHistorySessionFile
        let showsTool: Bool
        let rowRect: CGRect
    }

    /// 死区阈值（默认 12pt，见 `AgentHistoryPinDragModel.deadZone`）。
    var deadZone: CGFloat = AgentHistoryPinDragModel.deadZone
    /// 列表隐藏（搜索覆盖）或窗口有浮层时关掉监视响应。
    var isEnabled = true
    /// 按落点纵坐标（容器坐标系，y 自顶向下）与容器宽度查命中的可拖行。
    var hitTestRow: ((_ y: CGFloat, _ width: CGFloat) -> DragHit?)?
    /// 按下时核对这一行此刻能不能起拖（例如正在原地重命名就不起拖）。
    var canBegin: (AgentHistorySessionFile) -> Bool = { _ in true }
    /// 鼠标在一行会话上按下了（还没松手、也还不知道是点还是拖）：列表趁这会儿先读它的记录。
    var onPress: (AgentHistorySessionFile) -> Void = { _ in }
    /// 跨过死区时创建载荷并标记 `pinDrag.begin`。
    var makeItem: (AgentHistorySessionFile) -> NSPasteboardItem? = { _ in nil }
    /// 跨过死区时懒渲染跟手预览卡片。
    var makeImage: (_ hit: DragHit, _ scale: CGFloat) -> NSImage? = { _, _ in nil }

    /// 进行中的拖拽会话保活引用，保证 `draggingSession(_:endedAt:operation:)` 一定送到。
    static var inFlight: Set<AgentHistoryRowDragLayerView> = []

    /// 单测替身：真实 `beginDraggingSession` 会卡在 AppKit 拖拽事件循环里。
    var startSession: ((_ file: AgentHistorySessionFile, _ item: NSDraggingItem, _ event: NSEvent) -> Void)?

    private struct PendingPress {
        let hit: DragHit
        let windowPoint: NSPoint
    }

    private var monitor: Any?
    private var pending: PendingPress?

    var isObserving: Bool { monitor != nil }

    /// 与 SwiftUI / `RowHoverTrackerView` / `DropInfo` 同向：y 自顶部向下增长。
    override var isFlipped: Bool { true }

    /// 对命中测试完全透明。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeMonitor()
        } else if monitor == nil {
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.observe(event)
                return event
            }
        }
    }

    func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pending = nil
    }

    private func observe(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            pending = nil
            guard isEnabled, event.window === window, !event.modifierFlags.contains(.control) else { return }
            let local = convert(event.locationInWindow, from: nil)
            guard bounds.intersection(visibleRect).contains(local),
                  let hit = hitTestRow?(local.y, bounds.width),
                  canBegin(hit.file) else { return }
            pending = PendingPress(hit: hit, windowPoint: event.locationInWindow)
            if event.clickCount == 1 { onPress(hit.file) }
        case .leftMouseDragged:
            guard isEnabled, let press = pending, event.window === window else { return }
            let now = event.locationInWindow
            guard hypot(now.x - press.windowPoint.x, now.y - press.windowPoint.y) >= deadZone else { return }
            pending = nil
            beginDrag(hit: press.hit, with: event, pressedAt: press.windowPoint)
        default:
            pending = nil
        }
    }

    /// 跟着光标的那张卡片（见 `AgentHistoryDragGhost`）。
    let ghost = AgentHistoryDragGhost()

    /// 起拖时卡片在这个视图里的位置：盖在被拖的那一行上，挪过按下到此刻鼠标走的那一段。
    func cardFrame(for hit: DragHit, size: CGSize, pressedAt start: NSPoint, now: NSPoint) -> CGRect {
        let from = convert(start, from: nil)
        let to = convert(now, from: nil)
        let center = CGPoint(x: hit.rowRect.midX + to.x - from.x, y: hit.rowRect.midY + to.y - from.y)
        return CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
    }

    private func beginDrag(hit: DragHit, with event: NSEvent, pressedAt start: NSPoint) {
        guard let item = makeItem(hit.file) else { return }
        let image = makeImage(hit, window?.backingScaleFactor ?? 2)
        let frame = cardFrame(for: hit, size: image?.size ?? CGSize(width: 1, height: 1),
                              pressedAt: start, now: event.locationInWindow)
        // 交给系统的拖动图是 1×1 的透明点：卡片我们自己画在一块面板里（系统把拖动图画成半透明的）。
        let dragItem = NSDraggingItem(pasteboardWriter: item)
        dragItem.setDraggingFrame(CGRect(x: frame.midX, y: frame.midY, width: 1, height: 1),
                                  contents: AgentHistoryDragGhost.blankDragImage)
        Self.inFlight.insert(self)
        if let startSession {
            Self.inFlight.remove(self)
            startSession(hit.file, dragItem, event)
        } else {
            if let image, let window {
                ghost.show(image, at: window.convertToScreen(convert(frame, to: nil)),
                           cursor: window.convertPoint(toScreen: event.locationInWindow), above: window)
            }
            let session = beginDraggingSession(with: [dragItem], event: event, source: self)
            // 没落下（拖到别处松手、按 Esc）时系统要把拖动图「飞回」原处才结束会话；图是个透明点，飞回只是白等，
            // 卡片会停在松手的地方几百毫秒。
            session.animatesToStartingPositionsOnCancelOrFail = false
        }
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        ghost.follow(NSEvent.mouseLocation)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        ghost.close()
        Self.inFlight.remove(self)
    }
}

/// 拖动置顶时跟着光标的那张卡片，画在自己的一块无边框面板里，不交给系统当拖动图画。
///
/// 系统把拖动图（`NSDraggingItem` 的图）画成半透明的：卡片本身的底不透明（`AgentHistoryPinDragPreview`），
/// 拖起来底下那一行的字还是透上来，两行字叠在一起（2026-12-11 用户录屏）。面板里画出来就是它本来的样子。
/// 同 `DragGhostWindowBridge` 的做法；这里拖动源是 AppKit 的，位置跟着拖动会话的回调走，不用轮询。
@MainActor
final class AgentHistoryDragGhost {
    private(set) var panel: NSPanel?
    /// 光标到面板左下角的距离（屏幕坐标）：拖动中保持不变。
    private var grab = CGSize.zero

    /// 交给系统的拖动图：一个透明点。
    static let blankDragImage = NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }

    /// 在 `frame`（屏幕坐标）画出卡片；`cursor` 是此刻光标的位置，`window` 是列表所在的窗口（卡片浮在它上面）。
    func show(_ image: NSImage, at frame: CGRect, cursor: NSPoint, above window: NSWindow?) {
        close()
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        // 阴影在卡片的图里（四周留了边）。
        panel.hasShadow = false
        // 落点由系统按光标底下的窗口找：面板不能挡在中间。
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = NSImageView(frame: NSRect(origin: .zero, size: frame.size))
        view.image = image
        view.imageScaling = .scaleNone
        panel.contentView = view
        panel.setFrame(frame, display: true)
        if let window {
            panel.level = NSWindow.Level(rawValue: window.level.rawValue + 1)
            window.addChildWindow(panel, ordered: .above)
        } else {
            panel.level = .floating
            panel.orderFrontRegardless()
        }
        grab = CGSize(width: cursor.x - frame.minX, height: cursor.y - frame.minY)
        self.panel = panel
    }

    /// 光标到了 `cursor`（屏幕坐标）：卡片跟过去。
    func follow(_ cursor: NSPoint) {
        panel?.setFrameOrigin(NSPoint(x: cursor.x - grab.width, y: cursor.y - grab.height))
    }

    func close() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        self.panel = nil
    }
}

private struct AgentHistoryRowDragLayer: NSViewRepresentable {
    let enabled: Bool
    let layout: AgentHistoryRowLayout
    let history: AgentHistoryModel
    let pinDrag: AgentHistoryPinDragModel
    let canBegin: (AgentHistorySessionFile) -> Bool
    let onPress: (AgentHistorySessionFile) -> Void

    func makeNSView(context: Context) -> AgentHistoryRowDragLayerView {
        let view = AgentHistoryRowDragLayerView()
        configure(view, colorScheme: context.environment.colorScheme)
        return view
    }

    func updateNSView(_ nsView: AgentHistoryRowDragLayerView, context: Context) {
        configure(nsView, colorScheme: context.environment.colorScheme)
    }

    static func dismantleNSView(_ nsView: AgentHistoryRowDragLayerView, coordinator: ()) {
        nsView.removeMonitor()
    }

    private func configure(_ view: AgentHistoryRowDragLayerView, colorScheme: ColorScheme) {
        view.deadZone = AgentHistoryPinDragModel.deadZone
        view.isEnabled = enabled
        let layout = layout
        let history = history
        let pinDrag = pinDrag
        view.hitTestRow = { y, width in
            guard let hit = layout.draggableFile(atY: y) else { return nil }
            let rect = CGRect(x: 0, y: hit.yRange.lowerBound,
                              width: width, height: hit.yRange.upperBound - hit.yRange.lowerBound)
            return AgentHistoryRowDragLayerView.DragHit(file: hit.file, showsTool: hit.showsTool, rowRect: rect)
        }
        view.canBegin = canBegin
        view.onPress = onPress
        view.makeItem = { file in
            pinDrag.begin(AgentHistoryPinKey(file))
            return AgentHistoryPinDragPayload.pasteboardItem()
        }
        view.makeImage = { hit, scale in
            let preview = AgentHistorySessionRowPreview(
                history: history, file: hit.file, showsTool: hit.showsTool,
                width: hit.rowRect.width > 0 ? hit.rowRect.width : nil)
                .environment(\.colorScheme, colorScheme)
            let renderer = ImageRenderer(content: preview)
            renderer.scale = scale
            return renderer.nsImage
        }
    }
}

private struct AgentHistoryRowDragModifier: ViewModifier {
    let enabled: Bool
    let layout: AgentHistoryRowLayout
    let history: AgentHistoryModel
    let pinDrag: AgentHistoryPinDragModel
    let canBegin: (AgentHistorySessionFile) -> Bool
    let onPress: (AgentHistorySessionFile) -> Void

    func body(content: Content) -> some View {
        if enabled || history.pins != nil {
            content.background(
                AgentHistoryRowDragLayer(enabled: enabled, layout: layout, history: history,
                                         pinDrag: pinDrag, canBegin: canBegin, onPress: onPress)
            )
        } else {
            content
        }
    }
}

// MARK: - 拖动置顶

extension UTType {
    /// 拖动置顶的载荷类型：只是个标记，里面没有任何东西（拖的是哪一个记在进程里的 `AgentHistoryPinDragModel`）。
    /// 只对本进程可见，拖到别的 App、终端、标签条上都不认。需在 `Info.plist` 的 `UTExportedTypeDeclarations` 里登记。
    nonisolated static let utermAgentHistoryPin = UTType(exportedAs: "com.uozi.uterm.agent-history-pin")
}

nonisolated enum AgentHistoryPinDragPayload {
    /// 不带对话内容、标题、路径、会话 ID：一个空的标记（拖动只在本 App 里移动，见 `.dragSource`）。
    static func pasteboardItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(Data(), forType: NSPasteboard.PasteboardType(UTType.utermAgentHistoryPin.identifier))
        return item
    }
}

/// 一个列表的拖动置顶状态：拖的是哪一个、此刻落在哪、各行在列表里的位置。
///
/// 拖动（`.dragSource`）没有结束回调：拖到别处松手、按 Esc 取消，`dragging` 都还留着。所以只在拖动正悬在这个列表上
/// （`isOver`，由系统的进出回调维护，会自己复位）时才画被拖的行、落点；落下时还要核对这次拖动确实是从这个列表起的
/// （`active`：最近一次开始拖动的那个列表），别的窗口的列表、上一次没落下的拖动都不算。
@MainActor
@Observable
final class AgentHistoryPinDragModel {
    /// 按下后拖过多远才起拖动（pt）。uAppKit 默认的 5pt 在侧栏里点一下行、手稍微一动就冒出预览（用户报的），放大到 12。
    static let deadZone: CGFloat = 12

    nonisolated static let space = "agentHistoryPinList"
    /// 最近一次开始拖动的那个列表。
    private static weak var active: AgentHistoryPinDragModel?

    enum Slot: Hashable {
        case strip
        case pinnedHeader
        case pinnedRow(AgentHistoryPinKey)
    }

    private(set) var dragging: AgentHistoryPinKey?
    /// 上一次松手落下的那一个（到下一次开始拖动为止）：它在新位置当场出现、旧位置当场消失，不淡入淡出（见 `AgentHistoryPinShift`）。
    private(set) var landed: AgentHistoryPinKey?
    /// 此刻落在哪；nil = 拖动不在这个列表上。
    private(set) var target: AgentHistoryPinDrop?
    var isOver: Bool { target != nil }
    /// 各个落点相关的行在列表内容里的位置（随布局变，不随滚动变）。不参与观察：只在拖动时读。
    @ObservationIgnored var frames: [Slot: CGRect] = [:]

    /// 界面画廊用：下一个建出来的列表摆成「正拖着 `dragging`、落在 `target`」的样子（拖动中的样子拍不到）。App 里始终为 nil。
    static var catalogPreset: (dragging: AgentHistoryPinKey, target: AgentHistoryPinDrop)?

    static func forList() -> AgentHistoryPinDragModel {
        let model = AgentHistoryPinDragModel()
        if let preset = catalogPreset {
            model.dragging = preset.dragging
            model.target = preset.target
        }
        return model
    }

    func begin(_ key: AgentHistoryPinKey) {
        dragging = key
        landed = nil
        settling = nil
        target = nil
        Self.active = self
    }

    /// 这一行正被拖着、悬在这个列表上：画成淡的一行。
    func isLifted(_ key: AgentHistoryPinKey) -> Bool { isOver && dragging == key }

    /// 这次拖动是这个列表起的。
    var ownsCurrentDrag: Bool { Self.active === self && dragging != nil }

    /// 落点变了、松手、离开列表时行让开 / 合拢的动画：一起滑，不跳。
    static let motion = Animation.spring(duration: 0.24, bounce: 0)

    /// 藏着的一行重新出来：等别的行（按 `motion`）差不多让开了它那一格，再很快地显出来。和让开同时显出来的话，
    /// 它的字和还没滑走的那一行的字叠在一起。
    static let reappear = Animation.easeOut(duration: 0.08).delay(0.2)

    func setTarget(_ drop: AgentHistoryPinDrop?) {
        guard target != drop else { return }
        withAnimation(Self.motion) { target = drop }
    }

    /// 刚松手的那一拍：每一行（按行 ID）松手前画在的纵坐标。行先按它挪回去，下一拍再滑到新布局的位置
    /// （见 `AgentHistoryPinDropHandler.perform`）。nil = 没在落。
    private(set) var settling: [String: CGFloat]?

    /// 松手落下：记下落的是哪一个，再结束这次拖动。`settling` 见同名属性。
    func land(_ key: AgentHistoryPinKey, settling: [String: CGFloat]? = nil) {
        landed = key
        self.settling = settling
        end()
    }

    /// 落下的第二拍：偏移归零（调用处给动画）。
    func finishSettling() {
        settling = nil
    }

    func end() {
        dragging = nil
        target = nil
        if Self.active === self { Self.active = nil }
    }

    /// 按此刻的位置算落在哪（见 `AgentHistoryPinning.drop`）。
    func drop(at location: CGPoint, pinned: [AgentHistorySessionFile], pinnedCollapsed: Bool) -> AgentHistoryPinDrop {
        guard let dragging else { return .none }
        let keys = pinned.map(AgentHistoryPinKey.init)
        let bottom: CGFloat?
        if keys.isEmpty {
            bottom = frames[.strip]?.maxY
        } else if !pinnedCollapsed, let last = keys.last, let frame = frames[.pinnedRow(last)] {
            // 位置是让出空档、收起被拖的行之前的（见 `record`），按此刻的样子挪组的下沿：让出了空档多一行，
            // 被拖的那一行收起来了少一行。光标落在空档上不会算成拖出了组、空档又收回去。
            let row = Self.previewHeight + AgentHistoryRowLayout.spacing
            let gap = previewIndex(pinned: keys) == nil ? 0 : row
            let lifted = isOver && keys.contains(dragging) ? row : 0
            bottom = frame.maxY + (keys.contains(dragging) ? Self.leaveMargin : 3) + gap - lifted
        } else {
            bottom = frames[.pinnedHeader]?.maxY
        }
        // 组折起来了、或者行还没排出来：都算在上面（落在组里就排到最后）。
        // 按「格」算：组里拖动时被拖的那一行收起来、空档跟着光标，`n` 行还是占 `n` 格，落在第几格就排第几个
        // （拿前 n - 1 格的中线比，最多排到最后）；从外面拖进来是 n 行加一格空档，拿 n 行的中线比。
        let slots = keys.contains(dragging) ? Array(keys.dropLast()) : keys
        let mids = slots.map { pinnedCollapsed ? -CGFloat.infinity : (frames[.pinnedRow($0)]?.midY ?? -CGFloat.infinity) }
        return AgentHistoryPinning.drop(at: location.y, pinnedBottom: bottom, otherRowMidYs: mids,
                                        draggedIsPinned: keys.contains(dragging))
    }

    /// 落点预览让出的空档的高度：一行。
    static let previewHeight = AgentHistoryRowLayout.rowHeight

    /// 组里的一行往下拖出「置顶」（取消置顶）要越过组的下沿多远：半行，也就是卡片大半出了组。
    /// 以前是 3pt：想拖到组里最后一格，手往下多带了一点，松手就取消了置顶、那一行跑到了下面的组里
    /// （2026-12-11 用户录屏：「置顶」的个数 6 → 5，再拖回来才是 6）。
    static let leaveMargin = AgentHistoryRowLayout.rowHeight / 2

    /// 「置顶」组里要让出空档的位置（不算被拖的那一行的第几个前面）；没有落进组里时为 nil。
    /// 组里拖动落回原处也让：被拖的那一行已经收起来了，空档就是它松手后的位置。
    func previewIndex(pinned: [AgentHistoryPinKey]) -> Int? {
        guard case .pin(let index) = target, dragging != nil else { return nil }
        return index
    }

    /// 记一个落点相关的行的位置。拖动悬在列表上时「置顶」组里的行不记：行让开是挪过去画的（`AgentHistoryPinShift`），
    /// 按挪过的位置算落点，空档就跟着光标来回跳。落点一律按让开之前的位置算。
    func record(_ frame: CGRect, for slot: Slot) {
        if case .pinnedRow = slot, isOver { return }
        frames[slot] = frame
    }
}

/// 把一个落点相关的行的位置记进 `AgentHistoryPinDragModel.frames`（列表内容的坐标）。`slot` 为 nil 不记。
private struct AgentHistoryPinFrameProbe: ViewModifier {
    let drag: AgentHistoryPinDragModel
    let slot: AgentHistoryPinDragModel.Slot?

    func body(content: Content) -> some View {
        if let slot {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(AgentHistoryPinDragModel.space)) } action: {
                drag.record($0, for: slot)
            }
        } else {
            content
        }
    }
}

/// 整个列表一个落点：按位置算是进「置顶」（第几个）、拖出去（取消置顶）还是什么都不做。
/// 只认这个列表自己起的拖动（`ownsCurrentDrag`）；文件、标签页、别的列表拖过来的都不接。
///
/// 落点是垫在列表背后的一层 AppKit 视图（`AgentHistoryPinDropLayerView`），不用 SwiftUI 的 `.onDrop`：
/// `.onDrop` 收下之后要再过约 300ms 才让系统结束拖动会话，这段时间跟着光标的卡片停在原地、列表也不重画，
/// 看着就是松手后迟迟没反应（用户录屏；2026-12 macOS 27.2 实测：`.onDrop` 303ms，AppKit 的落点 1ms）。
private struct AgentHistoryPinDropTarget: ViewModifier {
    let drag: AgentHistoryPinDragModel
    let pins: AgentHistoryPins?
    let pinned: [AgentHistorySessionFile]
    let pinnedCollapsed: Bool
    let layout: AgentHistoryPinShiftLayout

    func body(content: Content) -> some View {
        if let pins {
            content.background(AgentHistoryPinDropLayer(
                handler: AgentHistoryPinDropHandler(drag: drag, pins: pins, pinned: pinned,
                                                    pinnedCollapsed: pinnedCollapsed, layout: layout)))
        } else {
            content
        }
    }
}

/// 落点的判断：拖动悬在列表上的哪里、松手时改什么。位置是列表内容的坐标（`AgentHistoryPinDragModel.space`，y 向下）。
@MainActor
struct AgentHistoryPinDropHandler {
    let drag: AgentHistoryPinDragModel
    let pins: AgentHistoryPins
    let pinned: [AgentHistorySessionFile]
    let pinnedCollapsed: Bool
    /// 此刻列表的行（松手时按它记下每一行画在哪，见 `perform`）。nil = 不记，落下时直接动画。
    var layout: AgentHistoryPinShiftLayout? = nil

    /// 悬在 `location`：记下落点，返回接不接。
    @discardableResult
    func update(at location: CGPoint) -> AgentHistoryPinDrop {
        guard drag.ownsCurrentDrag else {
            drag.setTarget(nil)
            return .none
        }
        let drop = drag.drop(at: location, pinned: pinned, pinnedCollapsed: pinnedCollapsed)
        drag.setTarget(drop)
        return drop
    }

    func exit() { drag.setTarget(nil) }

    /// 在 `location` 松手：改置顶。没改（不是这个列表起的、落在不改的地方）返回 false。
    func perform(at location: CGPoint) -> Bool {
        guard drag.ownsCurrentDrag, let key = drag.dragging else { return false }
        let drop = drag.drop(at: location, pinned: pinned, pinnedCollapsed: pinnedCollapsed)
        guard drop != .none else {
            withAnimation(AgentHistoryPinDragModel.motion) { drag.land(key) }
            return false
        }
        guard let layout else {
            withAnimation(AgentHistoryPinDragModel.motion) {
                drag.land(key)
                apply(drop, key: key)
            }
            return true
        }
        // 分两拍（2026-12-11 用户：从下面拖进「置顶」松手时还有残影）。插进「置顶」、从原来那一组拿走会真的改懒栈的布局：
        // 中间那些行换了位置，带着动画改，懒栈就把它们画成旧位置淡出、新位置淡入的重影（拖得越远、隔的行越多）。
        // 第一拍不带动画改布局，每一行先按松手前画在的地方挪回去（`settling`），看着一点没动；下一拍只把这些偏移
        // 动画归零，真要挪的行（原位置拿走后下面要补上来的）滑过去，不碰布局。
        let shown = layout.drawnY(plan: layout.plan(target: drag.target, dragging: key))
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            drag.land(key, settling: shown)
            apply(drop, key: key)
        }
        // 等一帧：和第一拍并进同一次更新的话，布局的改动又跟着这次的动画走了。
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) {
            withAnimation(AgentHistoryPinDragModel.motion) { drag.finishSettling() }
        }
        return true
    }

    private func apply(_ drop: AgentHistoryPinDrop, key: AgentHistoryPinKey) {
        switch drop {
        case .pin(let index): pins.place(key, at: index, visible: pinned.map(AgentHistoryPinKey.init))
        case .unpin: pins.unpin(key)
        case .none: break
        }
    }
}

private struct AgentHistoryPinDropLayer: NSViewRepresentable {
    let handler: AgentHistoryPinDropHandler

    func makeNSView(context: Context) -> AgentHistoryPinDropLayerView {
        let view = AgentHistoryPinDropLayerView()
        view.handler = handler
        return view
    }

    func updateNSView(_ nsView: AgentHistoryPinDropLayerView, context: Context) {
        nsView.handler = handler
    }
}

/// 垫在列表背后、和列表内容一样大的落点。点击照常穿过（`hitTest` 返回 nil），拖放照样送到这里（系统找落点不看 `hitTest`）。
final class AgentHistoryPinDropLayerView: NSView {
    var handler: AgentHistoryPinDropHandler?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([NSPasteboard.PasteboardType(UTType.utermAgentHistoryPin.identifier)])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 与列表内容的坐标（`AgentHistoryPinDragModel.space`）同向：y 自顶部向下。
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func location(_ info: any NSDraggingInfo) -> CGPoint { convert(info.draggingLocation, from: nil) }

    private func proposal(_ info: any NSDraggingInfo) -> NSDragOperation {
        guard let handler else { return [] }
        return handler.update(at: location(info)) == .none ? [] : .move
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { proposal(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { proposal(sender) }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { handler?.exit() }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        handler?.perform(at: location(sender)) ?? false
    }
}

/// 落点那一条的位置：拖动悬在列表上时才出来。拖动的状态只在这里和 `AgentHistoryPinDragRowState` 里读——
/// 落点每变一次只重画这几处，不连带整个列表（列表那一层要按上千份记录分组，拖动时每一下都重算就掉帧）。
private struct AgentHistoryPinDropStripSlot: View {
    let drag: AgentHistoryPinDragModel

    var body: some View {
        if drag.isOver {
            AgentHistoryPinDropStrip(isTargeted: drag.target == .pin(index: 0))
                .modifier(AgentHistoryPinFrameProbe(drag: drag, slot: .strip))
        }
    }
}

/// 一行在拖动置顶时的样子：被拖着、悬在列表上时，「置顶」里的那一行藏起来（空档跟着光标走，像把它从组里拿了出来），
/// 别的组里的淡下去（松手只是置顶，它还在原处）。只改透明度、不改大小：让开是 `AgentHistoryPinShift` 挪过去画的。
///
/// 藏起来、再出来都不跟着让开的动画淡出淡入（2026-12-11 用户录屏：淡到一半的字和正滑进这一格的那一行的字叠在一起）：
/// - 拖起来当场藏掉（卡片已经在光标底下了）；
/// - 没落下、行都回原位时，等占着它那一格的行让开了再出来（`AgentHistoryPinDragModel.reappear`）；
/// - 松手落进「置顶」那一拍不带动画（`AgentHistoryPinDropHandler.perform`），当场出现在空档里；
/// - 松手落回原来那一组（拖出「置顶」，取消置顶）：那一格上还画着别的行（它下面的行第二拍才滑下去给它让位置），
///   先不画（`settling` 里没有它这一行的记录：它是这一拍才有的），第二拍等让开了再出来。
private struct AgentHistoryPinDragRowState: ViewModifier {
    let drag: AgentHistoryPinDragModel
    let key: AgentHistoryPinKey
    let inPinned: Bool
    /// 这一行在拍平列表里的 ID（`AgentHistoryListRow.id`）。
    let rowID: String

    func body(content: Content) -> some View {
        let lifted = drag.isLifted(key)
        let awaitsRoom = !inPinned && drag.landed == key && drag.settling.map { $0[rowID] == nil } == true
        let hidden = awaitsRoom || (lifted && inPinned)
        content
            .opacity(hidden ? 0 : (lifted ? 0.4 : 1))
            .transaction(value: hidden) { transaction in
                guard !transaction.disablesAnimations, transaction.animation != nil else { return }
                transaction.animation = hidden ? nil : AgentHistoryPinDragModel.reappear
            }
    }
}

/// 拖动置顶时各行怎么让开：按「行」算，每一行挪几行（`AgentHistoryRowLayout` 的定高行距）、空档画在哪一行上。
///
/// 只挪画出来的位置（`.offset`），不改布局：在懒栈里改行高（插一行空档、把被拖的那一行收起来），懒栈不会把下面的行
/// 滑过去，而是旧位置淡出一份、新位置淡入一份（2026-12 用户录屏逐帧看到的重影，而且要过好几帧才开始动）。
nonisolated struct AgentHistoryPinShiftLayout: Equatable {
    /// 「置顶」组里的会话（按顺序）和它们在拍平列表里的下标。组收着时为空：不让。
    let pinnedKeys: [AgentHistoryPinKey]
    let pinnedRows: [Int]
    let rowCount: Int
    /// 每一行的 ID 与在布局里的上沿（行容器坐标，见 `AgentHistoryRowLayout.yRange`）：松手时记下各行画在哪用。
    let rowIDs: [String]
    let rowTops: [CGFloat]

    init(pinnedKeys: [AgentHistoryPinKey], pinnedRows: [Int], rowCount: Int,
         rowIDs: [String] = [], rowTops: [CGFloat] = []) {
        self.pinnedKeys = pinnedKeys
        self.pinnedRows = pinnedRows
        self.rowCount = rowCount
        self.rowIDs = rowIDs
        self.rowTops = rowTops
    }

    @MainActor
    init(rows: [AgentHistoryListRow<AgentHistoryRunRow>]) {
        let layout = AgentHistoryRowLayout(rows: rows)
        self.init(generic: rows, rowTops: rows.indices.map { layout.yRange(at: $0).lowerBound })
    }

    /// 每一行此刻画在的纵坐标（布局位置加上让开挪的）。
    @MainActor
    func drawnY(plan: Plan) -> [String: CGFloat] {
        let stride = AgentHistoryRowLayout.rowHeight + AgentHistoryRowLayout.spacing
        var drawn: [String: CGFloat] = [:]
        for (index, id) in rowIDs.enumerated() where index < rowTops.count && index != plan.liftedRow {
            drawn[id] = rowTops[index] + CGFloat(Self.shift(index, in: plan)) * stride
        }
        // 组里被拖着的那一行藏着，屏幕上代替它的是空档：记空档的位置。落回组里就落在空档上——偏移为零，当场出现，
        // 别的行一动不动。记成它藏起来之前的那一格的话，松手时它先在旧位置冒出来、压着别的行一路滑到新位置
        // （2026-12-11 用户录屏）。没有空档（正拖出组）就不记：松手后组里没有这一行了。
        if let lifted = plan.liftedRow, lifted < rowIDs.count, let gap = plan.gapRow, gap < rowTops.count {
            let above = rowTops[gap] + CGFloat(Self.shift(gap, in: plan)) * stride
            drawn[rowIDs[lifted]] = above + (plan.above ? -stride : stride)
        }
        return drawn
    }

    init<Run>(generic rows: [AgentHistoryListRow<Run>], rowTops: [CGFloat] = []) {
        var keys: [AgentHistoryPinKey] = [], indices: [Int] = []
        for (index, row) in rows.enumerated() {
            guard case .file(let file, let inPinned, _) = row else { continue }
            // 「置顶」一组在最上面：出了组就不用再往下看。
            guard inPinned else { if !keys.isEmpty { break } else { continue } }
            keys.append(AgentHistoryPinKey(file))
            indices.append(index)
        }
        self.init(pinnedKeys: keys, pinnedRows: indices, rowCount: rows.count,
                  rowIDs: rows.map(\.id), rowTops: rowTops)
    }

    struct Plan: Equatable {
        /// 空档画在这一行上；`above`：画在它上面一格（否则下面一格：组是列表最后一样、后面没有行了）。
        var gapRow: Int?
        var above = true
        /// 藏起来的那一行（在组里被拖着的）：它后面的行都往上挪一行。
        var liftedRow: Int?

        static let none = Plan()
    }

    func plan(target: AgentHistoryPinDrop?, dragging: AgentHistoryPinKey?) -> Plan {
        guard let target, let dragging, !pinnedKeys.isEmpty else { return .none }
        var plan = Plan()
        plan.liftedRow = pinnedKeys.firstIndex(of: dragging).map { pinnedRows[$0] }
        guard case .pin(let index) = target else { return plan }
        let others = zip(pinnedKeys, pinnedRows).filter { $0.0 != dragging }.map(\.1)
        if index < others.count {
            plan.gapRow = others[index]
        } else if let last = others.last {
            if last + 1 < rowCount {
                plan.gapRow = last + 1
            } else {
                plan.gapRow = last
                plan.above = false
            }
        } else {
            // 组里只有被拖的这一个：空档就在它原来那一格。
            plan.gapRow = plan.liftedRow
        }
        return plan
    }

    /// 第 `row` 行往下挪几行（负数往上）。
    static func shift(_ row: Int, in plan: Plan) -> Int {
        var shift = 0
        if let gap = plan.gapRow, plan.above ? row >= gap : row > gap { shift += 1 }
        if let lifted = plan.liftedRow, row > lifted { shift -= 1 }
        return shift
    }
}

/// 挂在拍平列表的每一行上：拖动置顶悬在列表上时按 `AgentHistoryPinShiftLayout` 挪开、在让出来的那一格画空档。
/// 动画由改落点的那一处给（`AgentHistoryPinDragModel.motion`），整个列表一起滑。
///
/// 被拖的那一行在旧位置消失、在新位置出现都不淡入淡出：它在列表里已经藏起来 / 淡下去了，新位置那里空档正等着它，
/// 再淡一下就是一份重影（2026-12 用户录屏）。别的行照旧（展开 / 收起分组时淡入淡出）。
private struct AgentHistoryPinShift: ViewModifier {
    let drag: AgentHistoryPinDragModel
    let index: Int
    /// 记录行是哪一个会话；组标题、跑着的会话那一行为 nil。
    let key: AgentHistoryPinKey?
    let layout: AgentHistoryPinShiftLayout
    let enabled: Bool

    /// 刚松手那一拍：这一行先回到松手前画在的地方（新出现的行没有记录，照新位置画）。
    private var settlingOffset: CGFloat? {
        guard let settling = drag.settling, index < layout.rowIDs.count, index < layout.rowTops.count,
              let shown = settling[layout.rowIDs[index]] else { return nil }
        return shown - layout.rowTops[index]
    }

    func body(content: Content) -> some View {
        if enabled {
            let plan = layout.plan(target: drag.target, dragging: drag.dragging)
            let stride = AgentHistoryRowLayout.rowHeight + AgentHistoryRowLayout.spacing
            content
                .overlay(alignment: .top) {
                    if plan.gapRow == index {
                        AgentHistoryPinDropPreview().offset(y: plan.above ? -stride : stride)
                    }
                }
                .offset(y: settlingOffset ?? CGFloat(AgentHistoryPinShiftLayout.shift(index, in: plan)) * stride)
                .transition(key != nil && (key == drag.dragging || key == drag.landed) ? .identity : .opacity)
        } else {
            content
        }
    }
}

extension AgentHistoryListRow {
    /// 记录行是哪一个会话（拖动置顶认它）；别的行为 nil。
    var pinKey: AgentHistoryPinKey? {
        if case .file(let file, _, _) = self { return AgentHistoryPinKey(file) }
        return nil
    }
}

/// 拖进「置顶」时落点那里让出的一格空档：浅灰（用户定，不用强调色）。
private struct AgentHistoryPinDropPreview: View {
    var body: some View {
        RoundedRectangle(cornerRadius: AgentHistoryListStyle.platform.rowRadius, style: .continuous)
            .fill(UD.fillSoft)
            .frame(height: AgentHistoryRowLayout.rowHeight)
            .frame(maxWidth: .infinity)
            .transition(.opacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 还没有置顶的会话、正拖着一个会话时列表顶上那一条：「拖到这里置顶」，拖到上面时高亮。
private struct AgentHistoryPinDropStrip: View {
    let isTargeted: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "pin")
                .font(.system(size: 11, weight: .medium))
            Text(AgentHistoryText.dropToPin)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isTargeted ? UD.accent : UD.text3)
        .frame(maxWidth: .infinity)
        .frame(height: 30)
        .background { RoundedRectangle(cornerRadius: 6).fill(isTargeted ? UD.accentSoft : UD.fillSoft) }
        // 盖在列表上（不占位置）：底下垫一层不透明的，免得透出下面那一行的字。
        .background { RoundedRectangle(cornerRadius: 6).fill(UD.card) }
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 对话

struct AgentTranscriptPane: View {
    let transcript: AgentTranscriptModel
    let metadata: AgentHistorySessionMetadata?
    let canResume: Bool
    /// 这个会话正在 Code 标签页里跑着：按钮是「返回终端」。
    var isRunning = false
    let onResume: () -> Void
    /// 子代理的记录：回到上一层。主对话为 nil。
    var onBack: (() -> Void)? = nil
    var onOpenSubagent: (AgentSubagentLink) -> Void = { _ in }
    /// 从搜索命中处打开的：换回从末尾打开。
    var onJumpToLatest: () -> Void = {}
    /// 这份记录是「接着往下聊」串起来的几份之一：顶上给一条，能翻到之前 / 后来那段（见 `AgentHistoryContinuation`）。
    var continuation: AgentHistoryContinuation.Link? = nil
    var onOpenPart: (AgentHistorySessionFile) -> Void = { _ in }

    @Environment(\.agentHistoryHeaderDivider) private var showsHeaderDivider
    /// 记录整份画成一个 Metal 文档（默认开；关了用旧的记录视图，留一个版本作退路）。
    @AppStorage(DefaultsKey.transcriptMetalRenderer) private var usesMetalRenderer = true

    var body: some View {
        VStack(spacing: 0) {
            header
            if showsHeaderDivider { Rectangle().fill(UD.border).frame(height: 1) }
            AgentTranscriptBanners(transcript: transcript, continuation: continuation,
                                   onJumpToLatest: onJumpToLatest, onOpenPart: onOpenPart)
            // 第一页回来之前（读取中、出错）照旧由 `AgentTranscriptMessages` 画那一行。
            if usesMetalRenderer, !transcript.items.isEmpty {
                AgentTranscriptMetalMessages(transcript: transcript, onOpenSubagent: onOpenSubagent)
            } else {
                AgentTranscriptMessages(transcript: transcript, onOpenSubagent: onOpenSubagent)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            if let onBack {
                Button(action: onBack) {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.udPlain)
                .iconButtonHover(cornerRadius: 6)
                .help(AgentHistoryText.backToParent)
                .accessibilityLabel(Text(AgentHistoryText.backToParent))
            }
            AgentTranscriptTitleBlock(transcript: transcript, metadata: metadata)
            Spacer(minLength: 8)
            Menu {
                AgentTranscriptCopyItems(transcript: transcript)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 28, height: 26)
            .help(String(localized: "拷贝"))
            // 子代理的记录只读：不能单独继续。
            if transcript.subagent == nil, isRunning {
                UDButton(title: AgentHistoryText.backToTerminal, systemImage: "terminal", action: onResume)
                    .help(String(localized: "这个会话正在这个标签页里运行，回到它的终端",
                                 comment: "Code 标签页：看记录时回到正在跑的那个终端"))
            } else if transcript.subagent == nil {
                UDButton(title: String(localized: "继续这个会话"), systemImage: "play.fill", action: onResume)
                    .disabled(!canResume)
                    .help(AgentHistoryText.resumeHelp(transcript.file.tool, canResume: canResume))
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
    }
}

/// 往上翻着时末尾来了新内容：底部的「有新消息」，点了跳到底。
struct AgentNewMessagesPill: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(AgentHistoryText.newMessages)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(UD.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            // 浮层的底色（浅色下是白的），不用强调色整块铺：它盖在对话上，只是个提示。
            .background { Capsule().fill(UD.overlay) }
            .overlay { Capsule().strokeBorder(UD.border, lineWidth: 1) }
            .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.udPlain)
    }
}

/// 派子代理的调用下面的入口：点进去看那个子代理自己的记录。
struct AgentSubagentEntry: View {
    let link: AgentSubagentLink
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.turn.down.right")
                    .flipsForRightToLeftLayoutDirection(true)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(UD.accent)
                Text(AgentHistoryText.subagentEntry)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(UD.accent)
                let detail = AgentHistoryText.subagentEntryDetail(link)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(UD.text4)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.forward")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(UD.text4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background { RoundedRectangle(cornerRadius: 6).fill(UD.accentSoft) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - 共用视图的平台一层（iOS 在 `ClaudeHistoryTab.swift` 里有同名的一份，见 `AgentTranscriptMessages`、`AgentHistoryListViews`）

/// 空状态。
struct AgentHistoryStateView: View {
    let icon: AgentHistoryStateIcon
    let title: String
    let detail: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        RemoteMacStateView(systemImage: symbol, title: title, detail: detail) {
            if let actionTitle, let action { UDButton(title: actionTitle, action: action) }
        }
    }

    private var symbol: String {
        switch icon {
        case .warning: return "exclamationmark.triangle"
        case .search: return "magnifyingglass"
        case .empty: return "tray"
        case .conversation: return "text.bubble"
        }
    }
}

/// 读取中（整块）。
struct AgentHistoryProgressView: View {
    let text: String

    var body: some View { RemoteMacProgressView(text: text) }
}

/// 读取中（列表里的一小块）。
struct AgentHistorySpinner: View {
    var body: some View { UDIndeterminateBar().frame(width: 120) }
}

/// 横条、加载控件上的次要按钮。
struct AgentHistoryActionButton: View {
    let title: String
    let icon: AgentHistoryActionIcon
    let action: () -> Void

    var body: some View {
        UDButton(title: title, style: .secondary, systemImage: symbol, action: action)
    }

    private var symbol: String? {
        switch icon {
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        case .toLatest: return "arrow.down.to.line"
        case .retry: return nil
        }
    }
}

/// 列表、搜索结果里的一句警示（搜索出错）。
struct AgentHistoryWarningNote: View {
    let text: String

    var body: some View {
        SettingsInlineNote(tone: .warning, text: text)
            .padding(.horizontal, 4)
    }
}

extension View {
    /// 右键「拷贝文字」。文字点了才取。
    func agentTranscriptCopyMenu(_ text: @escaping () -> String) -> some View {
        contextMenu {
            Button(String(localized: "拷贝文字")) { AgentHistoryPasteboard.copy(text()) }
        }
    }

    /// 行、可展开那一行的按钮：不带按下的效果（悬停、选中的底色由行自己画）。
    func agentHistoryPressStyle() -> some View {
        buttonStyle(.udPlain)
    }

    /// 列表一行的菜单（`AgentHistoryRowMenuContent`）：Mac 上是右键菜单。
    func agentHistoryRowMenu<Menu: View>(@ViewBuilder _ menu: () -> Menu) -> some View {
        contextMenu(menuItems: menu)
    }

    func agentHistoryScrollChrome() -> some View { self }
}

/// 拖动置顶时跟着光标的那一行：不透明、带阴影的卡片（不然字直接叠在别的行上，两行重影读不清）。
struct AgentHistorySessionRowPreview: View {
    let history: AgentHistoryModel
    let file: AgentHistorySessionFile
    var showsTool = false
    /// 列表里这一行有多宽：卡片同宽，拖起来不缩小。量到之前用 `AgentHistoryPinDragPreview.width`。
    var width: CGFloat? = nil

    var body: some View {
        AgentHistorySessionRow(history: history, file: file, metadata: history.metadata[file.path],
                               showsTool: showsTool, isSelected: false)
            .frame(width: width ?? AgentHistoryPinDragPreview.width, alignment: .leading)
            .modifier(AgentHistoryPinDragPreview())
    }
}

/// 拖动置顶时跟着光标的那张卡片：不透明的底、细描边、阴影（同 Mac 列表里拖起来的行）。
struct AgentHistoryPinDragPreview: ViewModifier {
    static let width: CGFloat = 260

    func body(content: Content) -> some View {
        content
            .background { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(UD.card) }
            .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(UD.border) }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
            .padding(10)
    }
}

extension EnvironmentValues {
    /// 会话列表、对话记录顶上那一行下面画不画横线。Code 标签页里不画（侧栏与右边的标题行连成一片）；
    /// 独立的历史会话窗口照旧画。
    @Entry var agentHistoryHeaderDivider = true
}

/// 会话列表顶部的尺寸。单独放：列表是泛型（`TopSection`），泛型类型里不能有静态存储属性，外面也不用写泛型参数。
enum AgentHistorySessionListMetrics {
    /// 顶上那一行控件的高度（搜索框的高度）。
    static let controlRowHeight: CGFloat = 32
    static let headerVerticalPadding: CGFloat = 6
    /// 列表顶部那一行的高度（不算分隔线）。Code 标签页右边跑着的会话顶上那一条与它等高，中间的竖线上下贯通。
    static let headerHeight: CGFloat = controlRowHeight + headerVerticalPadding * 2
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
