import UDesignKit
import SwiftUI
import SwiftData
import Observation
import UIKit

struct ClaudeHistorySessionBody: View {
    let tab: ClaudeHistoryTab
    /// 标签在前台、工作区没收起：打开着的对话才盯着文件末尾（实时跟随），露着的终端才算前台。
    var isActive = true
    /// 是聚焦格的前台（分屏时两格都在屏上，只有这一格的终端弹键盘）。
    var isFocused = true
    /// 用户点了这片终端（分屏时据此把焦点切到它所在的格）。
    var onInteract: (() -> Void)? = nil
    /// 请 Mac 在它的 Code 窗口里做的事没做成（`ClaudeHistoryTab+MacActions`）：由工作区屏提示。
    var onFailure: ((CodeActionFailure) -> Void)? = nil
    /// 配对的 Mac 上「继续这个会话」「＋」新会话：在那台 Mac 上开终端标签页跑这条命令（直连的主机就在这个标签页里跑）。
    /// Mac 认得 `codeTabAction` 时不走这里，请它在它的 Code 窗口里开。
    var onRun: (_ command: String, _ directory: String) -> Void

    @Environment(\.modelContext) private var context
    /// 可选：只挂列表的用例里没有注入。没有就退回 `onRun`。
    @Environment(HostKeyChallengeRelay.self) private var relay: HostKeyChallengeRelay?
    @Environment(MobileWorkspace.self) private var workspace: MobileWorkspace?
    @Environment(MobileStore.self) private var store: MobileStore?
    @Environment(\.codeHostSwitcher) private var hostSwitcher
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch tab.connection.phase {
            case .connecting:
                ClaudeHistoryProgress(text: String(localized: "正在连接…"))
            case .failed(let message):
                VStack(spacing: 0) {
                    ClaudeHistoryState(icon: "warn", title: String(localized: "无法读取历史会话"), message: message,
                                       actionTitle: String(localized: "重试")) {
                        Task { await tab.connection.open() }
                    }
                    if tab.remoteMac == nil { CodeMacRoutes(tab: tab) }
                }
            case .ready(let history):
                ClaudeHistoryBrowser(
                    history: history, canResume: tab.canResume, isActive: isActive,
                    // 「＋」不直接开：弹出新会话面板选目录、选工具（见 `CodeNewSessionPanel`）。
                    newSession: tab.canResume ? AgentHistoryNewSession(presenting: { tab.presentNewSession() }) : nil,
                    reveal: Bindable(tab).pendingReveal,
                    listCollapsed: Bindable(tab).listCollapsed,
                    code: codeRuns) { file in
                    resume(file, in: history)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 还没连上、连不上时没有列表，切换主机的下拉菜单放在同一个位置（左上角）。
        .overlay(alignment: .topLeading) {
            if let hostSwitcher, tab.connection.history == nil { CodeHostRow(tab: tab, switcher: hostSwitcher) }
        }
        .background(M.surface, ignoresSafeAreaEdges: .mSessionBody)
        // 连上（再连上）：接上那边的 `agentd`。露着才接，收事件要一直挂着请求。
        .task(id: isActive && tab.canReachChats && tab.connection.history != nil) {
            if isActive, tab.canReachChats, tab.connection.history != nil { await tab.connectChats() }
        }
        // 在后台待久了 SSH 会断：回到前台马上接回来。
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, isActive, tab.connection.history != nil, tab.canReachChats { Task { await tab.connectChats() } }
        }
        .onChange(of: tab.chatHost?.host.recordRevision ?? 0) { _, _ in Task { await tab.chatRecordsChanged() } }
        // 接管时在后台开出来的直连主机标签页：第一次露出来才连那台主机。
        .onChange(of: isActive, initial: true) { _, active in if active { tab.startIfDeferred() } }
        .mBottomPanel(item: Bindable(tab).newSessionDraft) { draft in
            if let history = tab.connection.history {
                CodeNewSessionPanel(draft: draft, history: history, connection: tab.connection, hostName: tab.hostName,
                                    note: tab.chatFallbackReason) {
                    tool, directory in
                    startNewSession(tool, in: directory, history: history)
                }
            }
        }
    }

