import Foundation
import Observation
import SwiftData

/// Code 标签页里跑着的会话：建终端、打命令、看着程序退出、关掉。哪些在跑、看哪个、新会话怎么对上记录由
/// `CodeRunBoard` 管，这里是它和真终端（`TermTab`）之间的那一层。
///
/// 每个 run 的终端就是一个不在标签条上的 `TermTab`：连接（直连主机走 `PersistentSSHConnection`，同普通终端标签页）、
/// 断线重连、键盘条、实时活动、归档都照终端标签页那样算（工作区把它们算进去，见 `MobileWorkspace.allTerminals`）。
///
/// 命令后面接 `; exit`：程序一退出 shell 跟着结束、会话收尾，控制器翻成 `.disconnected`——这就是「程序退出」的信号，
/// 不用去猜前台是不是还是那个程序。会话留在主机上的（保持进程）断网只是重连，不会被当成退出；
/// 没有保持进程的主机断网，shell 和程序本来也跟着没了，当成退出是对的。
extension ClaudeHistoryTab {
    /// 这台主机能不能在标签页里跑：直连的主机可以；配对的 Mac 由 Mac 起（在它的 Code 标签页里，见 `ClaudeHistoryTab+MacActions`）
    /// 或者开终端标签页（见类型注释）。
    var runsInPlace: Bool { remoteMac == nil && canResume }

    /// 正在跑的终端（工作区算键盘、实时活动、归档、关前确认时要看）。
    var runTerminals: [TermTab] { runs.runs.map(\.terminal) }

    /// 详情此刻露出来、可以打字的终端：在看终端、连接中页已经撤下。键盘归它。
    var keyboardTerminal: TermTab? {
        // 看着控制台：只有打开了它的终端才有（聊天的输入框自己管焦点）。
        if selectedConsoleID != nil { return shownConsoleTerminal }
        guard let run = runs.focused, run.showsTerminal, run.isRunning, runCovers[run.id] == nil else { return nil }
        return run.terminal
    }

    /// 列表与详情标题行上这个 run 的名字：对上了记录用记录的标题，新会话叫「新会话」。镜像那台 Mac 的会话用 Mac 侧栏上的
    /// 名字（Mac 那边一直在重读它的记录，比这边读到的新）。
    func title(of run: CodeRunBoard<TermTab>.Run) -> String {
        if run.isMirrored, let title = runTitles[run.id] { return title }
        // 列表里读到的在前：跑着的会话的记录定期重读（`pollRuns`），标题跟着 Claude Code 后来起的名字走。
        if let path = run.sessionPath, let history = connection.history,
           let title = history.metadata[path]?.title { return title }
        if let title = runTitles[run.id] { return title }
        if run.isNewSession { return AgentHistoryText.newSession }
        return String(localized: "（无标题）\(String((run.sessionID ?? "").prefix(8)))")
    }

    // MARK: 起

    /// 「继续这个会话」：这份记录已经在跑就回到它的终端，没有就起一个。
    func resumeInPlace(_ file: AgentHistorySessionFile, command: String, directory: String,
                       container: ModelContainer, relay: HostKeyChallengeRelay) {
        restoredSelection = nil
        let factory = runTerminalFactory
        let host = self.host
        guard let run = runs.resume(sessionPath: file.path, sessionID: file.sessionID, tool: file.tool,
                                    directory: directory, make: { factory(host) }) else { return }
        launch(run, command: command, container: container, relay: relay)
        pollNewSessionsIfNeeded()
    }

    /// 「＋」新会话：在这个标签页里起一个终端跑它。还没有记录，列表最顶上先放一行「新会话」占位。
    /// `presetSessionID`：命令里已经定好的会话 ID（`AgentHistoryModel.newSessionLaunch`），认记录时按它认。
    func startNewInPlace(tool: AgentHistoryTool, command: String, directory: String, presetSessionID: String? = nil,
                         container: ModelContainer, relay: HostKeyChallengeRelay) {
        restoredSelection = nil
        let run = runs.startNew(tool: tool, directory: directory, knownPaths: knownSessionPaths,
                                presetSessionID: presetSessionID, terminal: runTerminalFactory(host))
        launch(run, command: command, container: container, relay: relay)
        pollNewSessionsIfNeeded()
    }

