import Foundation
import Observation

/// 一个 bot 的聊天和它在 `agentd` 里的会话之间的那一层：把排着的话一句一句交过去，把会话说的、问的、要批准的放进聊天。
///
/// 只看「现在是什么样」，不看「发生了什么」：会话的样子一变就整个对一遍（`sync`），放过的按编号跳过。断线重连、App 重启、
/// `agentd` 重启之后走的是同一条路。
@MainActor
@Observable
final class BotDriver {
    /// 过程里留最近几轮。
    private static let keptTurns = 40

    let id: UUID
    let hub: ConsoleChatHub
    @ObservationIgnored private let store: BotStore
    @ObservationIgnored private let environment: BotRuntime.Environment
    @ObservationIgnored private var host: AgentdHost { environment.host }

    /// 正接着的会话。还没说过话的 bot 没有。
    private(set) var session: AgentdSession?
    private var isActive = false
    private var isStarting = false
    private var isOccupied = false
    private var failure: String?
    @ObservationIgnored private var isDelivering = false
    @ObservationIgnored private var isOpening = false
    /// 旧控制台原来的审批方式，和现在的不一样；一样、还不知道为 nil。画廊里直接给。
    var originalApproval: AgentdApprovalMode?
    /// 正在办的工具调用。
    @ObservationIgnored private var answering: Set<String> = []
    @ObservationIgnored private var observation = 0
    @ObservationIgnored private var occupiedCheck: Task<Void, Never>?

    init(id: UUID, hub: ConsoleChatHub, store: BotStore, environment: BotRuntime.Environment) {
        self.id = id
        self.hub = hub
        self.store = store
        self.environment = environment
        hub.onEvents = { [weak self] in self?.pump() }
        hub.steerTurn = { [weak self] event in try await self?.steer(event) }
        hub.interruptTurn = { [weak self] in self?.interrupt() ?? false }
    }

    var state: BotRuntime.State {
        if store.profile(id)?.isStopped ?? true { return .stopped }
        if let failure { return .failed(failure) }
        if isOccupied { return .occupied }
        if case .ended(let reason?)? = session?.phase { return .failed(reason) }
        return isStarting || !isActive ? .starting : .running
    }

    var isWorking: Bool { session?.isBusy ?? false }
    /// 派出的任务。
    var tasks: [AgentdSession] {
        if let session { return session.tasks }
        // 会话还没接上（`agentd` 重启过、还没说话）：按会话 ID 认。
        guard let profile = store.profile(id), let sessionID = profile.sessionID else { return [] }
        return host.sessions.filter { $0.task?.wasDispatched(by: sessionID, tool: profile.tool) == true }
    }

    // MARK: 起停

    /// 连上 `agentd`，把还在那边的会话接回来。
    func activate() {
        guard let profile = store.profile(id), !profile.isStopped, !isStarting else { return }
        failure = nil
        guard environment.isOwner() else {
            failure = String(localized: "另一个打开着的 uTerm 正在运行这个 bot。退出那一个，这里会自动接上。", comment: "Bot 的状态：同时开着两个 uTerm")
            return
        }
        guard environment.isAvailable() else {
            failure = String(localized: "这个版本没有带上执行程序，bot 不能运行", comment: "Bot 的状态：构建时没有放进 agentd")
            return
        }
        isStarting = true
        Task {
            do {
                try await host.connected().requireHostTools(for: profile.tool)
                isActive = true
            } catch {
                failure = AgentSessionText.message(for: error)
            }
            isStarting = false
            adopt()
            sync()
            await checkOccupied()
            await settleApproval()
            keepReady()
            pump()
        }
    }

    func deactivate() {
        isActive = false
        occupiedCheck?.cancel()
        isOccupied = false
        failure = nil
        if let session { host.close(session) }
        session = nil
        sync()
    }

    /// 放掉现在的会话；下一句话按 `BotProfile` 里存的重新开。
    func reset() {
        if let session { host.close(session) }
        session = nil
        failure = nil
        isOccupied = false
        occupiedCheck?.cancel()
        hub.retireApprovals(except: [])
        sync()
        pump()
    }

    /// App 重启过：那边的会话按名字认回来。
    private func adopt() {
        guard session == nil, isActive else { return }
        let mine = host.sessions.filter { $0.botID == id && !$0.isEnded }
        session = mine.last
        for stray in mine.dropLast() { host.close(stray) }
        guard let session, let profile = store.profile(id) else { return }
        session.configure(BotTools.session(for: profile))
        let runsAlone = profile.canRunAlone && profile.runsAlone == true
        if let auto = session.auto, auto.isEnabled != runsAlone { setRunsAlone(runsAlone) }
    }

