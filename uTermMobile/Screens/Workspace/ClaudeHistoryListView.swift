import UDesignKit
import SwiftUI
import SwiftData
import Observation
import UIKit

// MARK: - 会话列表

/// 会话列表：顶上「分组与显示」菜单、「＋」新会话、刷新，下面搜索框；再下面按分组列（组可以折起来），搜索时换成搜索结果。
/// 分组方式与「只看哪几种工具」和 Mac 同一对偏好键、同一套编解码（`AgentHistoryListPreferences`）。
struct ClaudeHistoryList: View {
    let history: AgentHistoryModel
    let newSession: AgentHistoryNewSession?
    @Binding var reveal: AgentHistoryReveal?
    /// Code 里跑着的会话：不另起一块，就在它那份记录平常的那一行上（置顶了在「置顶」，否则在它那一组），
    /// 行上标它此刻的状态，点一下回到它的终端；列表里没有行的（还没对上记录的新会话）放在列表最顶上。
    /// 规则同 Mac（`AgentHistoryRunPlacement`）。
    var code: CodeTabRuns? = nil
    /// 继续一个会话（长按菜单里那一项）；nil = 这台主机继续不了，不出。
    var onResume: ((AgentHistorySessionFile) -> Void)? = nil
    /// 并排着、详情露着一份记录或一个会话：顶上出「收起列表」。
    var onCollapse: (() -> Void)? = nil

    @AppStorage(DefaultsKey.agentHistoryGrouping) private var groupingRaw = AgentHistoryGrouping.default.rawValue
    @AppStorage(DefaultsKey.agentHistoryShownTools) private var shownToolsRaw = ""
    /// 看着的那个跑着的会话那份记录还没露出来（它那一组收着、还没列到）：列表变了再试，见 `tryRevealRun`。
    @State private var pendingRunReveal: String?
    /// 点了「删除会话…」、等确认的那一份。
    @State private var pendingDelete: AgentHistorySessionFile?
    /// 右键「重命名…」：那一行原地换成输入框（共用的 `AgentHistoryRenaming`）。
    @State private var renaming = AgentHistoryRenaming()
    @Environment(\.mAccent) private var accent

    /// 列表与详情并排时不为 nil：顶上那一行放切换主机的下拉菜单，「分组与显示」收成一个图标、挪到搜索框右边。
    @Environment(\.codeHostSwitcher) private var hostSwitcher

