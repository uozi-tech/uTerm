import SwiftUI
import UDesignKit

/// Code 标签页的尺寸。
enum CodeTabLayout {
    /// 右边至少留这么宽：终端排得下一行像样的命令，对话也不至于一行几个字。
    nonisolated static let minimumDetailWidth = 380.0
    /// 窄过这个宽度侧栏就不和右边并排：收成一条窄轨，点开时占满整个标签页（右边先让开，选了会话再回来）。
    static let compactWidth = AgentHistoryBrowser.sidebarRange.lowerBound + minimumDetailWidth
    /// 收起时左边那条窄轨的宽度。
    static let railWidth: CGFloat = 36
}

/// 一个 Code 标签页的内容：左边会话侧栏（置顶、分组、筛选、搜索；跑着的会话就在它那一行上，标着此刻的状态），右边看选中那份记录，
/// 或者那个会话的聊天。本机、SSH 主机、配对的 Mac 都用它。
struct CodeTabView: View {
    let code: CodeTabModel
    /// 第一次显示时建文件通道。
    let makeConnection: () -> AgentHistoryConnection
    /// 侧栏顶上的「bot」一组（只有本机的 Code 标签页给）。
    var bots: CodeTabBots? = nil

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(UD.card)
            // 侧栏、对话记录顶上那一行下面都不画横线（同 iOS 的 Code 标签页）。
            .environment(\.agentHistoryHeaderDivider, false)
            .task { await code.open(makeConnection) }
            .task(id: code.canReachChats) { if code.canReachChats { await code.connectChats() } }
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
                CodeTabBrowser(code: code, history: history, bots: bots)
            }
        } else {
            RemoteMacProgressView(text: String(localized: "正在连接…"))
        }
    }
}

/// 列表 + 右边。宽的时候并排（侧栏可拖宽、可收起），窄的时候侧栏收成一条窄轨，点开时占满、右边让开。
private struct CodeTabBrowser: View {
    let code: CodeTabModel
    let history: AgentHistoryModel
    let bots: CodeTabBots?

    @Environment(\.scenePhase) private var scenePhase
    /// 右边上一次画的是什么；nil = 还没画过（刚打开时不垫任何东西）。
    @State private var presentedDetail: CodeTabModel.Detail?
    /// 等过头了的那份记录（见 `CodeTabDetailHold`）。
    @State private var detailWaitedOut: ObjectIdentifier?

    /// 右边此刻画什么：从 bot、聊天、起始页点到一份记录，它的第一页还没读回来时接着画原来那一页。
    private var shownDetail: CodeTabModel.Detail {
        CodeTabDetailHold.shown(target: code.detail, presented: presentedDetail, transcript: history.transcript,
                                waitedOut: detailWaitedOut, canStillDraw: canStillDraw)
    }