    private func launch(_ run: CodeRunBoard<TermTab>.Run, command: String,
                        container: ModelContainer, relay: HostKeyChallengeRelay) {
        runContainer = container
        runRelay = relay
        let term = run.terminal
        term.controller.start(profile: host, container: container, relay: relay)
        let cover = MConnectRequest(host: host, kind: .terminal, origin: .hosts)
        cover.terminal = term.controller
        runCovers[run.id] = cover
        runStartCommands[run.id] = command
        // 程序退出 shell 跟着结束（见类型注释）。
        runCommands[run.id] = command + "; exit"
        type(run.id)
        watch(run.id)
    }

    /// 连上、行编辑器起来之后打命令。重试时先作废上一次在等的，免得连上之后打两遍。
    private func type(_ id: UUID) {
        runTyping[id]?.cancel()
        guard let term = runs.run(id: id)?.terminal, let command = runCommands[id] else { return }
        let controller = term.controller
        let terminal = controller.terminal
        runTyping[id] = Task { [weak controller] in
            await TerminalCommandTyping.type(
                command, shadow: terminal.shadow,
                generation: { terminal.outputPump.generation },
                isConnected: { [weak controller] in controller?.state == .connected },
                send: { [weak controller] line in
                    guard !Task.isCancelled else { return }
                    controller?.sendText(line)
                })
        }
    }

    // MARK: 连接中页

    /// 连上了（成功态演完）：撤下连接中页，露出终端。
    func finishCover(_ id: UUID) {
        runCovers[id] = nil
    }

    /// 连接中页（或终端的失败页）上的「重试」：同一个终端重连，重新打命令。
    func retryRun(_ id: UUID) {
        guard let term = runs.run(id: id)?.terminal else { return }
        if let cover = runCovers[id] {
            cover.restart()
        } else {
            term.controller.restart()
        }
        type(id)
    }

    // MARK: 看哪个

    /// 列表里点了一份记录：它在跑就看它的 run（停在它上次看的那一面），否则看它的记录。
    func select(_ file: AgentHistorySessionFile) {
        guard let history = connection.history else { return }
        selectedConsoleID = nil
        restoredSelection = nil
        runs.focus(runs.run(forSession: file.path)?.id)
        history.select(file)
    }

    /// 点了列表最顶上那一行（列表里没有它的记录）：看它的终端。对上了记录的，记录那边也选上（「记录」切换要用）。
    func focusRun(_ id: UUID) {
        guard let run = runs.run(id: id), let history = connection.history else { return }
        selectedConsoleID = nil
        restoredSelection = nil
        runs.focus(id)
        runs.setShowsTerminal(id, true)
        if let file = history.file(at: run.sessionPath) {
            history.select(file)
        } else {
            history.select(nil)
        }
    }

    /// 窄屏左上角返回列表。
    func backToList() {
        selectedConsoleID = nil
        restoredSelection = nil
        runs.focus(nil)
        connection.history?.select(nil)
    }

    /// 「终端 / 记录」切换。看不了记录的（`canShowRecord`）不切到记录：选不中记录，切过去详情露出的是别的。
    /// `CodeRunBoard.setShowsTerminal` 只拦没对上记录的，列表列没列到它只有这一层知道。
    func setShowsTerminal(_ id: UUID, _ shows: Bool) {
        let file = shows ? nil : connection.history?.file(at: runs.run(id: id)?.sessionPath)
        guard shows || file != nil else { return }
        restoredSelection = nil
        selectedConsoleID = nil
        runs.focus(id)
        runs.setShowsTerminal(id, shows)
        if let file { connection.history?.select(file) }
    }

    /// 这个跑着的会话现在能不能切到看记录（「更多」里出不出「查看记录」）：对上了记录、列表里列到了它。
    /// 规则同 Mac 的 `CodeTabModel.canShowRecord`（都按 `AgentHistoryModel.file(at:)`）。
    func canShowRecord(_ run: CodeRunBoard<TermTab>.Run) -> Bool {
        connection.history?.file(at: run.sessionPath) != nil
    }

