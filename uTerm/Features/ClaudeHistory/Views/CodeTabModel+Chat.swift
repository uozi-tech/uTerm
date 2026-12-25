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

    /// 控制着的另一台 Mac 的。
    static func pairedMac(_ client: RemoteMacClient) -> CodeTabChatHost {
        let link = client.agentLink
        return CodeTabChatHost(isAvailable: { link.isAvailable }, host: link.host,
                               // 有没有别的程序开着，由那台 Mac 自己查（`AgentdRelay`）。
                               isOpenInProcess: { _ in false },
                               remote: link, isReachable: { client.state == .connected },
                               botSessionIDs: { (client.consoles ?? []).sessionIDs })
    }

    @MainActor private static let sharedHost: AgentdHost = {
        let host = AgentdHost(writers: .shared, bundledBuild: AgentdHostPackage.manifest()?.build, connect: { AgentdSocket(try await LocalShellService.shared.client.openAgentd()) })
        host.onNativeSession = { AgentChatLedger.record($0) }
        #if os(macOS)
        AgentChatNotifier.shared.watch(host, on: AgentChatNotifier.localHost)
        #endif
        return host
    }()

    @MainActor static var live: CodeTabChatHost {
        CodeTabChatHost(
            // 测试宿主里不碰真的：它和正式版用同一个数据目录。
            isAvailable: { AgentdHelper.isBundled && !TestHostEnvironment.isActive },
            host: sharedHost,
            isOpenInProcess: { sessionID in
                guard let command = AgentSessionWriters.processCheckCommand(sessionID: sessionID) else { return false }
                // 没找到时管道最后的 `head` 也是成功退出。查不了（辅助程序连不上）时会话自己也起不来，会报那边的错。
                let found = try? await RemoteMacFileProvider.localShellAgent().exec(command)
                return found?.isEmpty == false
            })
    }
}

