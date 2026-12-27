import Foundation

/// 在右侧面板里打开：派出的任务、子代理、别的会话、文件各占一个标签，中间看着的那个不动。
extension CodeTabModel {
    /// 此刻右侧面板归哪个项目、bot；起始页没有。
    var panelScope: AgentOverviewScope? { overviewScope(bots: bots) }

    /// 面板里现在看着的那个标签；面板收着为 nil。
    var shownPanelItem: CodePanelItem? { panel.isShown ? panelScope.map(panel.current(in:)) : nil }

    // MARK: 认标签

    /// 会话在面板里的名字：任务按任务的编号，别的按「工具:会话 ID」，`agentd` 重启、重开 App 之后还认得。
    func panelRef(of chat: AgentdSession) -> String {
        if let task = chat.task { return "task:" + task.id }
        return chat.nativeSessionID.map { AgentHistoryPinKey(tool: chat.tool, sessionID: $0).stored } ?? CodePanelItem.temporary + chat.id.uuidString
    }

    func panelItem(of chat: AgentdSession) -> CodePanelItem { CodePanelItem(kind: .chat, ref: panelRef(of: chat), name: title(of: chat)) }

    func panelItem(of file: AgentHistorySessionFile) -> CodePanelItem {
        CodePanelItem(kind: .chat, ref: AgentHistoryPinKey(file).stored, name: AgentHistoryText.sessionTitle(file, metadata: history?.metadata[file.path]))
    }

    func chat(forPanel ref: String?) -> AgentdSession? {
        guard let ref else { return nil }
        // 新会话有了 ID 之后，按原来那个名字也找得到。
        if ref.hasPrefix(CodePanelItem.temporary) { return chats.first { CodePanelItem.temporary + $0.id.uuidString == ref } }
        return chats.first { panelRef(of: $0) == ref }
    }

    func record(forPanel ref: String) -> AgentHistorySessionFile? { AgentHistoryPinKey(stored: ref).flatMap { history?.file(for: $0) } }

    /// 连上了、列表也读完了：这时还找不到的就是没有了。
    var isPanelSettled: Bool {
        guard let history, history.phase == .ready, !history.isListing else { return false }
        guard let chatHost, chatHost.isAvailable(), chatHost.isReachable() else { return true }
        return chatHost.host.isLinked
    }

    func isGone(_ item: CodePanelItem) -> Bool {
        switch item.kind {
        case .sessions, .process, .file: false
        case .chat: chat(forPanel: item.ref) == nil && record(forPanel: item.ref) == nil
        case .agent: chat(forPanel: item.session).map { chat in chat.anyRun(item.ref) == nil } ?? true
        }
    }

    // MARK: 打开

    /// 右边打开一个会话。没有面板的地方（起始页）照旧换中间。
    func openBeside(_ chat: AgentdSession) {
        guard let scope = panelScope else { return selectChat(chat.id) }
        panel.open(panelItem(of: chat), in: scope)
    }

    func openBeside(_ file: AgentHistorySessionFile) {
        guard let scope = panelScope else { return }
        panel.open(panelItem(of: file), in: scope)
    }

    func openBeside(_ target: AgentOverviewEntry.Target) {
        switch target {
        case .chat(let id): chat(id).map(openBeside)
        case .record(let path): history?.file(at: path).map(openBeside)
        case .run(let id, let run): if let chat = chat(id), let run = chat.anyRun(run) { openBeside(run, of: chat) }
        }
    }

    /// 点了过程里、任务条里的一个。
    func openBeside(_ run: AgentRun, of session: AgentdSession) {
        if run.kind == .task {
            if let child = session.tasks.first(where: { $0.task?.id == run.id }) { openBeside(child) }
            return
        }
        guard let scope = panelScope else { return }
        panel.open(CodePanelItem(kind: .agent, ref: run.id, session: panelRef(of: session), name: run.name), in: scope)
    }