    // MARK: 程序退出

    /// 盯着 run 的连接：曾经连上过、后来收尾了（shell 退出），就是程序退出了。
    private func watch(_ id: UUID) {
        guard let run = runs.run(id: id) else { return }
        let controller = run.terminal.controller
        let state = withObservationTracking { controller.state } onChange: { [weak self] in
            Task { @MainActor in self?.watch(id) }
        }
        if state == .disconnected, controller.hadConnected, run.isRunning { runEnded(id) }
    }

    /// 程序退出了（规则见 `CodeRunExitPolicy`）：有对话记录可看、跑得够久的拿掉、关掉终端，记录重新读到最新、详情回到它；
    /// 没有对话记录的（新会话没说话就退出）、很快就退出的留着最后的画面，标成已结束。没有记录的再去主机上看一眼
    ///（记录可能刚写出来），有对话了就照常收回记录。
    func runEnded(_ id: UUID) {
        guard let run = runs.run(id: id) else { return }
        let term = run.terminal
        runCovers[id] = nil
        // App 重新打开后接回、列表还没读出来就结束了的：要还原的选中改成它的记录（列表读出来之后选上）。
        if case .run(id, _)? = restoredSelection {
            restoredSelection = run.sessionID.map { .record(AgentHistoryPinKey(tool: run.tool, sessionID: $0)) }
        }
        switch runs.ended(id, hasListedRecord: hasListedRecord(run)) {
        case .removed(let path, let wasFocused):
            dispose(id, term)
            refreshAfterRun(path: path, wasFocused: wasFocused)
        case .kept:
            if !hasListedRecord(run) { Task { await settleEnded(id) } }
        case .unknown:
            break
        }
    }

    /// 它对上的记录列表里会列出来（有对话可看）。列表还没读到那份的信息时按有算（同列表：读到之前不知道）。
    private func hasListedRecord(_ run: CodeRunBoard<TermTab>.Run) -> Bool {
        guard let path = run.sessionPath else { return false }
        return connection.history?.metadata[path]?.isListed ?? true
    }

    /// 已结束、没有记录的：去主机上对一次记录，对上了、有对话就照常收回记录（同 Mac 的 `settleEnded`）。
    func settleEnded(_ id: UUID) async {
        await matchNewSessions(includingEnded: true)
        guard let history = connection.history, let run = runs.run(id: id), !run.isRunning,
              let path = run.sessionPath else { return }
        var listed = history.metadata[path]?.isListed == true
        if !listed, let file = history.file(at: path) ?? found(path) {
            listed = (try? await history.source.metadata(for: file))?.isListed ?? false
        }
        guard listed, runs.run(id: id) != nil else { return }
        endRun(id)
    }

    /// 列表里还没有、`matchNewSessions` 刚找到的那份记录。
    private func found(_ path: String) -> AgentHistorySessionFile? { matchedFiles[path] }

    /// 「会话已结束」上的「重新开始」：同一种工具、同一个目录再起一个（继续的会话再继续同一份），放在原来的位置，
    /// 已结束的那个终端关掉。起不了（这种工具在这里开不了）时什么都不做。
    func restartRun(_ id: UUID) {
        guard let old = runs.run(id: id), !old.isRunning, !old.isMirrored, let history = connection.history,
              let container = runContainer, let relay = runRelay else { return }
        let file = history.file(at: old.sessionPath)
        let resumes = file.map { history.metadata[$0.path]?.isListed ?? true } ?? false
        let command: String
        let directory: String
        var preset: String?
        // 起的时候定了会话 ID 的新会话：换一个新 ID 再起（原样再打一次会撞上用过的那个）。
        if !resumes, old.presetSessionID != nil, let fresh = history.newSessionLaunch(tool: old.tool, directory: old.directory) {
            (command, directory, preset) = (fresh.command, old.directory, fresh.sessionID)
        } else if let stored = runStartCommands[id] {
            command = stored
            directory = old.directory
        } else if resumes, let file, let plan = history.resumeCommand(for: file) {
            (command, directory) = (plan.command, plan.directory)
        } else if let made = history.newSessionCommand(tool: old.tool, directory: old.directory) {
            (command, directory) = (made, old.directory)
        } else {
            return
        }
        let run = runs.makeRun(tool: old.tool, directory: directory, sessionPath: resumes ? file?.path : nil,
                               sessionID: resumes ? file?.sessionID : nil, knownPaths: knownSessionPaths,
                               presetSessionID: preset, terminal: runTerminalFactory(host))
        guard let replaced = runs.replace(id, with: run) else { return }
        dispose(id, replaced)
        restoredSelection = nil
        launch(run, command: command, container: container, relay: relay)
        pollNewSessionsIfNeeded()
    }

