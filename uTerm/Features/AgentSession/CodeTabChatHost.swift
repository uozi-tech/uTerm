import Foundation

/// Code 里的会话怎么跑：由常驻的 `agentd` 跑着（`AgentdHost`），几个标签页看的是同一批。
/// 本机的、控制着的另一台 Mac 的（`remote`）、SSH 主机的（`ssh`）：各用那台机器上的 `agentd`。
struct CodeTabChatHost {
    /// 包里带着执行程序。
    var isAvailable: @MainActor () -> Bool
    var host: AgentdHost
    /// 那台机器上有没有别的编码工具进程正用着这个会话。
    var use: @MainActor (AgentSessionUse.Target) async -> AgentSessionUse
    /// 跑过的会话记在哪（测试换成一次性的）。
    var defaults: UserDefaults = .standard
    /// 是哪台机器，记上次选的审批方式用。
    var place = "local"
    /// 另一台 Mac 的：经远控链路。
    var remote: AgentdRemoteLink?
    /// 那台 Mac 此刻连着。连上（再连上）时接一次。
    var isReachable: @MainActor () -> Bool = { true }
    /// 那台 Mac 上 bot 的会话：不在历史里列出来，也不能从这里续接。本机的由 `CodeTabBots` 给。
    var botSessionIDs: @MainActor () -> Set<String> = { [] }

    /// SSH 主机的。
    var ssh: AgentdSSHHost?

    static func server(_ ssh: AgentdSSHHost) -> CodeTabChatHost {
        CodeTabChatHost(isAvailable: { ssh.isAvailable }, host: ssh.host, use: { await ssh.use(of: $0) }, place: ssh.key, ssh: ssh)
    }

    /// 经一台配对的 Mac 用它的 SSH 主机上的。
    static func server(_ id: UUID, through client: RemoteMacClient) -> CodeTabChatHost {
        let link = client.agentLink(server: id)
        return CodeTabChatHost(isAvailable: { link.isAvailable }, host: link.host, use: { _ in .free }, place: AgentHistoryPinHost.server(id).stored,
                               remote: link, isReachable: { client.state == .connected })
    }

    /// 为什么跑不了会话；能用、还不知道为 nil。
    @MainActor var fallbackReason: String? { ssh?.note ?? remote.flatMap { AgentSessionText.fallback($0.availability) } }

    /// 历史列表里照样要列出来的会话。
    @MainActor var listedSessions: Set<String> { remote?.listedSessions ?? AgentChatLedger.sessionIDs(in: defaults) }

    /// 控制着的另一台 Mac 的。
    static func pairedMac(_ client: RemoteMacClient) -> CodeTabChatHost {
        let link = client.agentLink
        return CodeTabChatHost(isAvailable: { link.isAvailable }, host: link.host,
                               // 有没有别的程序开着，由那台 Mac 自己查（`AgentdRelay`）。
                               use: { _ in .free }, place: "mac:" + (client.knownDeviceID?.uuidString ?? ""),
                               remote: link, isReachable: { client.state == .connected },
                               botSessionIDs: { (client.consoles ?? []).sessionIDs })
    }
}

extension CodeTabChatHost {
    /// 新会话、接着一份记录时先用哪种审批方式：这个项目上次选的，没选过照用户自己在终端里的，都不知道就每次询问。
    @MainActor
    func startingApproval(for tool: AgentHistoryTool, in directory: String) async -> AgentdApprovalMode {
        if let last = AgentApprovalChoices.last(tool, in: directory, on: place, defaults: defaults), tool.approvalModes.contains(last) { return last }
        return await host.approvalDefault(for: tool, in: directory) ?? .ask
    }

    @MainActor
    func rememberApproval(_ mode: AgentdApprovalMode, for tool: AgentHistoryTool, in directory: String) {
        AgentApprovalChoices.remember(mode, for: tool, in: directory, on: place, defaults: defaults)
    }

    /// 新会话还没说话、用户也没选过时，换成该用的那种。
    @MainActor
    func applyStartingApproval(to session: AgentdSession) {
        Task {
            let mode = await startingApproval(for: session.tool, in: session.directory)
            if session.remoteID == nil, session.turns.isEmpty, !session.hasChosenApproval { session.options.approvalMode = mode }
        }
    }

    @MainActor
    func choseApproval(_ mode: AgentdApprovalMode, in session: AgentdSession) {
        session.hasChosenApproval = true
        if session.task == nil { rememberApproval(mode, for: session.tool, in: session.directory) }
    }
}

extension CodeTabChatHost {
    /// 接着一份记录说一句。会话正被别处写着就不发，抛出原因，什么都不留下。只是可能的，问过用户（`confirm`）再说，不继续抛 `CancellationError`。
    @MainActor
    func resume(_ file: AgentHistorySessionFile, in directory: String, title: String, history: AgentHistoryModel,
                prompt: String, files: [AgentdDraftFile], options: AgentdTurnOptions,
                confirm: @MainActor (String) async -> Bool) async throws -> AgentdSession {
        let paging = history.source.transcript(for: file)
        // 另一台 Mac 的：有没有别处开着由它自己查。
        if remote != nil {
            func resume(ignoringSuspicion: Bool) async throws -> AgentdSession {
                try await host.resumeRemotely(file, in: directory, title: title, paging: paging, prompt: prompt, files: files,
                                              options: options, ignoringSuspicion: ignoringSuspicion)
            }
            do { return try await resume(ignoringSuspicion: false) } catch AgentdWire.Failure.rejected(AgentSessionUse.suspectedCode, let message) {
                guard await confirm(message) else { throw CancellationError() }
                return try await resume(ignoringSuspicion: true)
            }
        }
        let key = AgentSessionWriters.Key(AgentHistoryPinKey(file)), holder = UUID()
        // 先占住再核对：核对的这一会儿里，终端那边也开不了它。
        guard host.writers.claim(key, for: holder) else { throw AgentdWire.Failure.rejected(code: "busy", message: AgentSessionText.busyElsewhere) }
        defer { host.writers.release(chat: holder) }
        func reject(_ message: String) -> AgentdWire.Failure { .rejected(code: "busy", message: message) }
        // 旧版 Code 留在终端里的。
        if host.writers.isTerminalWriting(key) { throw reject(AgentSessionText.busyInTerminal) }
        // Claude Code 自己登记着在跑的会话（控制台、别的终端 App 里的也在）；别的看进程。
        await history.refreshLiveSessions()
        if let live = history.liveSessions.first(where: { $0.key == key }) {
            throw reject(AgentSessionText.open(at: .init(pid: live.pid)))
        }
        switch await use(.init(tool: file.tool, sessionID: file.sessionID, directory: directory)) {
        case .free: break
        case .open(let place): throw reject(AgentSessionText.open(at: place))
        case .suspected(let place):
            guard await confirm(AgentSessionText.mayBeOpen(file.tool, at: place)) else { throw CancellationError() }
        }
        host.writers.release(chat: holder)
        let chat = host.makeSession(tool: file.tool, directory: directory, title: title, resuming: file.sessionID, paging: paging)
        _ = host.writers.claim(key, for: chat.id)
        chat.options = options
        // 先把之前的记录读出来再换过去：不闪一下空白。
        await chat.readRecord()
        chat.send(prompt, files: files)
        return chat
    }
}