    // MARK: 自动运行

    /// 开了，而且正在运行的 `agentd` 办得到（App 更新之后，旧的一份可能还没退）。
    var runsAlone: Bool {
        guard let profile = store.profile(id) else { return false }
        return profile.canRunAlone && profile.runsAlone == true && host.capabilities.contains(AgentdWire.autoRunCapability)
    }

    /// 开了自动运行的会话要在 `agentd` 里：定好的时间到了，它才能自己开始。不说话，不花额度。
    /// `start`：用户要它现在就开工。
    private func keepReady(start: Bool = false) {
        guard isActive, !isOccupied, !isDelivering, !isOpening, failure == nil, let profile = store.profile(id), profile.canRunAlone, profile.runsAlone == true,
              profile.sessionID != nil, session?.remoteID == nil, session?.isEnded != true,
              host.capabilities.contains(AgentdWire.autoRunCapability) else { return }
        isOpening = true
        Task {
            defer { isOpening = false }
            guard await !checkOccupied(), isActive, let current = ready(profile) else { return }
            // 没接上就算了：下一句话会再试，那时候说原因。
            try? await current.open()
            if start { try? await current.setRunsAlone(true, start: true) }
            sync()
        }
    }

    /// 接着用的那个会话；还没有就建一个，说话时才真的开。
    private func ready(_ profile: BotProfile) -> AgentdSession? {
        if let session { return session }
        let made = host.makeSession(tool: profile.tool, directory: profile.directory, title: profile.name,
                                    resuming: profile.sessionID, bot: BotTools.session(for: profile))
        made.options = options(of: profile)
        if let sessionID = profile.sessionID {
            _ = host.writers.claim(.init(tool: profile.tool, sessionID: sessionID.lowercased()), for: made.id)
        }
        session = made
        observe()
        return made
    }

    private func options(of profile: BotProfile) -> AgentdTurnOptions {
        AgentdTurnOptions(model: profile.model, effort: profile.effort, approvalMode: profile.approvalMode)
    }

    /// 用户开、关了自动运行，或者到了上限之后让它接着。
    func setRunsAlone(_ isOn: Bool, start: Bool = false) {
        guard let session, session.remoteID != nil, let profile = store.profile(id) else { return keepReady(start: start) }
        session.options = options(of: profile)
        Task {
            do { try await session.setRunsAlone(isOn, start: start) } catch { failure = AgentSessionText.message(for: error) }
            keepReady()
        }
    }

    // MARK: 审批方式

    /// 旧控制台没有指定审批方式，用的是 Claude Code 自己的：照用户的设置，没设过照它的缺省。刚迁来的照着来；更早迁来、已经写成
    /// 「每次询问」的不替用户改，只在顶上问一次（`originalApproval`）。
    private func settleApproval() async {
        guard let profile = store.profile(id), profile.approvalSource != .settled, profile.tool == .claude else { return }
        guard profile.approvalMode == .ask else { return store.update(id) { $0.approvalSource = .settled } }
        guard let original = await host.approvalDefault(for: .claude, in: profile.directory) else { return }
        // 「完全访问」总要用户自己点。
        if original == .ask {
            store.update(id) { $0.approvalSource = .settled }
        } else if profile.approvalSource == .console, original != .fullAccess {
            store.update(id) { ($0.approvalMode, $0.approvalSource) = (original, .settled) }
        } else {
            originalApproval = original
        }
    }

    /// 模型、推理强度、审批方式，和「编辑 bot…」里是同一份。
    var options: AgentdTurnOptions { store.profile(id).map(options(of:)) ?? .init() }

    var modelPlace: AgentModelPlace {
        let profile = store.profile(id)
        return AgentModelPlace(tool: profile?.tool ?? .claude, directory: profile?.directory ?? "", inUse: session?.modelPlace.inUse)
    }

    /// 在输入框里换了。从下一轮起生效，包括它自己开始的。
    func choose(_ options: AgentdTurnOptions) {
        store.update(id) { ($0.model, $0.effort, $0.approvalMode) = (options.model, options.effort, options.approvalMode) }
        optionsChanged()
    }

    /// 用户点过审批方式（点现在这一种 = 保持）：迁移的那句不再提。
    func settledApproval() {
        store.update(id) { $0.approvalSource = .settled }
        originalApproval = nil
    }