    /// 会话、bot 里点一个子代理、任务能做什么。
    func runActions(for session: AgentdSession, control: AgentTranscriptMetalControl?) -> AgentRunActions {
        AgentRunActions(record: { [weak self, weak session] run in
            guard let self, let session else { return nil }
            return { self.openBeside(run, of: session) }
        }, reveal: { [weak control] slot in control?.reveal(itemID: slot) }, opensRecord: true)
    }

    /// 左侧栏里点了一个派出的任务：中间切到派它的会话或 bot，任务开在右边。找不到是谁派的，中间就看它自己。
    func showTask(_ chat: AgentdSession) {
        let placement = chatPlacement
        if let bot = bots?.store.profiles.first(where: { profile in bots?.runtime.driver(for: profile.id)?.tasks.contains { $0 === chat } == true }) {
            if detail != .bot(bot.id) { selectBot(bot.id) }
        } else if let parent = placement.parent(of: chat) {
            if detail != .chat(parent.id) { selectChat(parent.id) }
        } else if let record = chat.task.flatMap(placement.parentRecord) {
            history?.select(record)
            historySelectionChanged()
        } else {
            return selectChat(chat.id)
        }
        openBeside(chat)
        sidebarOverlayShown = false
    }

    /// 「在中间打开」。
    func openInCenter(_ item: CodePanelItem) {
        if let chat = chat(forPanel: item.ref) { selectChat(chat.id) } else if let file = record(forPanel: item.ref) { history?.select(file) }
        panel.dismissOverlay()
    }

    /// 右边正看着这个任务：左侧栏那一行也亮着。
    func isShownBeside(_ chat: AgentdSession) -> Bool { shownPanelItem.map { $0.kind == .chat && $0.ref == panelRef(of: chat) } ?? false }

    /// 这个标签上要用户处理的有几件。
    func waitingCount(_ item: CodePanelItem) -> Int {
        switch item.kind {
        case .sessions, .process, .file: 0
        case .chat: chat(forPanel: item.ref).map { chat in ([chat] + chat.tasks).reduce(0) { $0 + $1.approvals.count } } ?? 0
        case .agent: chat(forPanel: item.session)?.approvals.count { $0.subagentID == item.ref } ?? 0
        }
    }

    func panelTitle(_ item: CodePanelItem) -> String {
        switch item.kind {
        case .sessions: String(localized: "会话", comment: "Code 右侧面板的标签：会话总览")
        case .process: String(localized: "过程", comment: "Code 右侧面板的标签：bot 正在做的每一步")
        case .file: item.name
        case .chat: chat(forPanel: item.ref).map(title(of:)) ?? record(forPanel: item.ref).map { AgentHistoryText.sessionTitle($0, metadata: history?.metadata[$0.path]) } ?? item.name
        case .agent: chat(forPanel: item.session)?.anyRun(item.ref)?.name ?? item.name
        }
    }

    /// 会话没了、文件没了的标签安静地去掉。
    func prunePanel(in scope: AgentOverviewScope) {
        guard isPanelSettled else { return }
        for item in panel.stack(in: scope).items where isGone(item) { panel.close(item.id, in: scope) }
    }
}

extension AgentdSession {
    /// 按编号找一个子代理、后台命令：Codex、Antigravity 的只在那一轮的内容里。
    func anyRun(_ id: String) -> AgentRun? {
        if let run = background.first(where: { $0.id == id }) { return waiting(run) }
        for turn in turns.reversed() {
            for case .toolCall(let call) in turn.transcript.items.map(\.kind) { if let run = call.run, run.id == id { return run } }
        }
        return endedRuns.first { $0.id == id }
    }
}

extension AgentHistoryModel {
    /// 右侧面板里看的一份：和中间开着的各读各的，滚动、翻页互不影响。
    func panelTranscript(of file: AgentHistorySessionFile) async -> AgentTranscriptModel {
        let model = AgentTranscriptModel(file: file, pager: source.transcript(for: file), source: source, target: .session(file), followTiming: followTiming)
        await model.loadEarlier()
        return model
    }
}
