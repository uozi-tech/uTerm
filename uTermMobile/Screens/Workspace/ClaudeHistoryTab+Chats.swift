import SwiftUI

/// 配对的 Mac 上不进终端的会话（`docs/agent-session.md`「远程」）：由那台 Mac 的 `agentd` 跑着，这里看、接着聊、审批、
/// 停止、新开，不再请它开终端。做不了的（那台 Mac 版本旧、没带执行程序、Antigravity、直连主机）照旧。
extension ClaudeHistoryTab {
    var agentLink: AgentdRemoteLink? { remoteMac?.agentLink }

    func canChat(with tool: AgentHistoryTool) -> Bool { agentLink?.isAvailable == true && agentLink?.host.runs(tool) == true }

    /// 那台 Mac 连着。
    var canReachChats: Bool { remoteMac?.state == .connected }
    var chatFallbackReason: String? { agentLink.flatMap { AgentSessionText.fallback($0.availability) } }

    var chats: [AgentdSession] { agentLink?.isAvailable == true ? agentLink?.host.sessions ?? [] : [] }
    func chat(_ id: UUID) -> AgentdSession? { chats.first { $0.id == id } }
    var selectedChat: AgentdSession? { selectedChatID.flatMap(chat) }

    var chatPlacement: AgentChatPlacement {
        AgentChatPlacement(chats: chats, botSessionIDs: consoleSessionIDs, parentRecord: { [weak self] task in
            guard let tool = task.parentTool, let id = task.parentNativeSessionID else { return nil }
            return self?.connection.history?.file(tool: tool, sessionID: id)
        })
    }

    func record(of chat: AgentdSession) -> AgentHistorySessionFile? {
        chat.nativeSessionID.flatMap { connection.history?.file(tool: chat.tool, sessionID: $0) }
    }

    var chatRecordPaths: Set<String> { Set(chatPlacement.topLevel.compactMap { record(of: $0)?.path }) }

    func title(of chat: AgentdSession) -> String {
        if chat.task == nil, let file = record(of: chat), let title = connection.history?.metadata[file.path]?.title { return title }
        return chat.title ?? AgentHistoryText.newSession
    }

    // MARK: 连接

    func connectChats() async {
        guard let agentLink else { return }
        await agentLink.start()
        if agentLink.isAvailable { await chatRecordsChanged() }
    }

    /// 那台 Mac 上有会话写了新记录：重列。
    func chatRecordsChanged() async {
        guard let agentLink else { return }
        connection.listedSessionIDs = agentLink.listedSessions
        guard let history = connection.history else { return }
        history.listedSessionIDs = agentLink.listedSessions
        await history.reload(showsLoading: false)
    }

    // MARK: 看、说

    /// 点了通知：等连上再切到那个会话。它已经结束了的停在列表。
    func showChat(remoteID: String) async {
        // 从通知冷启动时那台 Mac 还在连。
        for _ in 0..<100 where !canReachChats { try? await Task.sleep(for: .milliseconds(200)) }
        await agentLink?.start()
        if let chat = chats.first(where: { $0.remoteID == remoteID }) { selectChat(chat.id) }
    }

    func selectChat(_ id: UUID) {
        restoredSelection = nil
        selectedConsoleID = nil
        runs.focus(nil)
        connection.history?.select(nil)
        selectedChatID = id
    }

    /// 从那台 Mac 接回来的会话第一次显示时，把之前的记录读出来。
    func prepareRecord(of chat: AgentdSession) async {
        if chat.nativeSessionID != nil, record(of: chat) == nil { await chatRecordsChanged() }
        chat.provideRecord { [weak self] in
            guard let self, let file = self.record(of: chat) else { return nil }
            return self.connection.history?.source.transcript(for: file)
        }
        await chat.readRecord()
    }

    /// 新开一个。说第一句话时才真的起。不能这样开的为 false，调用方照旧请 Mac 开终端。
    func startChat(tool: AgentHistoryTool, in directory: String) -> Bool {
        guard canChat(with: tool), let agentLink else { return false }
        selectChat(agentLink.host.makeSession(tool: tool, directory: directory).id)
        return true
    }