    /// 用户说话时会带上；它自己开始的几轮要现在告诉那边。
    func optionsChanged() {
        if let profile = store.profile(id), profile.canRunAlone, profile.runsAlone == true { setRunsAlone(true) }
    }

    // MARK: 占着

    /// 会话正开在别处（旧控制台还在跑、用户在终端里续接了它）：两边一起写会把记录写岔，等它结束。
    @discardableResult
    private func checkOccupied() async -> Bool {
        guard isActive, let profile = store.profile(id), let sessionID = profile.sessionID, session?.remoteID == nil else {
            isOccupied = false
            return false
        }
        let key = AgentSessionWriters.Key(tool: profile.tool, sessionID: sessionID.lowercased())
        let holder = host.writers.chat(holding: key)
        var isBusy = host.writers.isTerminalWriting(key) || holder != nil && holder != session?.id
        if !isBusy, case .open = await environment.use(.init(tool: profile.tool, sessionID: sessionID)) { isBusy = true }
        guard isActive else { return true }
        isOccupied = isBusy
        occupiedCheck?.cancel()
        if isBusy {
            occupiedCheck = Task { [weak self, interval = environment.occupiedPoll] in
                guard (try? await Task.sleep(for: interval)) != nil else { return }
                await self?.checkOccupied()
                self?.pump()
            }
        }
        sync()
        return isBusy
    }

    /// 用户结束了旧控制台：马上再看一次。
    func recheck() async {
        await checkOccupied()
        pump()
    }

    // MARK: 对一遍