    /// 交给列表与详情的跑着的会话。「移到新标签页」：镜像那台 Mac 的请 Mac 挪（`moveMirroredRunToTab`），其余就地挪；
    /// 挪好了展开工作区看它。
    private var codeRuns: CodeTabRuns {
        let runs = CodeTabRuns(tab: tab, isFocused: isFocused, onInteract: onInteract, onFailure: onFailure)
        guard let workspace else { return runs }
        var withMove = runs
        let store = store
        withMove.onMoveToTab = { [weak workspace] id in
            guard let workspace else { return }
            if tab.runs.run(id: id)?.isMirrored == true {
                runs.perform(failureTitle: String(localized: "无法移到新标签页")) {
                    guard let source = try await tab.moveMirroredRunToTab(id, in: workspace) else { return }
                    // Mac 推来新的列表之后它才成了终端标签页：等它出现再展开工作区（空的工作区连返回都没有）。
                    let deadline = ContinuousClock.now + ClaudeHistoryTab.macFocusTimeout
                    while workspace.existing(remote: source) == nil, ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    if workspace.existing(remote: source) != nil { store?.showWorkspace = true }
                }
            } else if tab.moveRunToTab(id, in: workspace) != nil {
                store?.showWorkspace = true
            }
        }
        return withMove
    }

    /// 面板里点了「开始」：收起面板，在选的目录里起选的工具（直连主机在这个标签页里，配对的 Mac 在它的 Code 窗口里
    /// 或者开终端标签页）。
    private func startNewSession(_ tool: AgentHistoryTool, in directory: String, history: AgentHistoryModel) {
        guard let launch = history.newSessionLaunch(tool: tool, directory: directory) else { return }
        tab.chooseNewSessionDirectory(directory)
        tab.newSessionDraft = nil
        if tab.offersInstall(then: { begin(tool, launch: launch, directory: directory) }) { return }
        begin(tool, launch: launch, directory: directory)
    }

    private func begin(_ tool: AgentHistoryTool, launch: (command: String, sessionID: String?), directory: String) {
        if tab.startChat(tool: tool, in: directory) { return }
        startNew(tool, command: launch.command, directory: directory, presetSessionID: launch.sessionID)
    }

    /// 直连主机：就在这个标签页里起终端；配对的 Mac 认得 `codeTabAction` 就请它在它的 Code 窗口里开
    /// （`ClaudeHistoryTab+MacActions`），否则（或者没注入主机密钥裁决的用例）交给 `onRun` 开终端标签页。
    private func resume(_ file: AgentHistorySessionFile, in history: AgentHistoryModel) {
        // 这份记录正在那台 Mac 的 Code 窗口里跑着（镜像过来的）：回到它的终端，不在 Mac 上再开一个。
        if tab.focusRunningMirror(for: file) { return }
        // 不用开终端的：打开它，在下面的输入框里直接说。
        if tab.canChat(with: file.tool) { return tab.select(file) }
        if tab.offersInstall(then: { resume(file, in: history) }) { return }
        guard let plan = history.resumeCommand(for: file) else { return }
        if tab.runsOnMacCodeTab {
            let (workspace, store) = (workspace, store)
            CodeTabRuns(tab: tab, onFailure: onFailure).perform(failureTitle: String(localized: "无法继续这个会话")) {
                try await tab.resumeOnMac(file, directory: plan.directory, workspace: workspace, store: store)
            }
        } else if tab.runsInPlace, let relay {
            tab.resumeInPlace(file, command: plan.command, directory: plan.directory,
                              container: context.container, relay: relay)
        } else {
            onRun(plan.command, plan.directory)
        }
    }

    /// `presetSessionID`：命令里定好的会话 ID（在这个标签页里跑的据此认记录；交给配对的 Mac 的由 Mac 自己定）。
    private func startNew(_ tool: AgentHistoryTool, command: String, directory: String, presetSessionID: String? = nil) {
        if tab.runsOnMacCodeTab {
            let (workspace, store) = (workspace, store)
            CodeTabRuns(tab: tab, onFailure: onFailure).perform(failureTitle: String(localized: "无法继续这个会话")) {
                try await tab.startOnMac(tool: tool, directory: directory, workspace: workspace, store: store)
            }
        } else if tab.runsInPlace, let relay {
            tab.startNewInPlace(tool: tool, command: command, directory: directory, presetSessionID: presetSessionID,
                                container: context.container, relay: relay)
        } else {
            onRun(command, directory)
        }
    }
}