    /// 原来那一页还画得出来（bot、会话还在）。
    private func canStillDraw(_ detail: CodeTabModel.Detail) -> Bool {
        switch detail {
        case .empty: true
        case .transcript: false
        case .bot(let id): bots?.store.profile(id) != nil && bots?.runtime.hub(for: id) != nil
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
                    CodeTabRail(runningCount: code.busyChatCount) {
                        if compact { code.sidebarOverlayShown = true } else { code.sidebarHidden = false }
                    }
                    Rectangle().fill(UD.border).frame(width: 1)
                }
                if !(compact && code.sidebarOverlayShown) {
                    CodePanelContainer(code: code, bots: bots) { detail }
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
        // 用户点了列表里的一行：盖着的侧栏收回去。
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
        .confirmsSessionUse(code.usePrompt)
        .onChange(of: bots != nil, initial: true) { _, has in
            code.allowsBots = has
            code.bots = bots
        }
        .sheet(item: Bindable(code).botEditor) { profile in
            if let bots {
                BotEditor(profile: profile, isNew: bots.store.profile(profile.id) == nil, code: code) { saved in
                    bots.runtime.save(saved)
                    code.selectBot(saved.id)
                }
            }
        }
        // bot 自己的会话不在历史列表里重复出现（bot 在侧栏顶上单独一组）；派出的任务在主会话下面。
        .onChange(of: botSessionIDs.union(code.taskSessionIDs), initial: true) { _, ids in
            history.hiddenSessionIDs = ids
        }
        .onChange(of: botSessionIDs, initial: true) { _, ids in code.botSessionIDs = ids }
        .onChange(of: code.selectedChatID) { left, _ in if let left { code.dropBlankChat(left) } }
        .onChange(of: code.chatRecordRevision) { _, _ in Task { await code.chatRecordsChanged() } }
        // 跑着的会话已对上记录但因活跃时间较早落出当前分页窗口时，按真实时间保底留在列表里（不掉进 `leading` 强行提到第一）。
        .onChange(of: code.activeRecordPaths, initial: true) { _, paths in history.activeRunPaths = paths }
        // 看着 bot、跑着的会话时，侧栏底部的「上下文」是那个会话的（记录不一定开着；同 iOS）。
        .modifier(CodeContextSync(code: code, history: history, bots: bots))
    }

    private var botSessionIDs: Set<String> { bots?.sessionIDs ?? code.chatHost?.botSessionIDs() ?? [] }

    /// 实时跟随只在看得见记录时查：右边不是记录、侧栏占满了、标签页切走了、App 进了后台都停。
    private func updateTranscriptVisibility() {
        history.setTranscriptVisible(code.detail == .transcript && !code.sidebarOverlayShown && scenePhase != .background)
    }

    private func sessionList(onCollapse: @escaping () -> Void) -> some View {
        AgentHistorySessionList(
            history: history,
            // 「＋」不直接开：右边换成起始页，在那里选目录和工具。
            newSession: AgentHistoryNewSession(present: { code.showNewSessionPage() }),
            reveal: code.reveal,
            running: AgentHistoryRunning(rows: { code.topLevelChats.map { chatRow($0) } }, onSelect: { id in
                if let chat = code.chat(id), chat.task != nil { code.showTask(chat) } else { code.selectChat(id) }
                code.sidebarOverlayShown = false
            }, actions: AgentHistoryRunActions(end: { TerminalCloseGuard.requestEndChat($0, in: code) }), children: { taskRows }),
            onCollapse: onCollapse,
            onResume: { code.resume($0) },
            // 有 bot 才出这一组；新建在「＋」起始页与「≡」菜单里（不在这一组上再放一个「＋」）。
            topSection: {
                if let bots, !bots.store.profiles.isEmpty {
                    BotSidebarSection(bots: bots, code: code)
                }
            },
            onNewBot: bots == nil ? nil : { code.newBot() })
    }

    private func chatRow(_ chat: AgentdSession) -> AgentHistoryRunRow {
        AgentHistoryRunRow(
            id: chat.id, title: code.title(of: chat), tool: chat.tool,
            // 任务按派活时的目录归到项目里，不按 worktree 的位置。
            directory: chat.task?.directory ?? chat.directory,
            isSelected: code.selectedChatID == chat.id || chat.task != nil && code.isShownBeside(chat), path: chat.task == nil ? code.record(of: chat)?.path : nil,
            status: AgentHistoryRunStatus { chat.runStatus }, task: chat.task)
    }

    private var taskRows: AgentHistoryRunChildren {
        let placement = code.chatPlacement
        var children = AgentHistoryRunChildren()
        for chat in code.chats where chat.task != nil && !placement.isBotTask(chat) {
            if let parent = placement.parent(of: chat) {
                children.byRun[parent.id, default: []].append(chatRow(chat))
            } else if let path = chat.task.flatMap(placement.parentRecord)?.path {
                children.byPath[path, default: []].append(chatRow(chat))
            }
        }
        return children
    }

    // MARK: 右边

    @ViewBuilder private var detail: some View {
        switch shownDetail {
        case .empty:
            // 什么都没选（刚打开、点了「＋」、）：起始页。
            CodeTabNewSessionPage(code: code, history: history)
        case .transcript:
            VStack(spacing: 0) {
                AgentHistoryTranscriptStack(history: history, onResume: { file in code.resume(file) })
                    .environment(\.agentHistoryContinuesInline, code.continuesInline)
                // 直接输入就能续接。看着子代理的记录时没有（那是只读的）。
                if let file = history.selectedFile, history.subagentStack.isEmpty, code.continuesInline(file) {
                    AgentRecordComposer(code: code, file: file)
                }
            }
        case .bot(let id):
            if let bots, let profile = bots.store.profile(id) {
                BotDetailView(profile: profile, bots: bots, code: code).id(id)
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
        }
    }
}

/// Code 标签页右边要换成一份记录、它的第一页还没读回来时，接着画原来那一页（bot、聊天、起始页），不先换成
/// 只有标题和「读取中」的一页再换成内容。记录之间互相切换由 `AgentHistoryTranscriptStack` 自己垫着。
enum CodeTabDetailHold {
    /// - Parameters:
    ///   - presented: 上一次画的；nil = 还没画过。
    ///   - canStillDraw: 原来那一页还画得出来（bot、会话没被拿掉）。
    static func shown(target: CodeTabModel.Detail, presented: CodeTabModel.Detail?, transcript: AgentTranscriptModel?,
                      waitedOut: ObjectIdentifier?, canStillDraw: (CodeTabModel.Detail) -> Bool) -> CodeTabModel.Detail {
        guard target == .transcript, let presented, presented != .transcript, let transcript,
              AgentHistoryTranscriptStack.awaitsFirstPage(transcript, waitedOut: waitedOut),
              canStillDraw(presented) else { return target }
        return presented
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

/// 把侧栏底部「上下文」指到右边看着的那个会话的记录：bot 是它此刻那个 Claude 会话（桥接报上来的最后一个会话 ID），
/// 单独一层：找记录要读整张 `history.files`，放在这里列表一变只重算这一层，不连带整个 `CodeTabBrowser`。
private struct CodeContextSync: ViewModifier {
    let code: CodeTabModel
    let history: AgentHistoryModel
    let bots: CodeTabBots?

    func body(content: Content) -> some View {
        content
            .onChange(of: path, initial: true) { _, path in history.contextSessionPath = path }
            .onChange(of: tool, initial: true) { _, tool in history.contextSessionTool = tool }
            .modifier(AgentLiveContextSync(history: history, session: session))
    }

    private var session: AgentdSession? {
        switch code.detail {
        case .bot(let id): bots?.runtime.driver(for: id)?.session
        case .chat(let id): code.chats.first { $0.id == id }
        case .empty, .transcript: nil
        }
    }

    private var path: String? {
        switch code.detail {
        case .bot(let id):
            return bots?.runtime.hub(for: id)?.sessionIDs.last.flatMap(history.path(forSessionID:))
        case .chat(let id):
            return code.chats.first { $0.id == id }?.nativeSessionID.flatMap(history.path(forSessionID:))
        case .empty, .transcript:
            return nil
        }
    }

    /// 看着的会话是哪种工具的：记录还没写出来（新会话还没发过话）时底部的额度靠它放对工具。
    private var tool: AgentHistoryTool? {
        switch code.detail {
        case .bot(let id):
            return bots?.store.profile(id)?.tool
        case .chat(let id):
            return code.chats.first { $0.id == id }?.tool
        case .empty, .transcript:
            return nil
        }
    }
}