    /// 结束一个 run：已退出的「回到记录」、用户「结束会话」、连接中页上的「返回」。还在跑的连接一并关掉。
    /// 镜像那台 Mac 的会话请 Mac 结束它（同手机上关远控标签时「同时关闭 Mac 上的终端」），这边等 Mac 推来新的 Code 标签页
    /// 再拿掉（`ClaudeHistoryTab+Mirror`）。
    func endRun(_ id: UUID) {
        if runs.run(id: id)?.isMirrored == true {
            endOnMac(id)
            return
        }
        guard let term = runs.run(id: id)?.terminal else { return }
        guard case .removed(let path, let wasFocused) = runs.remove(id) else { return }
        dispose(id, term)
        refreshAfterRun(path: path, wasFocused: wasFocused)
    }

    /// 把这个 run 的终端挪成工作区里的普通终端标签页（开在这个标签页旁边、到前台）。返回挪出去的终端。
    /// 命令后面的 `; exit` 还在：程序退出后那个标签页显示「已断开」。
    @discardableResult
    func moveRunToTab(_ id: UUID, in workspace: MobileWorkspace) -> TermTab? {
        // 镜像那台 Mac 的会话归 Mac 的 Code 标签页管，这边挪不走：请 Mac 挪（`moveMirroredRunToTab`）。
        guard let run = runs.run(id: id), !run.isMirrored, runCovers[id] == nil else { return nil }
        let term = run.terminal
        let pane = workspace.paneIndex(containing: self.id).map { workspace.panes[$0].id }
        runs.remove(id)
        runTyping[id] = nil
        runCommands[id] = nil
        runTitles[id] = nil
        workspace.open(.terminal(term), in: pane)
        return term
    }

    func dispose(_ id: UUID, _ term: TermTab) {
        runTyping.removeValue(forKey: id)?.cancel()
        runCommands[id] = nil
        runStartCommands[id] = nil
        runCovers[id] = nil
        runTitles[id] = nil
        term.controller.resignKeyboard()
        term.controller.close()
        term.agent.dispose()
        term.agentTasks.cancelAll()
    }

    /// run 拿掉之后：列表重新读（修改时间、大小、新会话的记录都变了）；看着它、或者记录那边正开着它的，重新从末尾读。
    private func refreshAfterRun(path: String?, wasFocused: Bool) {
        guard let history = connection.history else { return }
        let reopen = path.flatMap { path in wasFocused || history.selectedFile?.path == path ? path : nil }
        Task {
            // 安静地重列（同 Mac 的 Code 标签页）：列表照旧显示着、列完再换；一时列不出来（断线）也不换成失败页。
            await history.reload(showsLoading: false)
            guard let file = history.file(at: reopen) else { return }
            // 不用 `select(file)`：切回看过的会话会接着用留着的那份（`AgentHistoryModel.recentTranscripts`），这里要的是重读。
            history.select(nil)
            history.reopen(file)
        }
    }

    /// 标签页关了：全部结束。
    func closeAllRuns() {
        newSessionPoll?.cancel()
        newSessionPoll = nil
        for run in runs.runs { dispose(run.id, run.terminal) }
        _ = runs.removeAll()
    }

    /// 在这边起的会话的终端（镜像过来的不算：关掉标签页只断开它们，Mac 上照旧跑）。
    var localRunTerminals: [TermTab] { runs.runs.filter { !$0.isMirrored }.map(\.terminal) }