/// 手机自己连不上这台主机时：经在线的一台 Mac 去连，记录和会话由它转。
private struct CodeMacRoutes: View {
    let tab: ClaudeHistoryTab
    @Environment(RemoteMacDirectory.self) private var directory: RemoteMacDirectory?

    var body: some View {
        let macs = (directory?.macs ?? []).filter(\.isOnline)
        VStack(spacing: 10) {
            ForEach(macs) { mac in
                MBtn(title: String(localized: "经「\(mac.name)」连接", comment: "手机连不上这台主机时：由一台在线的 Mac 转"), icon: "mac", kind: .tinted, height: 40) {
                    guard let client = directory?.client(for: mac) else { return }
                    Task { await tab.connect(through: client) }
                }
                .fixedSize()
            }
            if tab.macRoute != nil {
                MBtn(title: String(localized: "直接连接", comment: "手机：不再经 Mac 连这台主机"), icon: "server", kind: .tinted, height: 40) {
                    Task { await tab.connectDirectly() }
                }
                .fixedSize()
            }
        }
        .padding(.bottom, macs.isEmpty ? 0 : 40)
    }
}

/// Code 交给列表与详情的东西：在标签页里跑着的会话，和它们的终端怎么挂。只挂列表与记录（不在 Code 里）时为 nil。
struct CodeTabRuns {
    let tab: ClaudeHistoryTab
    var isFocused = true
    var onInteract: (() -> Void)? = nil
    /// 「移到新标签页」；nil = 不出这一项（没有工作区可放）。
    var onMoveToTab: ((UUID) -> Void)? = nil
    /// 请 Mac 做的事没做成（`ClaudeHistoryTab+MacActions`）。
    var onFailure: ((CodeActionFailure) -> Void)? = nil

    var board: CodeRunBoard<TermTab> { tab.runs }
}

/// 把「上下文」指到详情看着的那个会话的记录：控制台是它此刻那个 Claude 会话（Mac 报的最后一个会话 ID，同 Mac 的 Code 窗口），
/// 否则是露着的那个跑着的会话对上的记录。单独一层：找控制台的记录要读整张 `history.files`，列表一变只重算这一层。
private struct CodeContextSync: ViewModifier {
    let history: AgentHistoryModel
    let runPath: String?
    let consoleSession: String?
    /// 看着的会话是哪种工具的（控制台是 Claude Code，否则是露着的那个跑着的会话的）：记录还没写出来（新会话还没发过话）时
    /// 底部的额度靠它放对工具。
    let tool: AgentHistoryTool?

    func body(content: Content) -> some View {
        content
            .onChange(of: path, initial: true) { _, path in history.contextSessionPath = path }
            .onChange(of: tool, initial: true) { _, tool in history.contextSessionTool = tool }
    }

    private var path: String? {
        consoleSession.flatMap(history.path(forSessionID:)) ?? runPath
    }
}

/// 列表与详情。宽的格子（iPad、展开的 Duo 横屏）左边列表一直在、右边是详情；窄的先是列表，点一条进到详情，左上角返回列表。
/// 详情是一份记录（只读），或者在 Code 里继续着的会话的活终端（「终端 / 记录」切换）。
/// 对话里点进子代理的记录再一层层往里进，左上角一层层返回。
///
/// 列表与详情一直挂着、只按格子宽窄摆位置（看不见的移到屏外）：终端是 `UIViewRepresentable`，换一个父视图重建的话
/// SwiftUI 之后不再更新它的尺寸（分屏那次踩过），所以宽窄之间不能用 `if` 换两套视图树。
///
/// 只认 `AgentHistoryModel` 与几个回调（`code` 可以不给），不管自己被放在哪里。
struct ClaudeHistoryBrowser: View {
    let history: AgentHistoryModel
    let canResume: Bool
    var isActive = true
    /// 「＋」新会话；nil = 不出这个按钮（这台主机开不了终端）。
    var newSession: AgentHistoryNewSession? = nil
    /// 要列表定位到的目录（定位成功后由列表清掉）。
    var reveal: Binding<AgentHistoryReveal?> = .constant(nil)
    /// 并排时列表收起来了（详情顶上的按钮再展开）。只在看着一份记录或一个跑着的会话时收：什么都没选时收起来就只剩空白。
    var listCollapsed: Binding<Bool> = .constant(false)
    /// 在 Code 里跑着的会话。
    var code: CodeTabRuns? = nil
    let onResume: (AgentHistorySessionFile) -> Void