/// 包里的执行程序。构建时没给就没有（见 `docs/agent-session.md`），那时照旧在终端里跑。
nonisolated enum AgentdHelper {
    static let executable = "uterm-agentd"

    static let isBundled = FileManager.default.isExecutableFile(
        atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(executable)").path)
}

extension CodeTabModel {
    /// 这个标签页的会话由谁跑；不支持、包里没带执行程序为 nil。
    private var agentd: AgentdHost? {
        guard let chatHost, chatHost.isAvailable() else { return nil }
        return chatHost.host
    }

    func canChat(with tool: AgentHistoryTool) -> Bool { agentd?.runs(tool) ?? false }

    /// 经 `agentd` 跑的全部会话，含派出的任务。
    var chats: [AgentdSession] { agentd?.sessions ?? [] }

    /// 点了通知：等连上（App 刚启动时）再切到那个会话。它已经结束了的什么也不做。
    func showChat(remoteID: String) async {
        await connectChats()
        if let chat = chats.first(where: { $0.remoteID == remoteID }) { selectChat(chat.id) }
    }

    func chat(_ id: UUID) -> AgentdSession? { chats.first { $0.id == id } }

    var chatPlacement: AgentChatPlacement {
        AgentChatPlacement(chats: chats, botSessionIDs: botSessionIDs, parentRecord: { [weak self] in self?.parentRecord(of: $0) })
    }

    var topLevelChats: [AgentdSession] { chatPlacement.topLevel }

    var busyChatCount: Int { chats.reduce(0) { $0 + ($1.isBusy ? 1 : 0) } }

    // MARK: 记录

    /// 这个会话的记录（历史列表里那一份）。
    func record(of chat: AgentdSession) -> AgentHistorySessionFile? {
        chat.nativeSessionID.flatMap { history?.file(tool: chat.tool, sessionID: $0) }
    }

    /// 派出这个任务的会话的记录。
    func parentRecord(of task: AgentdTask) -> AgentHistorySessionFile? {
        guard let tool = task.parentTool, let id = task.parentNativeSessionID else { return nil }
        return history?.file(tool: tool, sessionID: id)
    }

    /// 跑着的会话的记录：很久没动过也留在列表里。
    var activeRecordPaths: Set<String> {
        Set(runs.compactMap(\.path) + topLevelChats.compactMap { record(of: $0)?.path })
    }

    var taskSessionIDs: Set<String> { chatPlacement.taskSessionIDs }

    /// 记录里的名字（编码工具起的、用户改的）优先，没有才用第一句话。
    func title(of chat: AgentdSession) -> String {
        if chat.task == nil, let file = record(of: chat), let title = history?.metadata[file.path]?.title { return title }
        return chat.title ?? AgentHistoryText.newSession
    }

    /// 从 `agentd` 接回来的会话第一次显示时，把之前的记录读出来。
    func prepareRecord(of chat: AgentdSession) async {
        if chat.nativeSessionID != nil, record(of: chat) == nil { await refreshList() }
        chat.provideRecord { [weak self] in
            guard let self, let file = self.record(of: chat) else { return nil }
            return self.history?.source.transcript(for: file)
        }
        await chat.readRecord()
    }

    /// 有会话写了新记录就变（视图据此叫 `chatRecordsChanged`）。
    var chatRecordRevision: Int { agentd?.recordRevision ?? 0 }

    func chatRecordsChanged() async {
        syncChatListing()
        await refreshList()
    }

    /// 经 `agentd` 跑过的会话在历史列表里照样列出来（见 `AgentChatLedger`）。
    func syncChatListing() {
        guard let chatHost else { return }
        let ids = chatHost.remote?.listedSessions ?? AgentChatLedger.sessionIDs(in: chatHost.defaults)
        connection?.listedSessionIDs = ids
        history?.listedSessionIDs = ids
    }

    // MARK: 新开、续接

    /// 打开标签页时连上 `agentd`：上次留着的会话、任务随之出现在侧栏里。
    func connectChats() async {
        if let ssh = chatHost?.ssh { return await ssh.start(for: self) }
        guard let remote = chatHost?.remote else { await agentd?.start(); return }
        await remote.start()
        // 那台 Mac 说了哪些会话要列出来。
        if remote.isAvailable { await chatRecordsChanged() }
    }

    var canReachChats: Bool { chatHost?.isReachable() ?? true }

    /// 控制着的那台 Mac 不能这样跑会话的原因（版本旧、没带执行程序）：会话在终端里开。能跑、还不知道为 nil。
    var chatFallbackReason: String? { chatHost?.ssh?.note ?? chatHost?.remote.flatMap { AgentSessionText.fallback($0.availability) } }

    /// SSH 主机上还没装执行程序：先问用户、装好，再做 `action`（没装成的照旧在终端里做）。不用问的为 false。
    func offersInstall(for tool: AgentHistoryTool, then action: @escaping @MainActor () -> Void) -> Bool {
        guard let ssh = chatHost?.ssh, ssh.needsInstall, !isOfferingInstall else { return false }
        isOfferingInstall = true
        Task {
            await ssh.offerInstall()
            action()
            isOfferingInstall = false
        }
        return true
    }

    var takesAttachments: Bool { agentd?.takesAttachments ?? true }

    func reconnectChats() async { await agentd?.reconnect() }

    func models(for tool: AgentHistoryTool) -> [AgentdModel] { agentd?.models[tool] ?? [] }

    func loadModels(for tool: AgentHistoryTool) async { await agentd?.loadModels(for: tool) }

    /// 起始页「开始」。说第一句话时才真的起。
    @discardableResult
    func startChat(tool: AgentHistoryTool, in directory: String) -> AgentdSession? {
        guard canChat(with: tool), let agentd else { return nil }
        chooseNewSessionDirectory(directory)
        let chat = agentd.makeSession(tool: tool, directory: directory)
        selectChat(chat.id)
        return chat
    }

    /// 这份记录下面放不放输入框：能续接，又没有终端正跑着它。
    func continuesInline(_ file: AgentHistorySessionFile) -> Bool {
        canChat(with: file.tool) && run(for: file.path) == nil && history?.resumeCommand(for: file) != nil
    }

    /// 在记录下面的输入框里说了一句：接着这个会话往下聊。会话正被别处写着就不发，给一句说明，返回 false（留着输入框里的字）。
    func continueRecord(_ file: AgentHistorySessionFile, prompt: String, files: [AgentdDraftFile] = [], model: String?, approvalMode: AgentdApprovalMode) async -> Bool {
        guard let chatHost, let agentd, let history, canChat(with: file.tool),
              let directory = history.resumeCommand(for: file)?.directory else { return false }
        let key = AgentSessionWriters.Key(AgentHistoryPinKey(file))
        if let chat = agentd.writers.chat(holding: key).flatMap(agentd.session) {
            // 已经在跑着（从搜索结果点到了它的记录）：就在那里说。
            guard chat.send(prompt, files: files) else {
                selectChat(chat.id)
                return false
            }
            selectChat(chat.id)
            return true
        }
        guard preparingChats.insert(key).inserted else { return false }
        defer { preparingChats.remove(key) }
        let title = AgentHistoryText.sessionTitle(file, metadata: history.metadata[file.path])
        if chatHost.remote != nil {
            do {
                let chat = try await agentd.resumeRemotely(file, in: directory, title: title, paging: history.source.transcript(for: file),
                                                           prompt: prompt, files: files, model: model, approvalMode: approvalMode)
                if history.selectedFile?.path == file.path { selectChat(chat.id) }
                return true
            } catch {
                notice = AgentSessionText.message(for: error)
                return false
            }
        }
        // 先占住再核对：核对的这一会儿里，终端那边也开不了它。
        let holder = UUID()
        guard agentd.writers.claim(key, for: holder) else { return false }
        let isBusy = await isWrittenElsewhere(key, file: file, host: chatHost, history: history)
        agentd.writers.release(chat: holder)
        guard !isBusy else {
            notice = AgentSessionText.busyInTerminal
            return false
        }
        let chat = agentd.makeSession(tool: file.tool, directory: directory,
                                      title: title,
                                      resuming: file.sessionID, paging: history.source.transcript(for: file))
        _ = agentd.writers.claim(key, for: chat.id)
        chat.model = model
        chat.approvalMode = approvalMode
        // 先把之前的记录读出来再换过去：不闪一下空白。
        await chat.readRecord()
        chat.send(prompt, files: files)
        if history.selectedFile?.path == file.path { selectChat(chat.id) }
        return true
    }

    private func isWrittenElsewhere(_ key: AgentSessionWriters.Key, file: AgentHistorySessionFile, host: CodeTabChatHost,
                                    history: AgentHistoryModel) async -> Bool {
        if runs.contains(where: { !$0.isEnded && ($0.path == file.path || $0.key.map(AgentSessionWriters.Key.init) == key) })
            || host.host.writers.isTerminalWriting(key) { return true }
        // Claude Code 自己登记着在跑的会话（控制台、别的终端 App 里的也在）；Codex 没有，看进程的参数。
        await history.refreshLiveSessions()
        if history.liveSessions.contains(where: { $0.key == key }) { return true }
        return await host.isOpenInProcess(file.sessionID)
    }

    func isRunningAsChat(_ key: AgentHistoryPinKey) -> Bool { agentd?.writers.chat(holding: .init(key)) != nil }

    /// 这个会话正由 `agentd` 跑着：终端里不能再继续它，切到它那里，说一句。
    func isHeldByChat(_ key: AgentHistoryPinKey) -> Bool {
        guard let agentd, let holder = agentd.writers.chat(holding: .init(key)) else { return false }
        if chat(holder) != nil { selectChat(holder) }
        notice = AgentSessionText.busyElsewhere
        return true
    }

    // MARK: 选择、结束

    /// 点了侧栏里一个跑着的会话：终端里的，或者经 `agentd` 跑的。
    func selectSession(_ id: UUID) {
        if chat(id) != nil { selectChat(id) } else { selectRun(id) }
    }

    func selectChat(_ id: UUID) {
        guard selectedChatID != id else { return }
        if let bot = chat(id)?.botID { return selectBot(bot) }
        showNewSessionPage() // 别的选中都清掉。
        selectedChatID = id
    }

    /// 离开了一个什么都没说过的新会话：不在侧栏里留着。
    func dropBlankChat(_ id: UUID) {
        if let chat = chat(id), chat.isBlank { agentd?.close(chat) }
    }

    /// 结束一个会话（派出的任务是取消、移除）。有记录的右边换成它的记录。
    func endChat(_ id: UUID) {
        guard let agentd, let chat = chat(id) else { return }
        let wasSelected = selectedChatID == id
        let record = chat.task == nil ? record(of: chat) : nil
        agentd.close(chat)
        guard wasSelected, self.chat(id) == nil else { return }
        selectedChatID = nil
        if let record { history?.select(record) }
    }
}