    /// 会话的样子变了就再对一遍。
    private func observe() {
        observation += 1
        let current = observation
        withObservationTracking {
            guard let session else { return }
            _ = (session.phase, session.approvals, session.hostCalls, session.nativeSessionID, session.turns.count)
            _ = (session.turns.last?.transcript, session.turns.last?.isFinished, session.auto, session.remoteID)
            for task in session.tasks { _ = (task.approvals, task.task) }
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.observation == current else { return }
                self.sync()
                self.pump()
                self.keepReady()
            }
        }
    }

    private func sync() {
        defer { observe() }
        let isConnected = isActive && !isOccupied && failure == nil && !(session?.isEnded ?? false)
        if hub.isConnected != isConnected { hub.isConnected = isConnected }
        if hub.isWorking != isWorking { hub.isWorking = isWorking }
        guard let session else { return }
        if isConnected, let date = host.lastUnexpectedExit {
            hub.note(BotCopy.daemonExited(date), key: "daemon-exit-\(Int(date.timeIntervalSince1970))")
        }
        if let native = session.nativeSessionID {
            store.update(id) { $0.sessionID = native }
            hub.opened(session: native)
        }
        for turn in session.turns { publish(turn) }
        for date in session.auto?.missed ?? [] {
            hub.note(BotCopy.missedRun(date), key: "missed-\(Int(date.timeIntervalSince1970))")
        }
        session.trimTurns(keeping: Self.keptTurns)
        guard !session.isEnded else { return }
        syncApprovals(session)
        for call in session.hostCalls { answer(call, in: session) }
        for case let task? in session.tasks.map(\.task) { publish(task) }
    }

    /// 会话说的话：写完一段放一段（后面有了别的就算写完）。工具调用在「过程」里看，不进聊天。
    private func publish(_ turn: AgentdSession.Turn) {
        guard let turnID = turn.remoteID else { return }
        if let origin = turn.origin { hub.note(AgentSessionText.notice(origin), key: turnID + ".report") }
        let items = turn.transcript.items
        for (index, item) in items.enumerated() {
            guard case .assistantText(let text) = item.kind, turn.isFinished || index < items.count - 1 else { continue }
            _ = try? hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: text), key: item.id)
        }
        if turn.isFinished, let note = turn.note, note.isError { hub.note(note.text, key: turnID + ".error") }
    }

    private func publish(_ task: AgentdTask) {
        let model = [task.tool.displayName, task.model.map { host.modelName($0, of: task.tool) }].compactMap { $0 }.joined(separator: " · ")
        hub.note(String(localized: "派出任务「\(task.title)」：\(model)", comment: "Bot 聊天里的系统提示；参数是任务标题、用的工具与模型"),
                 key: "task-\(task.id)")
        guard task.status.isFinished else { return }
        hub.note(String(localized: "任务「\(task.title)」\(AgentSessionText.status(task.status))",
                        comment: "Bot 聊天里的系统提示；参数是任务标题、状态（已完成、失败、已取消、已中断）"),
                 key: "task-\(task.id)-\(task.status.rawValue)")
    }

    private func syncApprovals(_ session: AgentdSession) {
        var waiting: Set<String> = []
        for owner in [session] + session.tasks {
            for approval in owner.approvals {
                if isReadingAttachment(approval) {
                    owner.answer(approval.id, allow: true)
                    continue
                }
                waiting.insert(approval.id)
                let title = owner.task.map { String(localized: "任务「\($0.title)」", comment: "Bot 聊天：这个审批、提问是派出的哪个任务的") }
                switch approval.kind {
                case .question(let questions):
                    let fallback = String(localized: "\(owner.tool.agentName) 有问题要问", comment: "Code 会话：等用户回答；参数是 Claude Code / Codex")
                    hub.postQuestion(ConsoleQuestionCard.make(approvalID: approval.id, title: title ?? fallback, questions: questions))
                default:
                    let name = approval.kind == .plan
                        ? String(localized: "执行计划", comment: "Bot 聊天：审批卡上的操作名，会话写好了计划等批准")
                        : approval.toolName == AgentdApproval.outsideDirectoryTool || approval.toolName.isEmpty
                            ? String(localized: "派出任务", comment: "Bot 聊天：审批卡上的操作名，任务要在别的目录工作")
                            : approval.toolName.hasPrefix("mcp__") ? AgentSessionText.toolName(of: approval) : approval.toolName
                    let reason = [title, approval.reason].compactMap { $0 }.joined(separator: " · ")
                    hub.postPermission(ConsolePermissionRequest(requestID: approval.id, toolName: name, description: reason,
                                                                inputPreview: owner.detail(of: approval),
                                                                sessionScope: AgentSessionText.sessionScope(of: approval, owner: owner),
                                                                takesFeedback: AgentSessionText.takesFeedback(approval, tool: owner.tool) ? true : nil))
                }
            }
        }
        hub.retireApprovals(except: waiting)
    }

    /// 用户自己发的附件，会话去读它：不用再问一遍。
    private func isReadingAttachment(_ approval: AgentdApproval) -> Bool {
        guard approval.kind == .tool, approval.toolName == "Read" else { return false }
        let inbox = environment.attachments(id).standardizedFileURL.path + "/"
        let path = URL(fileURLWithPath: approval.detail).standardizedFileURL.path
        return approval.detail.hasPrefix("/") && path.hasPrefix(inbox)
    }

    // MARK: 工具

    private func answer(_ call: AgentdHostCall, in session: AgentdSession) {
        guard answering.insert(call.id).inserted else { return }
        Task {
            var content = "done", isError = false
            // 放过了、但答复没送到（中间断开过）：不放第二次。
            if !hub.isPosted(call.id) {
                do { try await perform(call) } catch {
                    content = "error: " + error.localizedDescription
                    isError = true
                }
            }
            await session.respond(to: call, content, isError: isError)
            answering.remove(call.id)
        }
    }

    private func perform(_ call: AgentdHostCall) async throws {
        switch try BotTools.parse(call) {
        case .message(let kind, let text, let paths):
            var files: [(name: String, mime: String?, data: Data)] = []
            for path in paths {
                files.append(((path as NSString).lastPathComponent, nil, try await environment.readFile(path)))
            }
            try hub.post(ConsolePost(kind: kind, text: text), files: files, key: call.id)
        case .plan(let card, let text):
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, text: text, plan: card), key: call.id)
        case .update(let update):
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: update), key: call.id)
        }
    }

    // MARK: 交过去

    /// 有能交的就交。答复审批随时交，话要等会话空下来。
    private func pump() {
        guard isActive else { return }
        if let session, !session.isEnded { answerApprovals(session) }
        guard !hub.pendingEvents.isEmpty else { return }
        guard !isDelivering, failure == nil, !isOccupied, !isWorking, session?.isEnded != true else {
            return hub.markQueued()
        }
        let batch = BotPrompt.nextBatch(hub.pendingEvents)
        // 正在插进上一轮的那条：等它有结果。
        guard !batch.contains(where: { hub.inFlight.contains($0.messageID ?? "") }) else { return }
        isDelivering = true
        hub.hold(batch)
        Task {
            await deliver(batch)
            isDelivering = false
            sync()
            // 没交成的等重新连上、或者用户再点一次，不在这里反复试。
            if failure == nil { pump() }
        }
    }

    private func answerApprovals(_ session: AgentdSession) {
        let owners = [session] + session.tasks
        for event in hub.pendingEvents where event.kind == ConsoleWire.EventKind.permissionVerdict {
            if let id = event.requestID, let owner = owners.first(where: { $0.approvals.contains { $0.id == id } }) {
                switch event.behavior {
                case "allow": owner.answer(id, .allow)
                case "allow_session": owner.answer(id, .allowForSession)
                default: owner.answer(id, .deny(feedback: event.text))
                }
            }
            // 不在等着的：已经失效了。
            hub.complete([event])
        }
        for owner in owners {
            for approval in owner.approvals {
                guard case .question(let questions) = approval.kind,
                      let states = hub.questionStates(ConsoleQuestionCard.planID(for: approval.id)) else { continue }
                owner.answer(approval.id, answers: ConsoleQuestionCard.answers(to: questions, states: states))
            }
        }
    }

    private func deliver(_ batch: [ConsoleEvent]) async {
        guard let profile = store.profile(id) else { return }
        var known: Set<String> = []
        do {
            guard let prompt = try prompt(for: batch, profile: profile) else { return hub.complete(batch) }
            let session: AgentdSession
            if let current = self.session {
                session = current
                // `agentd` 重启过：这次要按会话 ID 续接，先看有没有别处开着。
                if current.remoteID == nil, await checkOccupied() { return hub.release(batch) }
            } else {
                if await checkOccupied() { return hub.release(batch) }
                guard let made = ready(profile) else { return hub.release(batch) }
                session = made
            }
            guard isActive, self.session === session else { return hub.release(batch) }
            known = Set(session.turns.compactMap(\.remoteID))
            session.options = options(of: profile)
            try await session.submit(prompt)
            delivered(batch)
        } catch {
            if let session, session.remoteID != nil {
                // 断开了，不知道收没收下：等连上再对。
                if session.isEnded { return await settle(batch, known: known) }
                // 正好有任务的结果送回来、先开了一轮：照旧排着。
                if session.isBusy { return hub.release(batch) }
            } else if let session {
                // 没开成：下次从头来。
                host.close(session)
                self.session = nil
            }
            hub.release(batch)
            failure = AgentSessionText.message(for: error)
        }
    }

    private func prompt(for batch: [ConsoleEvent], profile: BotProfile) throws -> String? {
        guard var text = BotPrompt.text(for: batch, files: try copyAttachments(of: batch)) else { return nil }
        if let context = BotPrompt.cardContext(for: batch, in: hub.items, joinedAt: profile.joinedAt) { text += "\n\n" + context }
        // 排着的都是换工具之后要说的，不算之前的聊天。
        let waiting = Set(hub.pendingEvents.compactMap(\.messageID))
        guard let carry = profile.carry, let earlier = BotPrompt.carried(hub.items, carry: carry, excluding: waiting) else { return text }
        return earlier.text + "\n\n" + text
    }

    private func delivered(_ batch: [ConsoleEvent]) {
        store.update(id) { $0.carry = nil }
        hub.complete(batch)
    }

    /// 断开的那一刻正在交的：连上以后那边有这一轮就是收下了，没有就重新交。
    private func settle(_ batch: [ConsoleEvent], known: Set<String>) async {
        defer { hub.release(batch) }
        guard let session, let profile = store.profile(id), let prompt = try? prompt(for: batch, profile: profile) else { return }
        do { _ = try await host.connected() } catch {
            failure = AgentSessionText.message(for: error)
            return
        }
        if session.turns.contains(where: { $0.prompt == prompt && $0.remoteID.map { !known.contains($0) } == true }) {
            delivered(batch)
        }
    }

    private func steer(_ event: ConsoleEvent) async throws {
        guard let session, session.phase == .running,
              let prompt = BotPrompt.text(for: [event], files: try copyAttachments(of: [event])) else {
            throw ConsoleQueuedMessageError.notRunning
        }
        try await session.steer(prompt)
    }

    private func interrupt() -> Bool {
        guard let session, session.phase == .running else { return false }
        session.cancel()
        return true
    }

    /// 聊天里的附件在容器里，会话读不到：拷到它读得到的地方，返回路径。
    private func copyAttachments(of events: [ConsoleEvent]) throws -> [String] {
        try events.flatMap { $0.attachments ?? [] }.map { info in
            let directory = environment.attachments(id)
            let target = directory.appending(path: info.id + "-" + ConsoleWire.safeName(info.name))
            guard !FileManager.default.fileExists(atPath: target.path) else { return target.path }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.copyItem(at: hub.attachmentData(info.id).url, to: target)
            return target.path
        }
    }
}