    /// 关标签页前问：里面在这边起的会话还有没有程序在跑。有一个在跑就按它问。
    func foregroundActivity() async -> TerminalActivity {
        for term in localRunTerminals {
            let activity = await term.controller.foregroundActivity()
            if activity != .idle { return activity }
        }
        return .idle
    }

    // MARK: App 重新打开后接回

    /// 记进归档的样子（`MobileTerminalTabArchive.codeTabs`）：哪台主机、「＋」的目录、要接回的会话（`included`：
    /// 还没断开、能接回的那些，键是 run 的 id）、详情看的是哪一个。配对的 Mac、主机已经删了的不记（nil）。
    func archiveRecord(including included: [CodeRunBoard<TermTab>.Run]) -> CodeTabRecord? {
        // 接管时为了镜像才开出来、没有在这边起的会话：不记（重新接管时再开出来）。
        guard remoteMac == nil, !host.isDeleted, host.modelContext != nil,
              !(opensForMirror && included.isEmpty) else { return nil }
        var record = CodeTabRecord(id: id, host: host.id, directory: directory)
        record.runs = included.map { run in
            CodeRunRecord(session: run.terminal.controller.hostSessionID, tool: run.tool, sessionID: run.sessionID,
                          directory: run.directory, startedAt: run.startedAt,
                          showsTranscript: run.showsTerminal ? nil : true,
                          presetSessionID: run.sessionID == nil ? run.presetSessionID : nil)
        }
        switch restoredSelection {
        case .run(let id, _):
            record.selectedRun = included.first { $0.id == id }?.terminal.controller.hostSessionID
        case .record(let key):
            record.selectedRecord = key.stored
        case nil:
            if let focused = runs.focused {
                record.selectedRun = included.first { $0.id == focused.id }?.terminal.controller.hostSessionID
            } else if let file = connection.history?.selectedFile {
                record.selectedRecord = AgentHistoryPinKey(file).stored
            }
        }
        return record
    }

    /// 把归档里的会话放回这个标签页：`terminals` 是带着原来会话 id 的终端（键是 `CodeRunRecord.session`），交给 `start`
    /// 去连（走普通终端标签页那条接回路径）。认不出工具的、没有终端的不放（外面照普通终端标签页开）。返回放进来的会话 id。
    ///
    /// 程序退出照旧靠命令后面接的 `; exit`（会话跟着结束，连接收尾 → `watch`）。但 App 不在时会话已经结束了的，
    /// 接回时主机上的保持进程会用同一个 id 新开一个 shell（`PersistentSSHConnection` 第一次接入带 `--create`），连接不会断，
    /// 所以连上之后再问一次前台进程（`checkRestored`）：停在提示符上 = 那个程序已经不在了，照程序退出处理、回到记录。
    /// 前台还有程序、判断不了（主机上没有 `ps`、超时）都当它还在跑：宁可留着让用户看见，也不能把还在跑的会话关掉。
    @discardableResult
    func restoreRuns(_ record: CodeTabRecord, terminals: [UUID: TermTab], start: (TermTab) -> Void) -> [UUID] {
        var adopted: [UUID] = []
        var focusID: UUID?
        var focusShowsTranscript = false
        for saved in record.runs {
            guard let tool = saved.agentTool, let term = terminals[saved.session],
                  runs.run(for: term) == nil else { continue }
            let run = runs.restore(tool: tool, directory: saved.directory, startedAt: saved.startedAt,
                                   sessionID: saved.sessionID, showsTerminal: saved.showsTranscript != true,
                                   presetSessionID: saved.sessionID == nil ? saved.presetSessionID : nil,
                                   terminal: term)
            start(term)
            watch(run.id)
            checkRestored(run.id)
            adopted.append(saved.session)
            if saved.session == record.selectedRun {
                focusID = run.id
                focusShowsTranscript = saved.showsTranscript == true
            }
        }
        if let focusID {
            // 先看它的终端（不等列表）；看的是记录的，列表读出来之后切过去。
            runs.focus(focusID)
            restoredSelection = .run(focusID, showsTranscript: focusShowsTranscript)
        } else if let stored = record.selectedRecord, let key = AgentHistoryPinKey(stored: stored) {
            restoredSelection = .record(key)
        } else if record.selectedRun != nil, let first = runs.runs.first {
            // 看着的那个会话没接回来：退到第一个跑着的。
            runs.focus(first.id)
            restoredSelection = .run(first.id, showsTranscript: false)
        }
        applyRestoredState()
        pollNewSessionsIfNeeded()
        return adopted
    }