    /// 这份记录下面放不放输入框：能续接，又没有终端正跑着它。
    func continuesInline(_ file: AgentHistorySessionFile) -> Bool {
        canChat(with: file.tool) && runs.run(forSession: file.path) == nil && connection.history?.resumeCommand(for: file) != nil
    }

    /// 接着一份记录说一句。做不成抛出原因，什么都不留下。
    func continueRecord(_ file: AgentHistorySessionFile, prompt: String, files: [AgentdDraftFile] = [], model: String?, approvalMode: AgentdApprovalMode) async throws {
        guard let agentLink, let history = connection.history, let directory = history.resumeCommand(for: file)?.directory else {
            throw AgentdWire.Failure.disconnected
        }
        let host = agentLink.host!
        let chat: AgentdSession
        if let running = host.writers.chat(holding: .init(AgentHistoryPinKey(file))).flatMap(host.session) {
            guard running.send(prompt, files: files) else { throw AgentdWire.Failure.rejected(code: "busy", message: AgentSessionText.busyElsewhere) }
            chat = running
        } else {
            chat = try await host.resumeRemotely(file, in: directory, title: AgentHistoryText.sessionTitle(file, metadata: history.metadata[file.path]),
                                                 paging: history.source.transcript(for: file), prompt: prompt, files: files, model: model, approvalMode: approvalMode)
        }
        // 等的这一会儿看别的去了：不抢过来。
        if history.selectedFile?.path == file.path { selectChat(chat.id) }
    }

    /// 结束一个会话（派出的任务是取消、移除）。有记录的回到它的记录。
    func endChat(_ id: UUID) {
        guard let host = agentLink?.host, let chat = chat(id) else { return }
        let wasSelected = selectedChatID == id
        let record = chat.task == nil ? record(of: chat) : nil
        host.close(chat)
        guard wasSelected, self.chat(id) == nil else { return }
        selectedChatID = nil
        if let record { select(record) }
    }
}

/// 列表里跑着的一个：终端里的，或者不进终端的。
enum CodeListRun: Identifiable {
    case run(CodeRunBoard<TermTab>.Run)
    case chat(AgentdSession, path: String?)

    nonisolated var id: UUID {
        switch self {
        case .run(let run): run.id
        case .chat(let chat, _): chat.id
        }
    }

    var sessionPath: String? {
        switch self {
        case .run(let run): run.sessionPath
        case .chat(_, let path): path
        }
    }

    /// 任务按派活时的目录归到项目里，不按 worktree 的位置。
    var directory: String {
        switch self {
        case .run(let run): run.directory
        case .chat(let chat, _): chat.task?.directory ?? chat.directory
        }
    }

    var tool: AgentHistoryTool {
        switch self {
        case .run(let run): run.tool
        case .chat(let chat, _): chat.tool
        }
    }

    var isEnded: Bool { if case .run(let run) = self { !run.isRunning } else { false } }

    var status: CodeRunStatus {
        switch self {
        case .run(let run): CodeRunStatus.of(isEnded: !run.isRunning, report: run.terminal.programReport)
        case .chat(let chat, _): chat.runStatus
        }
    }

    func isShown(in code: CodeTabRuns?) -> Bool {
        switch self {
        case .run(let run): code?.board.focusedID == run.id && run.showsTerminal
        case .chat(let chat, _): code?.tab.selectedChatID == chat.id
        }
    }

    func show(in tab: ClaudeHistoryTab) {
        switch self {
        case .run(let run): tab.focusRun(run.id)
        case .chat(let chat, _): tab.selectChat(chat.id)
        }
    }

    func end(in tab: ClaudeHistoryTab) {
        switch self {
        case .run(let run): tab.endRun(run.id)
        case .chat(let chat, _): tab.endChat(chat.id)
        }
    }
}
