import SwiftUI
import UDesignKit

/// Code 标签页的尺寸。
enum CodeTabLayout {
    /// 右边至少留这么宽：终端排得下一行像样的命令，对话也不至于一行几个字。
    static let minimumDetailWidth = 380.0
    /// 窄过这个宽度侧栏就不和右边并排：收成一条窄轨，点开时占满整个标签页（右边先让开，选了会话再回来）。
    static let compactWidth = AgentHistoryBrowser.sidebarRange.lowerBound + minimumDetailWidth
    /// 收起时左边那条窄轨的宽度。
    static let railWidth: CGFloat = 36
}

/// 一个 Code 标签页的内容：左边会话侧栏（置顶、分组、筛选、搜索；跑着的会话就在它那一行上，标着此刻的状态），右边看选中那份记录，
/// 或者那个会话在这个标签页里跑着的终端。SSH 的终端区（`TerminalArea`）和本机终端窗口都用它，各自给终端面板怎么画。
struct CodeTabView<Terminal: View>: View {
    let code: CodeTabModel
    /// 第一次显示时建文件通道。
    let makeConnection: () -> AgentHistoryConnection
    /// 右边那个终端的面板（SSH 是 `PaneView`，本机是本机终端的面板）。`ended`：程序已经退出、留着最后的画面
    ///（只画终端本身，不要连接状态那几页）。泛型而不是 `AnyView`：各宿主的面板类型固定，不用擦除。
    let terminal: (any CodeTabTerminal, _ ended: Bool) -> Terminal
    /// 「移到新标签页」；nil = 不出这个按钮。
    var onMoveToTab: ((UUID) -> Void)? = nil
    /// 「结束会话」：宿主先问前台程序（`TerminalCloseGuard.requestEndSession`），再结束。nil = 不出这个按钮。
    var onEndRun: ((UUID) -> Void)? = nil
    /// 侧栏顶上的「控制台」一组（只有本机的 Code 标签页给）。
    var consoles: CodeTabConsoles? = nil

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(UD.card)
            // 侧栏、终端、对话记录顶上那一行下面都不画横线（同 iOS 的 Code 标签页）。
            .environment(\.agentHistoryHeaderDivider, false)
            .task { await code.open(makeConnection) }
            .task { await code.connectChats() }
    }

    @ViewBuilder private var content: some View {
        if let connection = code.connection {
            switch connection.phase {
            case .connecting:
                RemoteMacProgressView(text: String(localized: "正在连接…"))
            case .failed(let message):
                RemoteMacStateView(systemImage: "exclamationmark.triangle", title: String(localized: "无法读取历史会话"),
                                   detail: message) {
                    UDButton(title: String(localized: "重试")) { Task { await connection.open() } }
                }
            case .ready(let history):
                CodeTabBrowser(code: code, history: history, terminal: terminal, onMoveToTab: onMoveToTab,
                               onEndRun: onEndRun, consoles: consoles)
            }
        } else {
            RemoteMacProgressView(text: String(localized: "正在连接…"))
        }
    }
}

/// 列表 + 右边。宽的时候并排（侧栏可拖宽、可收起），窄的时候侧栏收成一条窄轨，点开时占满、右边让开。
///
/// 窄的时候不让侧栏盖在右边上面：右边可能是终端（引擎自己画的图层），叠在上面的 SwiftUI 内容压不住它；
/// 也不并排挤窄右边：终端会跟着重排。占满再回来，终端的尺寸不变。
private struct CodeTabBrowser<Terminal: View>: View {
    let code: CodeTabModel
    let history: AgentHistoryModel
    let terminal: (any CodeTabTerminal, _ ended: Bool) -> Terminal
    let onMoveToTab: ((UUID) -> Void)?
    let onEndRun: ((UUID) -> Void)?
    let consoles: CodeTabConsoles?

    @Environment(\.scenePhase) private var scenePhase
    /// 右边上一次画的是什么；nil = 还没画过（刚打开时不垫任何东西）。
    @State private var presentedDetail: CodeTabModel.Detail?
    /// 等过头了的那份记录（见 `CodeTabDetailHold`）。
    @State private var detailWaitedOut: ObjectIdentifier?

    /// 右边此刻画什么：从终端、控制台、起始页点到一份记录，它的第一页还没读回来时接着画原来那一页。
    private var shownDetail: CodeTabModel.Detail {
        CodeTabDetailHold.shown(target: code.detail, presented: presentedDetail, transcript: history.transcript,
                                waitedOut: detailWaitedOut, canStillDraw: canStillDraw)
    }