    /// 列表读出来之后：接回的会话找回记录，再还原详情看的那一个。那份记录找不到就退到第一个跑着的会话，没有就回到列表。
    /// 列表还没读出来时什么都不做（`start` 读完之后再来）。
    func applyRestoredState() {
        guard let history = connection.history, history.phase == .ready || history.phase == .empty else { return }
        let byKey = AgentHistoryPinKey.firstFiles(in: history.files)
        runs.resolveRestored { tool, sessionID in byKey[AgentHistoryPinKey(tool: tool, sessionID: sessionID)]?.path }
        guard let wanted = restoredSelection else { return }
        restoredSelection = nil
        switch wanted {
        case .run(let id, let showsTranscript):
            guard let run = runs.run(id: id) else { return }
            if let file = history.file(at: run.sessionPath) {
                history.select(file)
                runs.setShowsTerminal(id, !showsTranscript)
            } else {
                // 记录没找到：只能看终端。
                runs.setShowsTerminal(id, true)
            }
        case .record(let key):
            if let file = byKey[key] {
                runs.focus(runs.run(forSession: file.path)?.id)
                history.select(file)
            } else if let first = runs.runs.first {
                focusRun(first.id)
            }
        }
    }

    /// 接回的会话连上之后问一次前台进程（规则见 `restoreRuns`）。一直没连上（`waitLimit` 内）就不再问，当它在跑。
    private func checkRestored(_ id: UUID, waitLimit: Duration = .seconds(120)) {
        guard let controller = runs.run(id: id)?.terminal.controller else { return }
        Task { [weak self, weak controller] in
            let deadline = ContinuousClock.now + waitLimit
            while ContinuousClock.now < deadline {
                guard let self, let controller, self.runs.run(id: id)?.isRunning == true else { return }
                switch controller.state {
                case .connected:
                    let activity = await controller.foregroundActivity()
                    if activity == .idle, self.runs.run(id: id)?.isRunning == true { self.runEnded(id) }
                    return
                case .disconnected:
                    return   // `watch` 管。
                default:
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
    }

    // MARK: 新会话对上记录

    /// 隔多久去主机上看一眼：新会话的记录有没有写出来，跑着的会话的记录（标题）有没有变。
    nonisolated static var newSessionPollInterval: Duration { .seconds(6) }

    /// 有会话在跑就隔一会儿去主机上看一眼：没对上记录的新会话去认记录；跑着的会话的记录重读（只重列它们所在的项目），
    /// 列表那一行与详情顶上的标题跟着 Claude Code 后来起的名字走（同 Mac 的 `CodeTabModel`）。都不跑了就停。
    func pollNewSessionsIfNeeded() {
        guard newSessionPoll == nil, runs.runningCount > 0 else { return }
        newSessionPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.newSessionPollInterval)
                guard let self, !Task.isCancelled, self.runs.runningCount > 0 else { break }
                if self.runs.hasUnmatchedNewSessions { await self.matchNewSessions() }
                await self.refreshRunRecords()
                self.followContinuations()
            }
            self?.newSessionPoll = nil
        }
    }

    /// 跑着的会话跟到「接着往下聊」的最新那份记录上（同 Mac 的 `CodeTabModel.followContinuations`）：
    /// 列表上「运行中」那一行、正看着的记录都跟过去。
    func followContinuations() {
        guard let history = connection.history else { return }
        let moved = runs.followContinuations { path in
            guard let old = history.file(at: path), let next = history.latestPart(of: old) else { return nil }
            return (next.path, next.sessionID)
        }
        for id in moved {
            guard let run = runs.run(id: id), let next = history.file(at: run.sessionPath) else { continue }
            if let selected = history.selectedFile, selected.path != next.path,
               history.latestPart(of: selected)?.path == next.path {
                history.select(next)
            }
        }
    }