    /// 「展开会话列表」交给详情的那一个对象：一直是同一个，环境按身份比较，父视图每次重算时读它的不跟着更新。
    @State private var expandAction = CodeExpandListAction()

    /// 宽过这么多才左右并排：列表 300pt，详情至少还要 400pt 才读得下去。
    nonisolated static let sideBySideMinWidth: CGFloat = 700
    private static let listWidth: CGFloat = 300

    /// 窄屏上详情这一层露着：看着一份记录，或者看着一个跑着的会话。
    private var detailActive: Bool {
        history.transcript != nil || code?.board.focused != nil || code?.tab.selectedConsoleID != nil
            || code?.tab.selectedChatID != nil
    }
    /// 详情露着的是终端（而不是记录）。
    private var terminalShown: Bool { code?.board.focused?.showsTerminal ?? false }

    var body: some View {
        GeometryReader { geo in
            layout(size: geo.size)
        }
        // 实时跟随只在看得见时查：标签不在前台、工作区收起、App 进了后台就停（省电），回来马上查一次。
        .modifier(CodeTranscriptVisibility(history: history, active: isActive))
        // 正露着一个跑着的会话的终端、一个控制台：侧栏底部、Duo 那一列的上下文跟着它（它的记录不一定开着，镜像 Mac 的就不开）。
        .modifier(CodeContextSync(history: history, runPath: code?.tab.selectedChat.flatMap { code?.tab.record(of: $0)?.path } ?? code?.board.focused?.sessionPath,
                                  consoleSession: code?.tab.selectedConsole?.sessionIDs?.last,
                                  tool: code?.tab.selectedConsoleID != nil ? .claude
                                      : code?.tab.selectedChat?.tool ?? code?.board.focused?.tool))
        // 控制台自己的会话（跑 Workflow 的那个）不在历史列表里重复出现：控制台在列表最顶上单独一组。
        // 派出的任务在主会话下面，也不另占一行。
        .onChange(of: (code?.tab.consoleSessionIDs ?? []).union(code?.tab.chatPlacement.taskSessionIDs ?? []), initial: true) { _, ids in
            history.hiddenSessionIDs = ids
        }
        // 跑着的会话已对上记录但因活跃时间较早落出当前分页窗口时，按真实时间保底留在列表里（不掉进 `leading` 强行提到第一）。
        .onChange(of: Set(code?.board.runs.compactMap(\.sessionPath) ?? []).union(code?.tab.chatRecordPaths ?? []), initial: true) { _, paths in
            history.activeRunPaths = paths
        }
    }

    private func layout(size: CGSize) -> some View {
        let frames = CodeBrowserLayout(size: size, listWidth: Self.listWidth, sideBySideMinWidth: Self.sideBySideMinWidth,
                                       listCollapsed: listCollapsed.wrappedValue, detailActive: detailActive)
        let collapsed = frames.collapsed
        let wide = frames.wide
        let showsList = frames.showsList
        let showsDetail = frames.showsDetail
        var collapse: (() -> Void)?
        if wide && detailActive { collapse = { setListCollapsed(true) } }
        // 动作换成这一次的（不是可观察的属性，换了不引起重画）；交出去的对象不变。
        expandAction.run = { setListCollapsed(false) }
        let expand: CodeExpandListAction? = collapsed ? expandAction : nil
        return CodeBrowserColumns(frames: frames, size: size) {
            ClaudeHistoryList(history: history, newSession: newSession, reveal: reveal, code: code,
                              onResume: canResume ? onResume : nil, onCollapse: collapse)
                // 主机上在跑的会话、别的设备删掉 / 新起的会话：列表在屏上（窄屏上没被详情盖住）、标签在前台时才去看。
                .modifier(AgentHistoryListVisibility(history: history, active: isActive && showsList))
                // 不在屏上（标签不在前台、工作区收起、窄屏上被详情换下去）：定住，见 `MCoveredFreeze`。
                .mFreezesWhenCovered(!(isActive && showsList))
        } detail: {
            detail(showsBack: !wide, visible: showsDetail)
                .environment(\.codeExpandList, expand)
        }
        // 窄屏上详情盖住了列表：Code 页把导航栏和底部标签栏收起来（`CodeScreen`）。
        .preference(key: CodeDetailCoversList.self, value: showsDetail && !wide && !collapsed)
    }

