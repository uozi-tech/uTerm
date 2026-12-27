import Foundation

extension CodeTabChatHost {
    @MainActor private static let sharedHost: AgentdHost = {
        let host = AgentdHost(writers: .shared, bundledBuild: AgentdHostPackage.manifest()?.build, watchesExits: true, connect: { AgentdSocket(try await LocalShellService.shared.client.openAgentd()) })
        host.onNativeSession = { AgentChatLedger.record($0) }
        if !TestHostEnvironment.isActive { host.runLedger = .live }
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
            use: { target in
                guard let command = AgentSessionUseProbe.command(sessionID: target.sessionID) else { return .free }
                // 查不了（辅助程序连不上）时会话自己也起不来，会报那边的错。
                return AgentSessionUseProbe.use(of: target, in: (try? await RemoteMacFileProvider.localShellAgent().exec(command)) ?? "")
            })
    }
}

/// 包里的执行程序（见 `docs/agent-session.md`）。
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
        Set(topLevelChats.compactMap { record(of: $0)?.path })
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
        let ids = chatHost.listedSessions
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

    /// 跑不了会话的原因（那台 Mac 版本旧、主机装不了执行程序、用户没同意装）。能跑、还不知道为 nil。
    var chatFallbackReason: String? { chatHost?.fallbackReason }

    /// SSH 主机上还没装执行程序：先问用户、装好，再做 `action`（没装成的说明原因）。不用问的为 false。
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

    var updateWaits: Bool { agentd?.isUpdateWaiting ?? false }

    /// 模型按钮写什么（`AgentModelShown`）。
    func shownModel(_ options: AgentdTurnOptions, at place: AgentModelPlace) -> AgentModelShown {
        agentd?.shownModel(options, at: place) ?? AgentModelShown(options, at: place, models: [], answers: [place.query(options): .unavailable])
    }

    func effectiveApproval(_ options: AgentdTurnOptions, at place: AgentModelPlace) -> AgentdApprovalMode? { agentd?.effectiveApproval(options, at: place) }

    func askModel(_ options: AgentdTurnOptions, at place: AgentModelPlace, connects: Bool = false) async {
        await agentd?.askModel(options, at: place, connects: connects)
    }

    var canAskModel: Bool { agentd?.canAskModel == true }

    var takesTurnOptions: Bool { agentd?.takesTurnOptions == true }

    func loadModels(for tool: AgentHistoryTool) async { await agentd?.loadModels(for: tool) }

    /// 起始页「开始」。说第一句话时才真的起。
    @discardableResult
    func startChat(tool: AgentHistoryTool, in directory: String) -> AgentdSession? {
        guard canChat(with: tool), let agentd else { return nil }
        chooseNewSessionDirectory(directory)
        let chat = agentd.makeSession(tool: tool, directory: directory)
        chatHost?.applyStartingApproval(to: chat)
        selectChat(chat.id)
        return chat
    }

    /// 这份记录下面放不放输入框：能续接。
    func continuesInline(_ file: AgentHistorySessionFile) -> Bool {
        canChat(with: file.tool) && history?.resumeDirectory(for: file) != nil
    }

    /// 在记录下面的输入框里说了一句：接着这个会话往下聊。会话正被别处写着就不发，给一句说明，返回 false（留着输入框里的字）。
    func continueRecord(_ file: AgentHistorySessionFile, prompt: String, files: [AgentdDraftFile] = [], options: AgentdTurnOptions) async -> Bool {
        guard let chatHost, let agentd, let history, canChat(with: file.tool),
              let directory = history.resumeDirectory(for: file) else { return false }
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
        do {
            let chat = try await chatHost.resume(file, in: directory, title: title, history: history,
                                                 prompt: prompt, files: files, options: options, confirm: usePrompt.ask)
            if history.selectedFile?.path == file.path { selectChat(chat.id) }
            return true
        } catch is CancellationError {
            return false
        } catch {
            notice = AgentSessionText.message(for: error)
            return false
        }
    }

    /// 这个会话已经在跑着：切到它那里，说一句。
    func isHeldByChat(_ key: AgentHistoryPinKey) -> Bool {
        guard let agentd, let holder = agentd.writers.chat(holding: .init(key)) else { return false }
        if chat(holder) != nil { selectChat(holder) } else { notice = AgentSessionText.busyElsewhere }
        return true
    }

    // MARK: 选择、结束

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