    /// 跑着的会话的记录重读一遍（只重列它们所在的项目，见 `AgentHistoryModel.refreshProjects`）。
    func refreshRunRecords() async {
        guard let history = connection.history else { return }
        await history.refreshProjects(containing: Set(runs.runs.filter(\.isRunning).compactMap(\.sessionPath)))
    }

    /// 起新会话时列表里已经有的记录（认记录时不要它们，见 `CodeRunBoard.Run.knownPaths`）。
    var knownSessionPaths: Set<String> { Set(connection.history?.files.map(\.path) ?? []) }

    /// 去主机上看新会话的记录写出来没有：
    /// 1. 刷新主机 live 进程表（若允许跑命令），支持活进程认领与 `/clear` 自愈；
    /// 2. 经 `AgentHistoryModel.refreshProjects(forDirectories:tools:)` 按等待目录定向列项目（不再截断为最近 4 个项目），
    ///    连同已有列表记录汇总成候选集，交给 `CodeRunBoard.reconcile(_:live:)`；
    /// 3. 认领成功后立即读标题并 `history.upsertSession(...)` 写回模型，让占位行无缝合入侧栏分组与记录视图。
    func matchNewSessions(includingEnded: Bool = false) async {
        guard let history = connection.history else { return }
        let waiting = runs.runs.filter { $0.isNewSession && !$0.isMirrored && ($0.isRunning || includingEnded) }
        guard let earliest = waiting.map(\.startedAt).min() else { return }
        if history.allowsSearch {
            _ = await history.refreshLiveSessions()
        }
        let targetDirs = Set(waiting.map(\.directory))
        let targetTools = Set(waiting.map(\.tool))
        let presetKeys = Set(waiting.compactMap { run in
            run.presetSessionID.map { AgentLiveSession.Key(tool: run.tool, sessionID: $0.lowercased()) }
        })
        let liveKeys = Set(history.liveSessions.map(\.key))
        let fresh = await history.refreshProjects(forDirectories: targetDirs, tools: targetTools)

        let since = earliest.addingTimeInterval(-CodeRunBoard<TermTab>.matchSlack)
        var byPath: [String: AgentHistorySessionFile] = [:]
        for file in fresh + history.files where targetTools.contains(file.tool) {
            if byPath[file.path] == nil { byPath[file.path] = file }
        }

        var candidates: [CodeRunBoard<TermTab>.Candidate] = []
        var found: [String: (file: AgentHistorySessionFile, source: any AgentHistorySource, metadata: AgentHistorySessionMetadata?)] = [:]
        for file in byPath.values {
            let key = AgentLiveSession.Key(tool: file.tool, sessionID: file.sessionID.lowercased())
            let isPresetOrLive = presetKeys.contains(key) || liveKeys.contains(key)
            guard isPresetOrLive || file.modifiedAt >= since else { continue }
            guard let source = history.source(for: file.tool) else { continue }
            var info = history.metadata[file.path]
            var directory = file.project.directory ?? info?.resumeDirectory ?? info?.lastDirectory
            if directory == nil, !isPresetOrLive {
                info = try? await source.metadata(for: file)
                directory = info?.resumeDirectory ?? info?.lastDirectory
            }
            candidates.append(.init(path: file.path, sessionID: file.sessionID, tool: file.tool, directory: directory,
                                    modifiedAt: file.modifiedAt))
            found[file.path] = (file, source, info)
            matchedFiles[file.path] = file
        }
        for id in runs.reconcile(candidates, live: history.liveSessions) {
            guard let path = runs.run(id: id)?.sessionPath, let hit = found[path] else { continue }
            let info: AgentHistorySessionMetadata?
            if let existing = hit.metadata {
                info = existing
            } else {
                info = try? await hit.source.metadata(for: hit.file)
            }
            if let title = info?.title { runTitles[id] = title }
            history.upsertSession(hit.file, metadata: info)
        }
    }
}