    private func setListCollapsed(_ value: Bool) {
        withAnimation(.snappy(duration: 0.22)) { listCollapsed.wrappedValue = value }
    }

    /// 详情：记录（或「选择一个会话」）在下面，跑着的会话的终端各自一层盖在上面，只露出看着的那一个。
    private func detail(showsBack: Bool, visible: Bool) -> some View {
        ZStack {
            record(showsBack: showsBack)
                // 压在终端下面，或者整层不在屏上（标签不在前台、工作区收起、窄屏上被列表换下去），看不见：定住，
                // 不跟着系统的 scene 变化重排（末尾一百多行是整段排的，见 `MCoveredFreeze`）。
                .mFreezesWhenCovered(terminalShown || !(isActive && visible))
                .opacity(terminalShown ? 0 : 1)
                .allowsHitTesting(!terminalShown)
                .accessibilityHidden(terminalShown)
            if let code {
                ForEach(code.board.runs) { run in
                    let shown = visible && code.board.focusedID == run.id && run.showsTerminal
                    CodeRunPane(code: code, run: run, shown: shown, isActive: isActive && shown,
                                showsBack: showsBack)
                }
                if let chat = code.tab.selectedChat {
                    MobileAgentSessionView(tab: code.tab, session: chat, showsBack: showsBack, isActive: isActive && visible)
                        .id(chat.id)
                }
                // 配对的 Mac 上的控制台：盖在最上面（看控制台时没有选中的记录、跑着的会话）。
                if let id = code.tab.selectedConsoleID, let chat = code.tab.consoleChat(id) {
                    MobileConsoleView(tab: code.tab, consoleID: id, chat: chat, showsBack: showsBack,
                                      isActive: isActive && visible, isFocused: code.isFocused, onInteract: code.onInteract)
                        .id(id)
                }
            }
        }
    }

    @ViewBuilder private func record(showsBack: Bool) -> some View {
        if let transcript = history.transcript {
            // 主对话与点进去的一层层子代理记录都挂着，只露出最里面那层：返回时滚动位置、展开的块都还在。
            let levels = [transcript] + history.subagentStack
            let top = levels.last?.path
            ZStack {
                ForEach(levels, id: \.path) { level in
                    let isTop = level.path == top
                    ClaudeTranscriptView(transcript: level,
                                         metadata: history.metadata[level.file.path],
                                         canResume: canResume && history.resumeCommand(for: level.file) != nil,
                                         composerTab: level.subagent == nil && code?.tab.continuesInline(level.file) == true ? code?.tab : nil,
                                         onBack: back(for: level, showsBack: showsBack),
                                         onResume: { onResume(level.file) },
                                         onOpenSubagent: { history.openSubagent($0) },
                                         onJumpToLatest: { history.jumpToLatest() },
                                         onBackToTerminal: level.subagent == nil ? backToTerminal(for: level.file) : nil,
                                         continuation: level.subagent == nil ? history.continuationLink(of: level.file) : nil,
                                         onOpenPart: { history.select($0) })
                        // 被里面那一层盖住的：同上，定住。
                        .mFreezesWhenCovered(!isTop)
                        .opacity(isTop ? 1 : 0)
                        .allowsHitTesting(isTop)
                        .accessibilityHidden(!isTop)
                }
            }
            // 换了一份对话（含「跳到最新」）就是新的视图。
            .id(ObjectIdentifier(transcript))
        } else {
            AgentHistoryStateView(icon: .conversation, title: String(localized: "选择一个会话"),
                                  detail: AgentHistoryText.selectSessionDetail(tools: listedTools))
        }
    }

