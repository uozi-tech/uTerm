import SwiftUI

/// 不进终端的会话（`docs/agent-session.md`「远程」、`docs/agent-ssh.md`）：由那台 Mac 或主机的 `agentd` 跑着，这里看、接着聊、
/// 审批、停止、新开。做不了的（版本旧、没带执行程序、没同意安装）照旧开终端。
extension ClaudeHistoryTab {
    /// 会话在哪台机器的 `agentd` 里：配对的 Mac 的、直连的 SSH 主机的，或者经一台 Mac 转的那台主机的。
    var chatHost: CodeTabChatHost? {
        if let remoteMac { return .pairedMac(remoteMac) }
        if let macRoute { return .server(host.id, through: macRoute) }
        return serverChatHost
    }

    func canChat(with tool: AgentHistoryTool) -> Bool {
        guard let chatHost, chatHost.isAvailable() else { return false }
        return chatHost.host.runs(tool)
    }

    /// 那台 Mac 连着；直连的主机一直算，连不连得上由它自己试。
    var canReachChats: Bool { chatHost?.isReachable() ?? false }
    var chatFallbackReason: String? { chatHost?.fallbackReason }

    var chats: [AgentdSession] {
        guard let chatHost, chatHost.isAvailable() else { return [] }
        return chatHost.host.sessions
    }

    /// 主机上还没装执行程序：先问用户、装好，再做 `action`（没装成的照旧）。不用问的为 false。
    func offersInstall(then action: @escaping @MainActor () -> Void) -> Bool {
        guard let ssh = chatHost?.ssh, ssh.needsInstall, !isOfferingInstall else { return false }
        isOfferingInstall = true
        Task {
            await ssh.offerInstall()
            action()
            isOfferingInstall = false
        }
        return true
    }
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
        guard let chatHost else { return }
        if let ssh = chatHost.ssh { await ssh.start(for: self) } else { await chatHost.remote?.start() }
        if chatHost.isAvailable() { await chatRecordsChanged() }
    }

    /// 那台 Mac 上有会话写了新记录：重列。
    func chatRecordsChanged() async {
        guard let chatHost else { return }
        connection.listedSessionIDs = chatHost.listedSessions
        guard let history = connection.history else { return }
        history.listedSessionIDs = chatHost.listedSessions
        await history.reload(showsLoading: false)
    }

    // MARK: 看、说

    /// 点了通知：等连上再切到那个会话。它已经结束了的停在列表。
    func showChat(remoteID: String) async {
        // 从通知冷启动时那台 Mac 还在连。
        for _ in 0..<100 where !canReachChats || connection.history == nil { try? await Task.sleep(for: .milliseconds(200)) }
        await connectChats()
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
        guard canChat(with: tool), let chatHost else { return false }
        selectChat(chatHost.host.makeSession(tool: tool, directory: directory).id)
        return true
    }

    /// 这份记录下面放不放输入框：能续接，又没有终端正跑着它。
    func continuesInline(_ file: AgentHistorySessionFile) -> Bool {
        canChat(with: file.tool) && runs.run(forSession: file.path) == nil && connection.history?.resumeCommand(for: file) != nil
    }

    /// 接着一份记录说一句。做不成抛出原因，什么都不留下。
    func continueRecord(_ file: AgentHistorySessionFile, prompt: String, files: [AgentdDraftFile] = [], model: String?, approvalMode: AgentdApprovalMode) async throws {
        guard let chatHost, let history = connection.history, let directory = history.resumeCommand(for: file)?.directory else {
            throw AgentdWire.Failure.disconnected
        }
        let host = chatHost.host, chat: AgentdSession
        if let running = host.writers.chat(holding: .init(AgentHistoryPinKey(file))).flatMap(host.session) {
            guard running.send(prompt, files: files) else { throw AgentdWire.Failure.rejected(code: "busy", message: AgentSessionText.busyElsewhere) }
            chat = running
        } else {
            chat = try await chatHost.resume(file, in: directory, title: AgentHistoryText.sessionTitle(file, metadata: history.metadata[file.path]),
                                             history: history, isInTerminal: runs.run(forSession: file.path) != nil,
                                             prompt: prompt, files: files, model: model, approvalMode: approvalMode)
        }
        // 等的这一会儿看别的去了：不抢过来。
        if history.selectedFile?.path == file.path { selectChat(chat.id) }
    }

    /// 结束一个会话（派出的任务是取消、移除）。有记录的回到它的记录。
    func endChat(_ id: UUID) {
        guard let host = chatHost?.host, let chat = chat(id) else { return }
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
