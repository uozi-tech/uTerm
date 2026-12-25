import Foundation

/// Code 里的聊天怎么开。只有本机的 Code 有：Agent 由包里的 `agentd` 跑着，经沙盒外的辅助程序拉起。
struct CodeTabChatHost {
    /// 能用聊天跑的编码工具。
    static let tools: Set<AgentHistoryTool> = [.claude, .codex]

    /// 此刻能不能开（设置里打开了、包里带着执行程序）。每次现问：设置随时会改。
    var isAvailable: @MainActor () -> Bool
    /// 起一个执行程序，接上它。
    var connect: AgentdSession.Connect
    /// 这台 Mac 上有没有别的编码工具进程正开着这个会话。
    var isOpenInProcess: @MainActor (_ sessionID: String) async -> Bool
    var writers: AgentSessionWriters = .shared
    /// 聊过的会话记在哪（测试换成一次性的）。
    var defaults: UserDefaults = .standard

    @MainActor static var live: CodeTabChatHost {
        CodeTabChatHost(
            isAvailable: { AgentdHelper.isBundled && UserDefaults.standard.bool(forKey: DefaultsKey.codeChatEnabled) },
            connect: { AgentdSocket(try await LocalShellService.shared.client.openAgentd()) },
            isOpenInProcess: { sessionID in
                guard let command = AgentSessionWriters.processCheckCommand(sessionID: sessionID) else { return false }
                // 没找到时管道最后的 `head` 也是成功退出。查不了（辅助程序连不上）时聊天自己也起不来，会报那边的错。
                let found = try? await RemoteMacFileProvider.localShellAgent().exec(command)
                return found?.isEmpty == false
            })
    }
}

/// 包里的执行程序。构建时没给就没有（见 `docs/agent-session.md`），那时聊天的入口都不出现。
nonisolated enum AgentdHelper {
    static let executable = "uterm-agentd"

    static let isBundled = FileManager.default.isExecutableFile(
        atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(executable)").path)
}

extension CodeTabModel {
    var canChat: Bool { chatHost?.isAvailable() == true }

    /// 起始页「用聊天开始」。
    @discardableResult
    func startChat(tool: AgentHistoryTool, in directory: String, model: String? = nil) -> AgentdSession? {
        guard canChat, let chatHost else { return nil }
        chooseNewSessionDirectory(directory)
        let chat = AgentdSession(tool: tool, directory: directory, model: model, writers: chatHost.writers,
                                 onNativeSession: { [weak self] in self?.chatDidOpen($0) }, connect: chatHost.connect)
        show(chat)
        return chat
    }

    /// 记录标题行上的「用聊天继续」。会话正被别处写着就不开，给一句说明；已经有聊天开着它就回到那个聊天。
    @discardableResult
    func resumeInChat(_ file: AgentHistorySessionFile, model: String? = nil) async -> AgentdSession? {
        guard canChat, let chatHost, let history, let directory = history.resumeCommand(for: file)?.directory else { return nil }
        let pin = AgentHistoryPinKey(file)
        let key = AgentSessionWriters.Key(pin)
        guard !preparingChats.contains(key) else { return nil }
        if isHeldByChat(pin) { return nil }

        let chat = AgentdSession(tool: file.tool, directory: directory,
                                 title: AgentHistoryText.sessionTitle(file, metadata: history.metadata[file.path]),
                                 model: model, resuming: file.sessionID, paging: history.source.transcript(for: file),
                                 writers: chatHost.writers,
                                 onNativeSession: { [weak self] in self?.chatDidOpen($0) }, connect: chatHost.connect)
        // 先占住再核对：核对的这一会儿里，终端那边也开不了它。
        guard chatHost.writers.claim(key, for: chat.id) else { return nil }
        preparingChats.insert(key)
        let busy = await isWrittenElsewhere(key, file: file, host: chatHost, history: history)
        preparingChats.remove(key)
        guard !busy else {
            chatHost.writers.release(chat: chat.id)
            notice = AgentSessionText.busyInTerminal
            return nil
        }
        show(chat)
        return chat
    }

    private func isWrittenElsewhere(_ key: AgentSessionWriters.Key, file: AgentHistorySessionFile, host: CodeTabChatHost,
                                    history: AgentHistoryModel) async -> Bool {
        if runs.contains(where: { !$0.isEnded && ($0.path == file.path || $0.key.map(AgentSessionWriters.Key.init) == key) })
            || host.writers.isTerminalWriting(key) { return true }
        // Claude Code 自己登记着在跑的会话（控制台、别的终端 App 里的也在）；Codex 没有，看进程的参数。
        await history.refreshLiveSessions()
        if history.liveSessions.contains(where: { $0.key == key }) { return true }
        return await host.isOpenInProcess(file.sessionID)
    }

    /// 这个会话有聊天开着：终端里不能再继续它。是这里的聊天就切过去，是别处的给一句说明。
    func isHeldByChat(_ key: AgentHistoryPinKey) -> Bool {
        guard let chatHost, let holder = chatHost.writers.chat(holding: .init(key)) else { return false }
        if chats.contains(where: { $0.id == holder }) {
            selectChat(holder)
        } else {
            notice = AgentSessionText.busyInChat
        }
        return true
    }

    private func show(_ chat: AgentdSession) {
        chats.append(chat)
        selectChat(chat.id)
        Task { await chat.start() }
    }

    func selectChat(_ id: UUID) {
        showNewSessionPage() // 别的选中都清掉。
        selectedChatID = id
    }

    /// 结束一个聊天：执行程序退出，侧栏里它那一行拿掉。有记录的右边换成它的记录。
    func endChat(_ id: UUID) {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return }
        let chat = chats.remove(at: index)
        chat.close()
        let wasSelected = selectedChatID == id
        if wasSelected { selectedChatID = nil }
        Task { [weak self] in
            await self?.refreshList()
            guard let self, wasSelected, detail == .empty, let native = chat.nativeSessionID,
                  let file = history?.file(tool: chat.tool, sessionID: native) else { return }
            history?.select(file)
        }
    }

    private func chatDidOpen(_ sessionID: String) {
        guard let chatHost else { return }
        AgentChatLedger.record(sessionID, in: chatHost.defaults)
        syncChatListing()
    }

    /// 聊过的会话在历史列表里照样列出来（见 `AgentChatLedger`）。
    func syncChatListing() {
        guard let chatHost else { return }
        let ids = AgentChatLedger.sessionIDs(in: chatHost.defaults)
        connection?.listedSessionIDs = ids
        history?.listedSessionIDs = ids
    }
}

extension AgentSessionWriters.Key {
    init(_ key: AgentHistoryPinKey) { self.init(tool: key.tool, sessionID: key.sessionID.lowercased()) }
}