    /// 这份记录正跑着（在 Code 里继续着）：记录顶上「继续这个会话」换成「返回终端」，一键回去。
    private func backToTerminal(for file: AgentHistorySessionFile) -> (() -> Void)? {
        guard let code, let run = code.board.run(forSession: file.path), run.isRunning else { return nil }
        return { code.tab.setShowsTerminal(run.id, true) }
    }

    /// 说明里点名的工具：这台主机上有记录的；一种都没有时是读了的那几种。同 Mac。
    private var listedTools: [AgentHistoryTool] {
        history.availableTools.isEmpty ? history.configuredTools : history.availableTools
    }

    /// 子代理的记录回上一层；主对话在窄屏回列表，宽屏没有返回。
    private func back(for level: AgentTranscriptModel, showsBack: Bool) -> (() -> Void)? {
        if level.subagent != nil { return { history.closeSubagent() } }
        guard showsBack else { return nil }
        if let code { return { code.tab.backToList() } }
        return { history.select(nil) }
    }
}

/// 告诉模型打开着的对话此刻看不看得见（`AgentHistoryModel.setTranscriptVisible`）。
///
/// 前后台在这里读，不在 `ClaudeHistoryBrowser` 的 `body` 里读：App 离开再回来一次前后台变四回，放在那里的话每一回
/// 整个浏览器重算——列表每一行、记录末尾整段排的一百多行的 `body` 都跟着重跑，而变的只是这一个布尔值。
private struct CodeTranscriptVisibility: ViewModifier {
    let history: AgentHistoryModel
    let active: Bool

    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: active && scenePhase != .background, initial: true) { _, visible in
                history.setTranscriptVisible(visible)
            }
            .onDisappear { history.setTranscriptVisible(false) }
    }
}

// MARK: - 对话

