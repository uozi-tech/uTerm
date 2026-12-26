import Foundation

/// Code 标签页里不进终端的会话怎么跑：由常驻的 `agentd` 跑着（`AgentdHost`），几个标签页看的是同一批。
/// 本机的、控制着的另一台 Mac 的（`remote`）、SSH 主机的（`ssh`）：各用那台机器上的 `agentd`。
struct CodeTabChatHost {
    /// 包里带着执行程序。
    var isAvailable: @MainActor () -> Bool
    var host: AgentdHost
    /// 这台 Mac 上有没有别的编码工具进程正开着这个会话。
    var isOpenInProcess: @MainActor (_ sessionID: String) async -> Bool
    /// 跑过的会话记在哪（测试换成一次性的）。
    var defaults: UserDefaults = .standard
    /// 另一台 Mac 的：经远控链路。
    var remote: AgentdRemoteLink?
    /// 那台 Mac 此刻连着。连上（再连上）时接一次。
    var isReachable: @MainActor () -> Bool = { true }
    /// 那台 Mac 上 bot 的会话：不在历史里列出来，也不能从这里续接。本机的由 `CodeTabBots` 给。
    var botSessionIDs: @MainActor () -> Set<String> = { [] }

    /// SSH 主机的。
    var ssh: AgentdSSHHost?

    static func server(_ ssh: AgentdSSHHost) -> CodeTabChatHost {
        CodeTabChatHost(isAvailable: { ssh.isAvailable }, host: ssh.host, isOpenInProcess: { await ssh.isOpenInProcess($0) }, ssh: ssh)
    }

    /// 经一台配对的 Mac 用它的 SSH 主机上的。
    static func server(_ id: UUID, through client: RemoteMacClient) -> CodeTabChatHost {
        let link = client.agentLink(server: id)
        return CodeTabChatHost(isAvailable: { link.isAvailable }, host: link.host, isOpenInProcess: { _ in false },
                               remote: link, isReachable: { client.state == .connected })
    }

    /// 会话为什么还是开在终端里；能用、还不知道为 nil。
    @MainActor var fallbackReason: String? { ssh?.note ?? remote.flatMap { AgentSessionText.fallback($0.availability) } }

    /// 历史列表里照样要列出来的会话。
    @MainActor var listedSessions: Set<String> { remote?.listedSessions ?? AgentChatLedger.sessionIDs(in: defaults) }

    /// 控制着的另一台 Mac 的。
    static func pairedMac(_ client: RemoteMacClient) -> CodeTabChatHost {
        let link = client.agentLink
        return CodeTabChatHost(isAvailable: { link.isAvailable }, host: link.host,
                               // 有没有别的程序开着，由那台 Mac 自己查（`AgentdRelay`）。
                               isOpenInProcess: { _ in false },
                               remote: link, isReachable: { client.state == .connected },
                               botSessionIDs: { (client.consoles ?? []).sessionIDs })
    }
}

extension CodeTabChatHost {
    /// 接着一份记录说一句。会话正被别处写着就不发，抛出原因，什么都不留下。`isInTerminal`：这个 Code 自己的终端里正跑着它。
    @MainActor
    func resume(_ file: AgentHistorySessionFile, in directory: String, title: String, history: AgentHistoryModel, isInTerminal: Bool,
                prompt: String, files: [AgentdDraftFile], model: String?, approvalMode: AgentdApprovalMode) async throws -> AgentdSession {
        let paging = history.source.transcript(for: file)
        // 另一台 Mac 的：有没有别处开着由它自己查。
        if remote != nil {
            return try await host.resumeRemotely(file, in: directory, title: title, paging: paging, prompt: prompt, files: files,
                                                 model: model, approvalMode: approvalMode)
        }
        let key = AgentSessionWriters.Key(AgentHistoryPinKey(file)), holder = UUID()
        // 先占住再核对：核对的这一会儿里，终端那边也开不了它。
        guard host.writers.claim(key, for: holder) else { throw AgentdWire.Failure.rejected(code: "busy", message: AgentSessionText.busyElsewhere) }
        var isBusy = isInTerminal || host.writers.isTerminalWriting(key)
        if !isBusy {
            // Claude Code 自己登记着在跑的会话（控制台、别的终端 App 里的也在）；Codex 没有，看进程的参数。
            await history.refreshLiveSessions()
            isBusy = history.liveSessions.contains { $0.key == key }
        }
        if !isBusy { isBusy = await isOpenInProcess(file.sessionID) }
        host.writers.release(chat: holder)
        guard !isBusy else { throw AgentdWire.Failure.rejected(code: "busy", message: AgentSessionText.busyInTerminal) }
        let chat = host.makeSession(tool: file.tool, directory: directory, title: title, resuming: file.sessionID, paging: paging)
        _ = host.writers.claim(key, for: chat.id)
        chat.model = model
        chat.approvalMode = approvalMode
        // 先把之前的记录读出来再换过去：不闪一下空白。
        await chat.readRecord()
        chat.send(prompt, files: files)
        return chat
    }
}