    private var grouping: AgentHistoryGrouping {
        AgentHistoryListPreferences.effectiveGrouping(groupingRaw, isMultiTool: history.isMultiTool)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶上那一行下面不画横线（同 Mac 的 Code 窗口）。
            header
            searchBar
            // 列表读出来之前（读取中、没有记录、读不出）控制台照样在最上面；读出来之后在列表里滚。
            if let code, history.phase != .ready {
                CodeConsoleListSection(tab: code.tab).padding(.horizontal, 8)
            }
            // 搜索结果盖在列表上，列表一直挂着：清空搜索后选中的会话、滚动位置都还在。
            ZStack {
                content
                    .opacity(history.search == nil ? 1 : 0)
                    .allowsHitTesting(history.search == nil)
                    .accessibilityHidden(history.search != nil)
                if let search = history.search {
                    AgentHistorySearchResults(history: history, search: search) { file in
                        // 点开的那份正跑着：看它的记录（停在命中那里），终端还在，切回去就是。
                        guard let code, let run = code.board.run(forSession: file.path) else { return }
                        code.board.focus(run.id)
                        code.board.setShowsTerminal(run.id, false)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { history.setShownTools(AgentHistoryListPreferences.decodeTools(shownToolsRaw)) }
        .onChange(of: shownToolsRaw) { _, raw in history.setShownTools(AgentHistoryListPreferences.decodeTools(raw)) }
        .onChange(of: history.pins?.keys) { _, _ in history.readPinnedMetadata() }
        .modifier(AgentHistoryDeletePrompt(history: history, file: $pendingDelete))
        .modifier(AgentHistoryRenameFailureAlert(renaming: renaming))
    }

    private var searchBar: some View {
        @Bindable var history = history
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                MSearchField(text: $history.searchText, placeholder: AgentHistoryText.searchPlaceholder)
                    .submitLabel(.search)
                    .onSubmit { history.submitSearch() }
                if hostSwitcher != nil { optionsMenu.padding(.trailing, -6) }
            }
            if let problem = history.searchProblem {
                Text(AgentHistoryText.searchProblem(problem))
                    .font(M.sans(12.5)).foregroundStyle(M.warning)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    /// 左边是「分组与显示」菜单（字是当前的分组方式，一眼看得出按什么分的），右边「＋」。刷新不单占一个按钮：
    /// 列表下拉刷新，菜单里也有一项（同 Mac 把刷新并进了菜单）。
    /// 放在搜索框上面一行而不是和它挤一行：窄的格子（Duo 分屏 330pt）里搜索框还要留得下提示字。
    private var header: some View {
        HStack(spacing: 2) {
            if let hostSwitcher, let code {
                CodeHostRow(tab: code.tab, switcher: hostSwitcher)
            } else {
                optionsMenu
            }
            Spacer(minLength: 0)
            if let newSession { newSessionButton(newSession) }
            if let onCollapse {
                Button(action: onCollapse) {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 16, weight: .medium)).foregroundStyle(M.text2)
                        .frame(width: M.minTarget, height: M.minTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MPressStyle())
                .accessibilityLabel(Text("收起会话列表", comment: "Code：列表与对话并排时把列表收起来"))
            }
        }
        .padding(.trailing, 4)
    }

    /// 刷新、分组方式、只看哪几种工具（不止一种工具时才有）、恢复默认。同 Mac。
    /// 「显示」里某种工具的勾。勾的是此刻实际显示的（没存过 = 全部）；点一下按 `toggling` 的规则算下一份
    /// （不会一种都不剩）再存，不是单纯的集合加减，所以不直接绑偏好。
    private func toolShownSwitch(_ tool: AgentHistoryTool, effective: Set<AgentHistoryTool>) -> Binding<Bool> {
        Binding(get: { effective.contains(tool) }, set: { _ in
            let next = AgentHistoryListing.toggling(tool, shown: history.shownTools, available: history.availableTools)
            shownToolsRaw = AgentHistoryListPreferences.encodeTools(next)
        })
    }

    /// 只看了其中几种工具（不是全部）。
    private var showsSomeTools: Bool {
        history.isMultiTool && history.effectiveTools.count < history.availableTools.count
    }

    private var optionsMenu: some View {
        MMenu {
            Button { Task { await history.reload() } } label: {
                Label(String(localized: "刷新"), systemImage: "arrow.clockwise")
            }
            Section {
                Picker(selection: $groupingRaw.resolved {
                    AgentHistoryListPreferences.effectiveGrouping($0, isMultiTool: history.isMultiTool)
                }) {
                    ForEach(AgentHistoryListPreferences.groupingChoices(isMultiTool: history.isMultiTool)) { choice in
                        Text(AgentHistoryText.groupingName(choice)).tag(choice)
                    }
                } label: {
                    Text("分组方式", comment: "历史会话列表菜单：按什么分组")
                }
                .pickerStyle(.inline)
            } header: {
                Text("分组方式", comment: "历史会话列表菜单：按什么分组")
            }
            if history.isMultiTool {
                Section(String(localized: "显示", comment: "历史会话列表菜单：只看哪几种编码工具")) {
                    let effective = history.effectiveTools
                    ForEach(history.availableTools) { tool in
                        Toggle(tool.displayName, isOn: toolShownSwitch(tool, effective: effective))
                        // 不许一种都不勾：只剩它时它点不掉。
                        .disabled(effective == [tool])
                    }
                }
            }
            Section {
                // 只管分组方式与「显示」，不清置顶。
                Button(String(localized: "恢复默认")) {
                    groupingRaw = AgentHistoryGrouping.default.rawValue
                    shownToolsRaw = ""
                }
            }
        } label: {
            if hostSwitcher != nil {
                // 只看了其中几种工具时染成强调色：收成图标后没有地方写个数。
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(showsSomeTools ? accent : M.text2)
                    .frame(width: M.minTarget, height: M.minTarget)
                    .contentShape(Rectangle())
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(M.text2)
                    Text(AgentHistoryText.groupingName(grouping))
                        .font(M.sans(14, weight: .semibold)).foregroundStyle(M.text)
                        .lineLimit(1)
                    // 只看了其中几种：标签上带个数，免得以为别的工具没有记录。
                    if showsSomeTools {
                        Text(verbatim: "\(history.effectiveTools.count)/\(history.availableTools.count)")
                            .font(M.mono(11.5, weight: .medium)).foregroundStyle(M.text3)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(M.text3)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: M.minTarget)
                .contentShape(Rectangle())
            }
        }
        .accessibilityLabel(Text("分组与显示"))
        .accessibilityValue(Text(AgentHistoryText.groupingName(grouping)))
    }

    /// 「＋」：Code 里弹出新会话面板（在那里选目录、选工具）；只挂列表的地方照旧是菜单——能开的工具在里面选，
    /// 开不了（不知道目录、这台主机上的工具都不能新开）时菜单里说明原因，手机上没有悬停提示，灰掉的按钮说不清为什么。
    @ViewBuilder private func newSessionButton(_ newSession: AgentHistoryNewSession) -> some View {
        if let present = newSession.present {
            Button(action: present) {
                MIcon(name: "plus", size: 15, color: M.text2, weight: .semibold)
                    .frame(width: M.minTarget, height: M.minTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .accessibilityLabel(Text(AgentHistoryText.newSession))
        } else {
            newSessionMenu(newSession)
        }
    }

    private func newSessionMenu(_ newSession: AgentHistoryNewSession) -> some View {
        let tools = history.newSessionTools(directory: newSession.directory)
        return MMenu {
            if let directory = newSession.directory, !tools.isEmpty {
                Section(AgentHistoryText.newSessionTitle(directory: directory)) {
                    ForEach(tools) { tool in
                        Button(tool.displayName) {
                            guard let command = history.newSessionCommand(tool: tool, directory: directory) else { return }
                            newSession.start(tool, command, directory)
                        }
                    }
                }
            } else {
                Text(newSession.directory == nil
                     ? AgentHistoryText.newSessionHelp(directory: nil)
                     : String(localized: "这台主机上的编码工具都不能在终端里新开会话"))
            }
        } label: {
            MIcon(name: "plus", size: 15, color: M.text2, weight: .semibold)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(AgentHistoryText.newSession))
    }

    private var content: some View {
        AgentHistoryListContent(history: history,
                                hasRuns: !(code?.board.runs.isEmpty ?? true) || !(code?.tab.chatPlacement.topLevel.isEmpty ?? true) || !(code?.tab.consoles.isEmpty ?? true)) {
            list(history.listSnapshot)
        }
    }

    private func list(_ snapshot: AgentHistoryListSnapshot) -> some View {
        // 快照已按有效活跃时间排好序，分组结果由模型记忆化缓存（不在视图热路径重复 O(N) 排序与分组）。
        let listed = history.groups(by: grouping)
        // 跑着的会话（含已结束、留着画面的）不另起一块：有记录的在那一行上（置顶或它那一组）；还没有记录行的（刚开的
        // 新会话）在它那一组的最上面，哪一组都对不上的才在最顶上，它那一组排在前面（同 Mac）。
        let chats = code?.tab.chatPlacement
        let placement = AgentHistoryRunPlacement(runs: (code?.board.runs ?? []).map(CodeListRun.run)
                                                     + (chats?.topLevel ?? []).map { .chat($0, path: code?.tab.record(of: $0)?.path) },
                                                 path: \.sessionPath, directory: \.directory, tool: \.tool, groups: listed)
        // 主机上在跑的会话（在别处开的也算）行右端标状态，两路合起来（同 Mac）。
        let host = snapshot.hostRunStatuses
        // 只看结束了没有（`liftingNewRuns` 只分结束与否）：不在这里读 `programReport`，Claude 每报一次状态不重排整个列表。
        let groups = AgentHistoryListing.liftingNewRuns(listed, placement: placement, status: {
            $0.isEnded ? .ended : .unreported
        })
        let focusedRunPath = code?.board.focused?.sessionPath ?? code?.tab.selectedChat.flatMap { code?.tab.record(of: $0)?.path }
        // 看着的新会话放在哪一组（它那一组收着就打开）。
        let focusedID = code?.board.focusedID ?? code?.tab.selectedChatID
        let focusedLeadingGroup = placement.groupID(ofLeading: { $0.id == focusedID })
        // 拍平成一个数组：懒栈里一个 `ForEach`、每个元素一个视图（见 `AgentHistoryListRow`）。
        let rows = AgentHistoryListing.rows(groups: groups, placement: placement, tool: \.tool,
                                            collapsed: history.collapsedGroups, isMultiTool: history.isMultiTool,
                                            children: { run, path in
                                                (chats?.tasks(under: run?.id, record: path) ?? []).map { .chat($0, path: nil) }
                                            })
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if let code { CodeConsoleListSection(tab: code.tab) }
                    ForEach(rows) { item in
                        listRow(item, placement: placement, host: host)
                    }
                    AgentHistoryListFooter(history: history, listedCount: snapshot.visibleFiles.count)
                }
                .padding(8)
            }
            .mKeepsScrollContentInSafeArea()
            // 侧栏的行是懒加载的，内容高度边滚边估、边展开收起边变，滚动条的长短和位置一跳一跳的（用户报的）；
            // 同 Mac 侧栏不显示滚动条。
            .scrollIndicators(.never)
            // 下拉刷新：重新列项目与会话（读过的信息按缓存复用）。
            // 下拉刷新：列表不换成「正在读取…」（那样内容会消失一下、转圈跟着闪），安静地重列。
            .refreshable { await history.reload(showsLoading: false) }
            .onChange(of: reveal, initial: true) { _, _ in tryReveal(groups, proxy: proxy) }
            // 看着一个跑着的会话（新会话刚对上记录、重新打开后还原……）：它那一组收着就打开。
            .onChange(of: focusedRunPath, initial: true) { _, path in
                pendingRunReveal = path
                tryRevealRun(groups, proxy: proxy)
            }
            .onChange(of: focusedLeadingGroup, initial: true) { _, id in
                if let id { history.collapsedGroups.remove(id) }
            }
            .onChange(of: groups.map(\.id)) { _, _ in
                tryReveal(groups, proxy: proxy)
                tryRevealRun(groups, proxy: proxy)
            }
        }
    }

    /// 拍平后的一行。外面包一层 `VStack`：懒栈里每个元素是一个视图，不是裸 `switch`（裸的走慢路径）。
    /// 组标题上的状态点只在收起时、在组标题自己的闭包里读 `programReport`。
    private func listRow(_ item: AgentHistoryListRow<CodeListRun>,
                         placement: AgentHistoryRunPlacement<CodeListRun>,
                         host: [String: CodeRunStatus]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            switch item {
            case .run(let run, let showsTool):
                switch run {
                case .run(let run): if let code { unlistedRunRow(run, code: code, showsTool: showsTool) }
                case .chat(let chat, _): if let code { MobileAgentSessionRow(tab: code.tab, session: chat, showsTool: showsTool) }
                }
            case .pinDropAnchor:
                EmptyView()
            case .header(let group, let collapsed):
                AgentHistoryGroupHeader(group: group, collapsed: collapsed, runs: {
                    guard collapsed else { return [] }
                    return placement.statuses(in: group, status: { $0.status }, host: { host[$0] })
                }) {
                    toggle(group.id)
                }
            case .file(let file, _, let showsTool):
                row(file, showsTool: showsTool, run: placement.inList[file.path], host: host[file.path])
            }
        }
    }

    /// 跑着、列表里没有它记录行的会话那一行（列表最顶上，或者它那一组的最上面）。
    private func unlistedRunRow(_ run: CodeRunBoard<TermTab>.Run, code: CodeTabRuns, showsTool: Bool) -> some View {
        Button { code.tab.focusRun(run.id) } label: {
            CodeUnlistedRunRow(code: code, run: run, showsTool: showsTool,
                               selected: code.board.focusedID == run.id && run.showsTerminal)
        }
        .buttonStyle(MPressStyle())
        .modifier(ClaudeHistoryRowMenu(pins: nil, file: nil, isRunning: run.isRunning) {
            code.tab.endRun(run.id)
        })
    }

    /// 一行会话：点一下看它；长按菜单「置顶」/「取消置顶」（iOS 不做拖动排序：会和滚动、标签拖动抢手势），在跑的还有「结束会话」。
    /// `run`：这份记录正在 Code 里跑着——行上写它此刻的状态，点一下回到它的终端（同最顶上那几行）。
    /// `host`：主机上那个会话此刻的状态（在别处开的也有）：只影响行右端的标记，操作照旧只对 `run` 有。
    private func row(_ file: AgentHistorySessionFile, showsTool: Bool,
                     run: CodeListRun?, host: CodeRunStatus?) -> some View {
        let showsItsTerminal = run.map { $0.isShown(in: code) } ?? false
        let label = AgentHistorySessionRow(
            history: history, file: file, metadata: history.metadata[file.path], showsTool: showsTool,
            isSelected: showsItsTerminal || history.selectedFile?.path == file.path,
            status: {
                CodeRunStatus.merging(run?.status, host: host)
            },
            renaming: renaming)
        return Group {
            // 正在原地改名的那一行不包在按钮里：点输入框是改字，不是打开会话。
            if renaming.editing?.path == file.path {
                label
            } else {
                Button {
                    if let code, let run {
                        run.show(in: code.tab)
                    } else if let code {
                        code.tab.select(file)
                    } else {
                        history.select(file)
                    }
                } label: {
                    label
                }
                .buttonStyle(MPressStyle())
            }
        }
        .modifier(ClaudeHistoryRowMenu(history: history, pins: history.pins, file: file, isRunning: run.map { !$0.isEnded } ?? false,
                                       onResume: onResume, onDelete: { pendingDelete = $0 },
                                       onRename: { renaming.start($0) }) {
            if let code, let run { run.end(in: code.tab) }
        })
    }

    /// 看着的那个跑着的会话那一行在一个收着的组里：打开那一组、滚到它（不收着就不动）。那份记录还没列到的，等列表变了再试。
    private func tryRevealRun(_ groups: [AgentHistoryGroup], proxy: ScrollViewProxy) {
        guard let path = pendingRunReveal, let id = AgentHistoryListing.groupID(ofRecord: path, in: groups) else { return }
        pendingRunReveal = nil
        guard history.collapsedGroups.contains(id) else { return }
        history.collapsedGroups.remove(id)
        // 行的 id 就是记录的路径（`AgentHistorySessionFile.id`）。
        Task { @MainActor in proxy.scrollTo(path) }
    }

    /// 定位到终端当前目录那一组：展开它并滚过去。还没列到它就等列表变了再试；不按项目分组时不动（同 Mac）。
    private func tryReveal(_ groups: [AgentHistoryGroup], proxy: ScrollViewProxy) {
        guard let request = reveal, grouping == .project,
              let id = AgentHistoryListing.groupID(containing: request.directory, in: groups) else { return }
        reveal = nil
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

/// 行的长按菜单：条目见共享的 `AgentHistorySessionMenuItem`，按钮是共享的 `AgentHistoryRowMenuContent`（同 Mac 的右键菜单）。
/// 菜单条目、标题与置顶态全部延迟到弹出菜单的闭包里再求值，滚动构建行体时零开销。一项都没有时没有菜单。
struct ClaudeHistoryRowMenu: ViewModifier {
    typealias Item = AgentHistorySessionMenuItem

    /// 供弹出菜单时懒查 `canDelete` / `canRename` / 标题；直接指定固定布尔值（测试等）时可为 nil。
    var history: AgentHistoryModel? = nil
    /// nil = 这个列表不能置顶（没有主机标识）。
    let pins: AgentHistoryPins?
    /// nil = 没有记录的行（列表最顶上还没对上记录的新会话），不能置顶。
    let file: AgentHistorySessionFile?
    /// 在 Code 里跑着（已结束的那一行上有「回到记录」「关闭」，不再出「结束会话」）。
    let isRunning: Bool
    /// 能不能删这一份（`history` 为 nil 时生效）。
    var canDelete = false
    /// 能不能改名（`history` 为 nil 时生效）。
    var canRename = false
    /// 这一行显示的名字（`history` 为 nil 时生效）。
    var title: String? = nil
    /// 继续这个会话；nil = 不出这一项。
    var onResume: ((AgentHistorySessionFile) -> Void)? = nil
    /// 点了「删除会话…」：交给列表去确认。
    var onDelete: (AgentHistorySessionFile) -> Void = { _ in }
    /// 点了「重命名…」：交给列表弹输入框。
    var onRename: (AgentHistorySessionFile) -> Void = { _ in }
    let onEnd: () -> Void

    func body(content: Content) -> some View {
        // 有记录的行至少包含「拷贝会话名」，不会为空；无记录的新会话只在运行中才有「结束会话」。
        if file == nil && !isRunning {
            content
        } else {
            content.agentHistoryRowMenu {
                menuContent()
            }
        }
    }

    @ViewBuilder
    private func menuContent() -> some View {
        let pinned = file.map { pins?.isPinned($0) ?? false } ?? false
        let allowDelete = file.flatMap { f in history?.canDelete(f) } ?? canDelete
        let allowRename = file.flatMap { f in history?.canRename(f) } ?? canRename
        let resolvedTitle = title ?? file.map { AgentHistoryText.sessionTitle($0, metadata: history?.metadata[$0.path]) } ?? ""
        let items = Item.items(hasRecord: file != nil, canResume: onResume != nil, canPin: pins != nil && file != nil,
                               isPinned: pinned, isRunning: isRunning, canDelete: allowDelete, canRename: allowRename)
        AgentHistoryRowMenuContent(items: items, file: file, title: resolvedTitle, pins: pins, onResume: onResume,
                                   onRename: onRename, onDelete: onDelete, onEnd: onEnd)
    }
}