private struct ClaudeTranscriptView: View {
    let transcript: AgentTranscriptModel
    let metadata: AgentHistorySessionMetadata?
    let canResume: Bool
    /// 直接输入就能续接（那台 Mac 上不用开终端）：下面放输入框，顶上不出「继续」。
    var composerTab: ClaudeHistoryTab? = nil
    /// 窄屏：回到列表；子代理的记录：回上一层。宽屏的主对话没有（列表一直在左边）。
    let onBack: (() -> Void)?
    let onResume: () -> Void
    let onOpenSubagent: (AgentSubagentLink) -> Void
    /// 从搜索命中处打开的：换回从末尾打开。
    var onJumpToLatest: () -> Void = {}
    /// 这份记录正在 Code 里继续着：「继续这个会话」换成「返回终端」。
    var onBackToTerminal: (() -> Void)? = nil
    /// 这份记录是「接着往下聊」串起来的几份之一：顶上给一条，能翻到之前 / 后来那段（同 Mac）。
    var continuation: AgentHistoryContinuation.Link? = nil
    var onOpenPart: (AgentHistorySessionFile) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            // 标题行下面不画横线（同 Mac 的 Code 窗口）。
            header
            AgentTranscriptBanners(transcript: transcript, continuation: continuation,
                                   onJumpToLatest: onJumpToLatest, onOpenPart: onOpenPart)
            // 整份记录画成一个 Metal 文档（同 Mac，`AgentTranscriptMetalMessages`）。
            AgentTranscriptMetalMessages(transcript: transcript, onOpenSubagent: onOpenSubagent)
            if let composerTab { MobileAgentRecordComposer(tab: composerTab, file: transcript.file) }
        }
    }

    /// 放得下就一行（返回 · 标题 · 拷贝 · 继续）；窄的格子（Duo 分屏 330pt）标题一行、按钮另起一行，
    /// 不然标题只剩两三个字。
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                backButton
                titleBlock
                actions
            }
            // 子代理的记录只有拷贝一个按钮，窄的格子里也放得下一行。主对话的按钮短（「继续」/「返回终端」），
            // iPhone 竖屏（402–440pt）放得下一行；Duo 分屏的窄格子（330pt）标题会只剩几个字，仍分两行。
            // `ViewThatFits` 按理想宽度挑：标题块的理想宽度是整行路径 · 分支 · 时间（三百来点），不压下来 iPhone 上永远挑不中
            // 这一行。理想宽度定成门槛，放下之后标题自己截断。
            .frame(minWidth: transcript.subagent == nil ? 380 : 0, idealWidth: transcript.subagent == nil ? 380 : nil,
                   minHeight: 52)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    backButton
                    titleBlock
                }
                .frame(minHeight: 48)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    actions
                }
                .padding(.bottom, 8)
            }
        }
        .codeDetailHeader()
    }

    @Environment(\.codeExpandList) private var expandList

    @ViewBuilder private var backButton: some View {
        // 收起了列表的主对话：「返回」换成「展开列表」（子代理的记录照旧回上一层）。
        if transcript.subagent == nil, let expandList {
            CodeExpandListButton(action: expandList)
        } else if let onBack {
            Button(action: onBack) {
                MIcon(name: "back", size: 17, color: M.text2, weight: .semibold)
                    .frame(width: M.minTarget, height: M.minTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .accessibilityLabel(Text(transcript.subagent == nil ? String(localized: "返回会话列表")
                                                                 : AgentHistoryText.backToParent))
        }
    }

    private var titleBlock: some View {
        AgentTranscriptTitleBlock(transcript: transcript, metadata: metadata)
            .padding(.leading, onBack == nil && expandList == nil ? 14 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actions: some View {
        HStack(spacing: 6) {
            MMenu {
                AgentTranscriptCopyItems(transcript: transcript)
            } label: {
                MIcon(name: "copy", size: 15, color: M.text2)
                    .frame(width: 40, height: M.minTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("拷贝"))
            // 子代理的记录只读：不能单独继续。
            if let onBackToTerminal {
                MBtn(title: AgentHistoryText.backToTerminal, icon: "term", kind: .tinted, height: 34, action: onBackToTerminal)
                    .fixedSize()
                    .padding(.trailing, 10)
            } else if transcript.subagent == nil, composerTab == nil {
                // 按钮上只写「继续」，和标题收在一行（iPhone 竖屏也放得下）；读屏仍读全称。
                MBtn(title: String(localized: "code.resume.short", defaultValue: "继续",
                                   comment: "Code 对话顶上的按钮：继续这个会话（短，和标题放在同一行）"),
                     icon: "run", kind: .tinted, height: 34, disabled: !canResume, action: onResume)
                    .fixedSize()
                    .accessibilityLabel(Text(AgentHistoryText.resumeSession))
                    .padding(.trailing, 10)
            } else {
                Spacer().frame(width: 4)
            }
        }
    }
}


nonisolated enum CodeRestoredSelection: Equatable, Sendable {
    /// 一个跑着的会话（`CodeRunBoard.Run.id`）；`showsTranscript`：看的是它的记录。
    case run(UUID, showsTranscript: Bool)
    /// 一份只读记录。
    case record(AgentHistoryPinKey)
}

/// 收起了列表时详情顶上「展开会话列表」（记录与跑着的会话的终端都用它）。
struct CodeExpandListButton: View {
    let action: CodeExpandListAction
    @Environment(\.mChrome) private var chrome

    var body: some View {
        Button { action() } label: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 16, weight: .medium)).foregroundStyle(M.text2)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        // 这时它在页面最左上角：让开屏幕圆角（图标两边各有 14pt 留白，算在内）。
        .padding(.leading, max(chrome.topLeadingCornerInset - 14, 0))
        .accessibilityLabel(Text("展开会话列表", comment: "Code：把收起的会话列表重新展开"))
    }
}

/// 「展开会话列表」。放进环境的是类（按身份比较）：原来放闭包，每次写都是新的、比不出相等，读它的视图跟着全部更新。
@MainActor
final class CodeExpandListAction {
    var run: () -> Void = {}

    func callAsFunction() { run() }
}

extension EnvironmentValues {
    /// Code 并排时列表收起来了：详情顶上的按钮用它重新展开。没收起为 nil。
    @Entry var codeExpandList: CodeExpandListAction? = nil
}


/// Code 列表与详情的位置（纯算，`CodeBrowserLayoutTests` 核）。
///
/// 并排放得下时，收起的列表停在左边屏外紧挨着详情（-列表宽 - 1），列表宽度恒为列表宽、不随收起变宽：收起 / 展开是动画，
/// 列表和详情一起平移，中间不露缝。以前收起时把列表扔到 -100_000，动画里它一帧都看不见——收起时列表当场没了、详情过几帧
/// 才铺满；展开时详情先往右挪出一片空白，列表最后一帧才出现（2026-11-29 用户 Duo 录屏「侧边栏折叠时闪烁」）。
/// 窄屏（放不下并排）照旧：不露的那一层扔到很远（窄屏的切换不做平移动画）。
nonisolated struct CodeBrowserLayout: Equatable {
    static let offscreen: CGFloat = -100_000

    let collapsed: Bool
    let wide: Bool
    let showsList: Bool
    let showsDetail: Bool
    let listX: CGFloat
    let listWidth: CGFloat
    let dividerX: CGFloat
    let detailX: CGFloat
    let detailWidth: CGFloat

    init(size: CGSize, listWidth list: CGFloat, sideBySideMinWidth: CGFloat, listCollapsed: Bool, detailActive: Bool) {
        let canSideBySide = size.width >= sideBySideMinWidth
        // 收起了列表：同窄屏一样只露详情，只是详情顶上的按钮是「展开列表」而不是「返回」（选中的不丢）。
        collapsed = canSideBySide && listCollapsed && detailActive
        wide = canSideBySide && !collapsed
        showsList = wide || !detailActive
        showsDetail = wide || detailActive
        listWidth = canSideBySide ? list : size.width
        listX = showsList ? 0 : (canSideBySide ? -(list + 1) : Self.offscreen)
        dividerX = wide ? list : (canSideBySide ? -1 : Self.offscreen)
        let detailLeft: CGFloat = wide ? list + 1 : 0
        detailX = showsDetail ? detailLeft : Self.offscreen
        detailWidth = max(size.width - detailLeft, 0)
    }
}

/// 只裁左右、上下放开的裁剪形状（path 可以大过视图，SwiftUI 不和视图边界求交）。
/// Code 的两栏：列表、分隔线、详情按 `CodeBrowserLayout` 各自定宽、平移（收起 / 展开侧栏时一起滑）。
///
/// 外框钉成整个格子的大小再裁：`ZStack` 的大小只看最宽的那一层、不算平移，不钉的话它只有详情那么宽，
/// 裁剪框就把挪到列表右边的详情裁掉右边一截（列表多宽就裁多宽）——控制台的字、终端的行都在中间被截断
/// （2026-11-29 用户截图，`CodeBrowserColumnsTests`）。
struct CodeBrowserColumns<ListContent: View, DetailContent: View>: View {
    let frames: CodeBrowserLayout
    let size: CGSize
    @ViewBuilder let list: () -> ListContent
    @ViewBuilder let detail: () -> DetailContent

    var body: some View {
        ZStack(alignment: .topLeading) {
            list()
                .frame(width: frames.listWidth, height: size.height)
                .offset(x: frames.listX)
                .allowsHitTesting(frames.showsList)
                .accessibilityHidden(!frames.showsList)
            // 列表一直滚到屏幕底边（Home 指示条下面），分隔线跟着画到底，不停在安全区上沿（2026-11-29 用户报）；
            // 上面也画到顶，两栏从屏幕顶上就分开（2026-12-20 用户报顶上空一截）。
            Rectangle().fill(M.divider)
                .frame(width: 1)
                .frame(maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .vertical)
                .offset(x: frames.dividerX)
            detail()
                .frame(width: frames.detailWidth, height: size.height)
                .offset(x: frames.detailX)
                .allowsHitTesting(frames.showsDetail)
                .accessibilityHidden(!frames.showsDetail)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        // 收起的列表停在左边紧挨着：只裁左右（分屏时别画进旁边那一格），上下不裁（列表、分隔线画到 Home 指示条下面）。
        .clipShape(HorizontalClip())
    }
}

nonisolated private struct HorizontalClip: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY - 10_000, width: rect.width, height: rect.height + 20_000))
    }
}