    /// 原来那一页还画得出来（终端、控制台还在）。
    private func canStillDraw(_ detail: CodeTabModel.Detail) -> Bool {
        switch detail {
        case .empty: true
        case .transcript: false
        case .terminal(let id): code.runs.contains { $0.id == id }
        case .console(let id): consoles?.store.profile(id) != nil && consoles?.runtime.hub(for: id) != nil
        case .chat(let id): code.chats.contains { $0.id == id }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let width = Double(proxy.size.width)
            let compact = width < CodeTabLayout.compactWidth
            let inline = !compact && !code.sidebarHidden
            let upper = max(AgentHistoryBrowser.sidebarRange.lowerBound,
                            min(AgentHistoryBrowser.sidebarRange.upperBound, width - CodeTabLayout.minimumDetailWidth))
            HStack(spacing: 0) {
                if compact && code.sidebarOverlayShown {
                    sessionList(onCollapse: { code.sidebarOverlayShown = false })
                        .frame(maxWidth: .infinity)
                } else if inline {
                    sessionList(onCollapse: { code.sidebarHidden = true })
                        .frame(width: min(max(code.sidebarWidth, AgentHistoryBrowser.sidebarRange.lowerBound), upper))
                    ColumnResizer(width: Bindable(code).sidebarWidth,
                                  range: AgentHistoryBrowser.sidebarRange.lowerBound...upper, sign: 1)
                } else {
                    CodeTabRail(runningCount: code.runningCount + code.busyChatCount) {
                        if compact { code.sidebarOverlayShown = true } else { code.sidebarHidden = false }
                    }
                    Rectangle().fill(UD.border).frame(width: 1)
                }
                if !(compact && code.sidebarOverlayShown) {
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .onChange(of: compact) { _, isCompact in if !isCompact { code.sidebarOverlayShown = false } }
        }
        .onAppear { updateTranscriptVisibility() }
        .onDisappear { history.setTranscriptVisible(false) }
        .onChange(of: code.detail) { _, _ in updateTranscriptVisibility() }
        .onChange(of: scenePhase) { _, _ in updateTranscriptVisibility() }
        .onChange(of: code.sidebarOverlayShown) { _, _ in updateTranscriptVisibility() }
        // 用户点了列表里的一行：不再看那个没对上记录的新会话；盖着的侧栏收回去。
        .onChange(of: history.selectedFile?.path) { _, _ in
            code.historySelectionChanged()
            code.sidebarOverlayShown = false
        }
        .onChange(of: shownDetail, initial: true) { _, shown in presentedDetail = shown }
        .task(id: history.transcript.map(ObjectIdentifier.init)) {
            guard let transcript = history.transcript,
                  (try? await Task.sleep(for: AgentHistoryTranscriptStack.holdLimit)) != nil else { return }
            if !transcript.hasFirstPage { detailWaitedOut = ObjectIdentifier(transcript) }
        }
        .alert(Text("无法继续这个会话"), isPresented: Binding(get: { code.notice != nil }, set: { if !$0 { code.notice = nil } })) {
        } message: {
            Text(code.notice ?? "")
        }
        .onChange(of: consoles != nil, initial: true) { _, has in code.allowsConsoles = has }
        .sheet(item: Bindable(code).consoleEditor) { profile in
            if let consoles {
                ConsoleProfileEditor(profile: profile, isNew: consoles.store.profile(profile.id) == nil) { saved in
                    consoles.store.upsert(saved)
                    code.selectConsole(saved.id)
                }
            }
        }
        // 控制台自己的会话不在历史列表里重复出现（控制台在侧栏顶上单独一组）；派出的任务在主会话下面。
        .onChange(of: (consoles?.sessionIDs ?? []).union(code.taskSessionIDs), initial: true) { _, ids in
            history.hiddenSessionIDs = ids
        }
        .onChange(of: code.selectedChatID) { left, _ in if let left { code.dropBlankChat(left) } }
        .onChange(of: code.chatRecordRevision) { _, _ in Task { await code.chatRecordsChanged() } }
        // 跑着的会话已对上记录但因活跃时间较早落出当前分页窗口时，按真实时间保底留在列表里（不掉进 `leading` 强行提到第一）。
        .onChange(of: code.activeRecordPaths, initial: true) { _, paths in history.activeRunPaths = paths }
        // 看着控制台、跑着的会话的终端时，侧栏底部的「上下文」是那个会话的（记录不一定开着；同 iOS）。
        .modifier(CodeContextSync(code: code, history: history, consoles: consoles))
    }

    /// 实时跟随只在看得见记录时查：右边是终端、侧栏占满了、标签页切走了、App 进了后台都停。
    private func updateTranscriptVisibility() {
        history.setTranscriptVisible(code.detail == .transcript && !code.sidebarOverlayShown && scenePhase != .background)
    }

    private func sessionList(onCollapse: @escaping () -> Void) -> some View {
        AgentHistorySessionList(
            history: history,
            // 「＋」不直接开：右边换成起始页，在那里选目录和工具。
            newSession: AgentHistoryNewSession(presenting: { code.showNewSessionPage() }),
            reveal: code.reveal,
            running: AgentHistoryRunning(rows: { runRows }, onSelect: { id in
                code.selectSession(id)
                code.sidebarOverlayShown = false
            }, actions: onEndRun.map { end in
                AgentHistoryRunActions(
                    end: { id in
                        if code.chat(id) != nil { TerminalCloseGuard.requestEndChat(id, in: code) } else { end(id) }
                    },
                    showRecord: { id in
                        code.showRecord(of: id)
                        code.sidebarOverlayShown = false
                    },
                    showTerminal: { id in
                        code.selectRun(id)
                        code.sidebarOverlayShown = false
                    },
                    moveToTab: onMoveToTab)
            }, children: { taskRows }),
            onCollapse: onCollapse,
            onResume: { code.resume($0) },
            // 有控制台才出这一组；新建在「＋」起始页与「≡」菜单里（不在这一组上再放一个「＋」）。
            topSection: {
                if let consoles, !consoles.store.profiles.isEmpty {
                    ConsoleCodeSidebarSection(consoles: consoles, code: code)
                }
            },
            onNewConsole: consoles == nil ? nil : { code.newConsole() })
    }

    /// 跑着的会话：终端里的，和经 `agentd` 跑的（主会话、普通会话；派出的任务在它们下面，见 `taskRows`）。
    private var runRows: [AgentHistoryRunRow] {
        let selected = code.displayedRun?.id
        let showsRecord = code.detail == .transcript
        let terminals = code.runs.map { run in
            AgentHistoryRunRow(
                id: run.id, title: code.title(of: run), tool: run.tool, directory: run.directory,
                isSelected: run.id == selected, path: run.path,
                status: AgentHistoryRunStatus { run.status },
                showsRecord: showsRecord && run.id == selected,
                canShowRecord: code.canShowRecord(run))
        }
        return terminals + code.topLevelChats.map { chatRow($0) }
    }

    private func chatRow(_ chat: AgentdSession) -> AgentHistoryRunRow {
        AgentHistoryRunRow(
            id: chat.id, title: code.title(of: chat), tool: chat.tool,
            // 任务按派活时的目录归到项目里，不按 worktree 的位置。
            directory: chat.task?.directory ?? chat.directory,
            isSelected: code.selectedChatID == chat.id, path: chat.task == nil ? code.record(of: chat)?.path : nil,
            status: AgentHistoryRunStatus { chat.runStatus }, hasTerminal: false, task: chat.task)
    }

    /// 派出的任务放在主会话那一行下面；主会话没在 `agentd` 里的（重启过），放在它的记录下面。
    private var taskRows: AgentHistoryRunChildren {
        var children = AgentHistoryRunChildren()
        for chat in code.chats {
            guard let task = chat.task else { continue }
            if let parent = code.chats.first(where: { $0.task == nil && $0.tasks.contains { $0 === chat } }) {
                children.byRun[parent.id, default: []].append(chatRow(chat))
            } else if let path = code.parentRecord(of: task)?.path {
                children.byPath[path, default: []].append(chatRow(chat))
            }
        }
        return children
    }

    // MARK: 右边

    @ViewBuilder private var detail: some View {
        switch shownDetail {
        case .empty:
            // 什么都没选（刚打开、点了「＋」、跑着的会话结束了）：起始页。
            CodeTabNewSessionPage(code: code, history: history)
        case .transcript:
            // 看着一个仍在跑的会话的记录：不另加一条，记录标题行上「继续这个会话」换成「返回终端」。
            VStack(spacing: 0) {
                AgentHistoryTranscriptStack(history: history, onResume: { file in code.resume(file) },
                                            isRunning: { code.run(for: $0.path) != nil })
                    .environment(\.agentHistoryContinuesInline, code.continuesInline)
                // 直接输入就能续接。看着子代理的记录时没有（那是只读的）。
                if let file = history.selectedFile, history.subagentStack.isEmpty, code.continuesInline(file) {
                    AgentRecordComposer(code: code, file: file).id(file.path)
                }
            }
        case .console(let id):
            if let consoles, let profile = consoles.store.profile(id), let hub = consoles.runtime.hub(for: id) {
                ConsoleDetailView(profile: profile, hub: hub, store: consoles.store, runtime: consoles.runtime,
                                  onRemoved: { code.consoleRemoved(id) })
                    .id(id)
            } else {
                CodeTabNewSessionPage(code: code, history: history)
            }
        case .chat(let id):
            if let chat = code.chats.first(where: { $0.id == id }) {
                AgentdSessionView(session: chat, code: code, onEnd: { TerminalCloseGuard.requestEndChat(id, in: code) }).id(id)
                    .task { await code.prepareRecord(of: chat) }
            } else {
                CodeTabNewSessionPage(code: code, history: history)
            }
        case .terminal(let id):
            if let run = code.runs.first(where: { $0.id == id }) {
                VStack(spacing: 0) {
                    runHeader(run)
                    if run.isEnded { CodeTabEndedBanner(code: code, runID: run.id) }
                    terminal(run.terminal, run.isEnded)
                        // 每个会话一个面板：换会话就是换一个终端，不复用同一个视图。
                        .id(run.id)
                }
            }
        }
    }

    /// 跑着的会话的终端顶上那一条：工具标记、标题，右端一个「⋯」菜单（移到新标签页、结束会话）。
    /// 右边显示着终端本身就说明在跑，不再写「运行中」。与侧栏顶部那一行等高，中间的竖线上下贯通。
    private func runHeader(_ run: CodeTabModel.Run) -> some View {
        let title = code.title(of: run)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                AgentHistoryToolBadge(tool: run.tool, size: 15)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                runMenu(run)
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .frame(height: AgentHistorySessionListMetrics.headerHeight)
        }
    }

    /// 「⋯」：「移到新标签页」、「结束会话」。这一行只在右边露着终端时才有；看记录在侧栏那一行的右键菜单里，
    /// 看记录时回终端的按钮在记录的标题行上。
    @ViewBuilder private func runMenu(_ run: CodeTabModel.Run) -> some View {
        if onMoveToTab != nil || onEndRun != nil {
            // uAppKit 的浮层菜单（`UDDropdown` + `UDMenu`），不用系统菜单。
            UDDropdown(anchor: .trailing) { _ in
                Image(systemName: "ellipsis")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .iconButtonHover(cornerRadius: 6)
            } content: {
                UDMenu(width: 168, maxHeight: nil, items: runMenuItems(run))
            }
            .fixedSize()
            .help(String(localized: "更多"))
            .accessibilityLabel(Text("更多"))
        }
    }

    private func runMenuItems(_ run: CodeTabModel.Run) -> [UDMenuItem] {
        var items: [UDMenuItem] = []
        if let onMoveToTab {
            items.append(UDMenuItem(label: AgentHistoryText.moveToTerminalWindow) { onMoveToTab(run.id) })
        }
        if let onEndRun {
            if !items.isEmpty { items.append(.divider()) }
            items.append(UDMenuItem(label: AgentHistoryText.endSession, danger: true) { onEndRun(run.id) })
        }
        return items
    }
}

/// Code 标签页右边要换成一份记录、它的第一页还没读回来时，接着画原来那一页（终端、控制台、起始页），不先换成
/// 只有标题和「读取中」的一页再换成内容。记录之间互相切换由 `AgentHistoryTranscriptStack` 自己垫着。
enum CodeTabDetailHold {
    /// - Parameters:
    ///   - presented: 上一次画的；nil = 还没画过。
    ///   - canStillDraw: 原来那一页还画得出来（它的终端、控制台没被拿掉）。
    static func shown(target: CodeTabModel.Detail, presented: CodeTabModel.Detail?, transcript: AgentTranscriptModel?,
                      waitedOut: ObjectIdentifier?, canStillDraw: (CodeTabModel.Detail) -> Bool) -> CodeTabModel.Detail {
        guard target == .transcript, let presented, presented != .transcript, let transcript,
              AgentHistoryTranscriptStack.awaitsFirstPage(transcript, waitedOut: waitedOut),
              canStillDraw(presented) else { return target }
        return presented
    }
}

/// 程序已经退出、没有对话记录可看的会话：右边终端顶上一条「会话已结束」，带「重新开始」「关闭」。下面是终端最后的画面。
/// 不自己跳走：用户看完了再决定。
struct CodeTabEndedBanner: View {
    let code: CodeTabModel
    let runID: UUID

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(UD.text3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(AgentHistoryText.sessionEndedBanner)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(UD.text)
                    Text(AgentHistoryText.sessionEndedDetail)
                        .font(.system(size: 11))
                        .foregroundStyle(UD.text3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // 镜像另一台 Mac 的会话，那台 Mac 太旧、不能在它的 Code 标签页里重新开始：不给这个按钮。
                if code.canRestart(runID) {
                    UDButton(title: AgentHistoryText.restartSession, systemImage: "arrow.clockwise") {
                        code.restart(runID)
                    }
                }
                UDButton(title: AgentHistoryText.closeEndedSession, style: .secondary) {
                    code.dismissEnded(runID)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(UD.fillSoft)
            Rectangle().fill(UD.border).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(AgentHistoryText.sessionEndedBanner))
    }
}

/// 侧栏收起时左边那条窄轨：展开按钮；有会话在跑时下面一个绿点带个数，一眼看得到。
private struct CodeTabRail: View {
    let runningCount: Int
    let expand: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Button(action: expand) {
                Image(systemName: "sidebar.left")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .iconButtonHover(cornerRadius: 6)
            .help(String(localized: "展开侧栏", comment: "Code 标签页：展开左边的会话列表"))
            .accessibilityLabel(Text("展开侧栏", comment: "Code 标签页：展开左边的会话列表"))
            .frame(height: AgentHistorySessionListMetrics.headerHeight)
            if runningCount > 0 {
                Button(action: expand) {
                    VStack(spacing: 3) {
                        Circle().fill(UD.success).frame(width: 7, height: 7)
                        Text(verbatim: "\(runningCount)")
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(UD.success)
                    }
                    .frame(width: 26, height: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.udPlain)
                .help(String(localized: "\(runningCount) 个会话正在运行", comment: "Code 标签页收起的侧栏上：在跑的会话个数"))
            }
            Spacer(minLength: 0)
        }
        .frame(width: CodeTabLayout.railWidth)
        .frame(maxHeight: .infinity)
    }
}

/// 把侧栏底部「上下文」指到右边看着的那个会话的记录：控制台是它此刻那个 Claude 会话（桥接报上来的最后一个会话 ID），
/// 跑着的会话的终端是它对上的那份记录（列表里没选中它时记录没开着：同一份记录的第二个终端）。看记录时是开着的那份，不用指。
/// 单独一层：找记录要读整张 `history.files`，放在这里列表一变只重算这一层，不连带整个 `CodeTabBrowser`。
private struct CodeContextSync: ViewModifier {
    let code: CodeTabModel
    let history: AgentHistoryModel
    let consoles: CodeTabConsoles?

    func body(content: Content) -> some View {
        content
            .onChange(of: path, initial: true) { _, path in history.contextSessionPath = path }
            .onChange(of: tool, initial: true) { _, tool in history.contextSessionTool = tool }
    }

    private var path: String? {
        switch code.detail {
        case .console(let id):
            return consoles?.runtime.hub(for: id)?.sessionIDs.last.flatMap(history.path(forSessionID:))
        case .terminal(let id):
            return code.runs.first { $0.id == id }?.path
        case .chat(let id):
            return code.chats.first { $0.id == id }?.nativeSessionID.flatMap(history.path(forSessionID:))
        case .empty, .transcript:
            return nil
        }
    }

    /// 看着的会话是哪种工具的：记录还没写出来（新会话还没发过话）时底部的额度靠它放对工具。控制台跑的是 Claude Code。
    private var tool: AgentHistoryTool? {
        switch code.detail {
        case .console:
            return .claude
        case .terminal(let id):
            return code.runs.first { $0.id == id }?.tool
        case .chat(let id):
            return code.chats.first { $0.id == id }?.tool
        case .empty, .transcript:
            return nil
        }
    }
}
