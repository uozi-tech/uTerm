import Foundation
import Observation

/// 这台 Mac 上的 `agentd`：一个常驻进程、一条连接，里面是所有经它跑的会话和它们派出的任务。
///
/// App 里只有一份（`shared`），几个 Code 标签页看的是同一批会话。App 退出时会话照旧在 `agentd` 里跑，下次连上再接回来
/// （`reconcile`）。对话内容只在内存里，历史由编码工具自己写记录。
@MainActor
@Observable
final class AgentdHost {
    typealias Connect = @MainActor () async throws -> AgentdSocket

    /// 按出现的先后。派出的任务也在里面（`AgentdSession.task` 不为 nil）。
    private(set) var sessions: [AgentdSession] = []
    /// 连着的（断开了是最近连过的）那一份 `agentd` 有哪些后加的能力。
    private(set) var capabilities: Set<String> = []
    /// 此刻连着。界面要跟着变的用这个（`isConnected` 不通知）。
    private(set) var isLinked = false
    /// 连着的是旧的一份：有活没做完，等空下来再换成包里的。
    private(set) var isUpdateWaiting = false
    private(set) var models: [AgentHistoryTool: [AgentdModel]] = [:]
    /// 有会话写了新记录（知道了会话 ID、一轮结束）就加一：历史列表据此重列。
    private(set) var recordRevision = 0

    /// 知道了一个会话在编码工具里的 ID：记下来，历史列表照样列出它（`AgentChatLedger`）。在这里叫，不靠标签页开着。
    /// 派出的任务不算：它们在主会话下面。
    @ObservationIgnored var onNativeSession: @MainActor (String) -> Void = { _ in }
    /// 此刻等着用户处理的、刚做完的，远控的设备据此发通知（`RemoteChatAttention`）。
    private(set) var attentions: [RemoteChatAttention] = []
    /// 有了新的一件。第一次连上时已经在的不算，断开期间错过的算。
    @ObservationIgnored var onAttention: @MainActor (RemoteChatAttention, AgentdSession) -> Void = { _, _ in }
    @ObservationIgnored private var seenAttentions: Set<String> = []
    @ObservationIgnored private var hasConnected = false
    @ObservationIgnored private var isAdopting = false
    @ObservationIgnored let writers: AgentSessionWriters
    /// 结束了的子代理、后台命令记在哪；没有就只看 `agentd` 还留着的。
    @ObservationIgnored var runLedger: AgentRunLedger?
    @ObservationIgnored private let connect: Connect
    /// 断开后隔多久自己重连，一次比一次久；都不行就等用户点。
    @ObservationIgnored private let retryDelays: [Duration]
    @ObservationIgnored private var client: AgentdClient? { didSet { if isLinked != (client != nil) { isLinked = client != nil } } }
    @ObservationIgnored private var connecting: Task<AgentdClient, any Error>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var loadingModels: Set<AgentHistoryTool> = []
    @ObservationIgnored private var replacing: Task<Void, Never>?
    @ObservationIgnored var replaceDelay = Duration.seconds(3)

    /// 它自己没了是哪几次（崩溃、被别的程序结束）。只在本机查：远处的断开多半是网络。
    @ObservationIgnored private var unexpectedExits: [Date] = []
    /// 最近一次；接回来之后界面据此说一声。
    private(set) var lastUnexpectedExit: Date?
    @ObservationIgnored private let watchesExits: Bool
    /// 是我们请它退的。
    @ObservationIgnored private var expectsExit = false
    /// 十分钟里没了这么多次就不再自己接：多半一接上就又会没。
    static let exitLimit = 3

    /// 包里带着的那一份的版本：连上的更旧、又空闲时请它让位。nil = 不管。
    @ObservationIgnored private let bundledBuild: Int?

    init(writers: AgentSessionWriters, retryDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(10)], bundledBuild: Int? = nil,
         watchesExits: Bool = false, connect: @escaping Connect) {
        self.watchesExits = watchesExits
        self.writers = writers
        self.retryDelays = retryDelays
        self.bundledBuild = bundledBuild
        self.connect = connect
    }

    // MARK: 会话

    /// 这种工具的会话能不能由 `agentd` 跑。Antigravity 是后加的：旧的一份不认。
    func runs(_ tool: AgentHistoryTool) -> Bool {
        switch tool {
        case .claude, .codex: true
        case .antigravity: capabilities.contains(tool.rawValue)
        }
    }

    /// 正忙时说的话能不能排着。
    var canQueue: Bool { capabilities.contains(AgentdWire.queueCapability) }
    /// 能不能带附件；还没连上过不知道，先当能（发的时候会说）。
    var takesTurnOptions: Bool { capabilities.contains(AgentdWire.turnOptionsCapability) }
    var takesAttachments: Bool { capabilities.isEmpty || capabilities.contains(AgentdWire.attachmentsCapability) }

    func makeSession(tool: AgentHistoryTool, directory: String, title: String? = nil, resuming: String? = nil,
                     paging: (any AgentTranscriptPaging)? = nil, bot: AgentdBotSession? = nil) -> AgentdSession {
        let session = AgentdSession(host: self, tool: tool, directory: directory, title: title, resuming: resuming, paging: paging, bot: bot)
        sessions.append(session)
        return session
    }

    func session(_ id: UUID) -> AgentdSession? { sessions.first { $0.id == id } }

    /// 一个主会话派出的任务。`agentd` 重启过的按主会话自己的会话 ID 认。
    func tasks(of parent: AgentdSession) -> [AgentdSession] {
        sessions.filter { child in
            guard let task = child.task else { return false }
            if let remoteID = parent.remoteID, task.parentSessionID == remoteID { return true }
            return parent.nativeSessionID.map { task.wasDispatched(by: $0, tool: parent.tool) } ?? false
        }
    }

    /// 结束一个会话：停下正在跑的一轮，从 `agentd` 里放掉。它的记录留在历史里。任务没做完的是取消，做完了的是从列表里拿掉。
    func close(_ session: AgentdSession) {
        if let task = session.task, !task.status.isFinished { return session.cancel() }
        let isBusy = session.isBusy // 拿掉之后就看不出来了。
        remove(session)
        guard let remoteID = session.remoteID, let client else { return }
        Task {
            // 正在跑的先停下，`agentd` 收完尾才放得掉。
            if isBusy { _ = try? await client.request("turn.cancel", ["sessionId": remoteID, "clearQueue": true]) }
            for _ in 0..<50 {
                do {
                    try await client.request("session.close", ["sessionId": remoteID])
                    return
                } catch AgentdWire.Failure.rejected { try? await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
    }

    /// 重新看一遍有没有要用户注意的。
    func refreshAttention(notifies: Bool = true) {
        let current = sessions.flatMap { session in attentions(of: session).map { ($0, session) } }
        let list = current.map(\.0)
        if attentions != list { attentions = list }
        for (attention, session) in current where seenAttentions.insert(attention.item).inserted && notifies {
            onAttention(attention, session)
        }
    }

    /// bot 的在它自己的聊天里报；派出的任务要批准的算在主会话上，做完了由主会话接着说。
    private func attentions(of session: AgentdSession) -> [RemoteChatAttention] {
        guard session.botID == nil, let remoteID = session.remoteID else { return [] }
        if let task = session.task, sessions.contains(where: { $0.task == nil && $0.tasks.contains { $0.task?.id == task.id } }) { return [] }
        let name = session.title ?? session.tool.displayName
        let waiting = ([session] + session.tasks).flatMap { owner in owner.approvals.map { approval in
            let kind: RemoteChatAttention.Kind = switch approval.kind {
            case .question: .question
            case .plan: .plan
            case .tool, .permissions: .permission
            }
            let text = kind == .permission
                ? [AgentSessionText.toolName(of: approval), owner.detail(of: approval)].filter { !$0.isEmpty }.joined(separator: " · ")
                : approval.detail
            return RemoteChatAttention(session: remoteID, item: approval.id, kind: kind, name: name, agent: owner.tool.displayName, text: text)
        } }
        guard waiting.isEmpty else { return waiting }
        guard let turn = session.turns.last, let turnID = turn.remoteID, session.queued.isEmpty,
              let outcome = turn.outcome, outcome != .cancelled else { return [] }
        let reply = turn.transcript.items.last { if case .assistantText = $0.kind { true } else { false } }
        var text = turn.note?.text ?? ""
        if outcome == .completed, case .assistantText(let said)? = reply?.kind { text = said }
        return [RemoteChatAttention(session: remoteID, item: turnID, kind: outcome == .completed ? .finished : .failed, name: name,
                                    agent: session.tool.displayName, text: text)]
    }

    private func remove(_ session: AgentdSession) {
        sessions.removeAll { $0 === session }
        writers.release(chat: session.id)
        session.wasRemoved()
    }

    // MARK: 模型

    /// 读一种工具能用的模型。读过就不再读；读不到不报错，选择器里只有「跟随 CLI 设置」。
    func loadModels(for tool: AgentHistoryTool) async {
        guard models[tool] == nil, loadingModels.insert(tool).inserted else { return }
        defer { loadingModels.remove(tool) }
        guard let reply = try? await connected().request("models.list", ["provider": tool.rawValue]) else { return }
        models[tool] = reply.models
    }

    /// 问过的（`AgentModelQuery`）。在这台 `agentd` 所在的机器上问，SSH 主机、另一台 Mac 的是那边的。
    private(set) var modelAnswers: [AgentModelQuery: AgentModelAnswer] = [:]

    /// 问编码工具实际会用哪个模型，不调用模型。答案由 `agentd` 记着，设置文件变了它才再问，所以可以常问；
    /// 再问的时候留着上次的答案，界面不闪。`connects`：没连着也去连（用户点开了菜单）。
    func askModel(_ query: AgentModelQuery, connects: Bool = false) async {
        let known = modelAnswers[query]
        func settle(_ answer: AgentModelAnswer) { if modelAnswers[query] != answer { modelAnswers[query] = answer } }
        // 看一眼记录不该让 SSH 主机上多出东西来：只问连着的、正在连的。
        if client == nil, connecting == nil, !connects { return settle(.unavailable) }
        if known?.model == nil { settle(.loading) }
        do {
            let client = try await connected()
            guard client.capabilities.contains(AgentdWire.modelInUseCapability), query.directory.hasPrefix("/"),
                  let model = try await client.request("model.defaults", query.parameters).model else { return settle(.unavailable) }
            settle(.found(model))
        } catch {
            // 问不到了：设置可能已经变了，不拿旧的充数。
            settle(.unavailable)
        }
    }

    /// 连上、换了一份 `agentd` 就变：再问一遍。
    var canAskModel: Bool { capabilities.contains(AgentdWire.modelInUseCapability) && isLinked }

    func shownModel(_ options: AgentdTurnOptions, at place: AgentModelPlace) -> AgentModelShown {
        AgentModelShown(options, at: place, models: models[place.tool] ?? [], answers: modelAnswers)
    }

    func effectiveApproval(_ options: AgentdTurnOptions, at place: AgentModelPlace) -> AgentdApprovalMode? {
        place.effectiveApproval(options, answers: modelAnswers)
    }

    /// 界面上用得到的几个都问：现在选的、只选了模型的（强度那一项写明会用哪档）、什么都不选的。
    func askModel(_ options: AgentdTurnOptions, at place: AgentModelPlace, connects: Bool = false) async {
        var queries = [place.query(options)]
        for query in [place.query(AgentdTurnOptions(model: options.model)), place.following] where !queries.contains(query) { queries.append(query) }
        if let approval = place.approvalQuery(options) { queries.append(approval) }
        for query in queries { await askModel(query, connects: connects) }
    }

    func modelName(_ id: String, of tool: AgentHistoryTool) -> String { models[tool]?.model(id)?.name ?? id }

    // MARK: 审批方式的缺省

    @ObservationIgnored private var approvalDefaults: [String: (mode: AgentdApprovalMode, at: ContinuousClock.Instant)] = [:]

    /// 用户在终端里跑这个工具时，它默认用哪种审批方式：照用户自己的设置，没设过照工具自己的。说不出来为 nil。
    func approvalDefault(for tool: AgentHistoryTool, in directory: String) async -> AgentdApprovalMode? {
        let key = tool.rawValue + "\t" + directory
        if let known = approvalDefaults[key], known.at.duration(to: .now) < .seconds(300) { return known.mode }
        // 只问连着的、正在连的：看一眼记录、点开新会话不该让 SSH 主机上多出东西来。
        var current = client
        if current == nil, let connecting { current = try? await connecting.value }
        guard let client = current, client.capabilities.contains(AgentdWire.approvalDefaultsCapability),
              let mode = try? await client.request("approval.defaults", ["provider": tool.rawValue, "directory": directory]).approvalMode,
              tool.approvalModes.contains(mode) else { return nil }
        approvalDefaults[key] = (mode, .now)
        return mode
    }

    // MARK: 连接

    /// 连上（没连着的话），把 `agentd` 里已有的会话接回来。打开 Code 标签页时调。
    func start() async { _ = try? await connected() }

    /// 用户点了「重新连接」。
    func reconnect() async {
        retry?.cancel()
        unexpectedExits = []
        do { _ = try await connected() } catch { markDisconnected(error) }
    }

    func connected() async throws -> AgentdClient {
        if let client { return client }
        if let connecting { return try await connecting.value }
        let task = Task { try await open() }
        connecting = task
        defer { connecting = nil }
        return try await task.value
    }

    var isConnected: Bool { client != nil }

    /// 没人看着了：断开。会话留在那边跑，下次连上再接回来。
    func disconnect() {
        retry?.cancel()
        let client = client
        self.client = nil
        client?.close()
        for session in sessions { writers.release(chat: session.id) }
        sessions = []
    }

    /// 马上要停下它：断开，不再自己接回来。会话都算中断，下次说话时按会话 ID 续接；任务拿掉。
    func daemonWillStop() {
        retry?.cancel()
        replacing?.cancel()
        let client = client
        self.client = nil
        client?.close()
        isUpdateWaiting = false
        for session in sessions {
            if session.task != nil { remove(session) } else if session.remoteID != nil { session.wasForgotten() }
        }
    }

    /// 还没完的有几件：在跑、排着、有后台的活、等着定时的会话。主会话派出的任务算在它身上。
    var ongoing: Int {
        sessions.filter { session in
            let isUnfinished = session.isUnfinished() || session.auto?.isEnabled == true && session.auto?.nextRunAt != nil
            guard session.task == nil else { return isUnfinished && !sessions.contains { $0.task == nil && $0.tasks.contains { $0 === session } } }
            return isUnfinished || session.tasks.contains { $0.isUnfinished() }
        }.count
    }

    /// 停下后台程序会中断的，每件一句；在等的后台任务写它自己的名字。
    var interruptible: [String] {
        sessions.flatMap { session -> [String] in
            guard session.isUnfinished() else { return [] }
            let runs = session.chatRuns.filter { $0.status.isActive && $0.kind != .task }.map(\.name)
            // 派出的任务自己在列表里；主会话在跑、排着话时才写它。
            let isWorking = session.isBusy || !session.queued.isEmpty || session.task != nil
            return (isWorking || runs.isEmpty ? [session.task?.title ?? session.title ?? session.tool.displayName] : []) + runs
        }
    }

    private func open() async throws -> AgentdClient {
        var client = AgentdClient(socket: try await connect())
        try await client.waitUntilReady()
        // App 更新过、旧的一份还驻留着。它自己也会查，但早先的几版查得不全：先看一遍，有没做完的、问不到的都先用着，空下来再说。
        if let bundledBuild, client.build < bundledBuild, client.capabilities.contains(AgentdWire.retireCapability),
           let sessions = try? await client.request("session.list").sessions, !sessions.contains(where: { $0.isUnfinished() }),
           (try? await client.request("daemon.retire")) != nil {
            client.close()
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(100))
                // 旧的还没退干净时连不上，再等等。
                guard let socket = try? await connect() else { continue }
                client = AgentdClient(socket: socket)
                if (try? await client.waitUntilReady()) != nil, client.build >= bundledBuild { break }
                client.close()
            }
        }
        return try await adopt(client)
    }

    /// 刚连上时旧的一份还在忙，就先用着；空下来了请它让位，换成包里的。没连着的那一会儿由 `retryLater` 接回来。
    private func replaceOldOne() {
        guard let bundledBuild, let client, client.build < bundledBuild, client.capabilities.contains(AgentdWire.retireCapability),
              replacing == nil, !sessions.contains(where: { $0.isUnfinished() }) else { return }
        replacing = Task {
            defer { replacing = nil }
            // 一轮刚完，下一句可能正要交过去。还有活在跑的它自己会拒绝。
            try? await Task.sleep(for: replaceDelay)
            guard self.client === client, !sessions.contains(where: { $0.isUnfinished() }), (try? await client.request("daemon.retire")) != nil else { return }
            expectsExit = true
            client.close()
        }
    }

    private func adopt(_ client: AgentdClient) async throws -> AgentdClient {
        // 列表的答复之后，事件一条不漏地接着来；接回来之前到的先攒着。
        var early: [AgentdWire.Message]? = []
        client.onMessage = { [weak self] message in
            if early != nil { early?.append(message) } else { self?.receive(message) }
        }
        client.onEnd = { [weak self, weak client] failure in
            guard let self, let client, self.client === client else { return }
            self.client = nil
            let isExpected = self.expectsExit
            self.expectsExit = false
            if self.watchesExits, !isExpected {
                let now = Date()
                self.lastUnexpectedExit = now
                self.unexpectedExits = self.unexpectedExits.filter { now.timeIntervalSince($0) < 600 } + [now]
                AppLogger.error("agentd：意外退出，十分钟内第 \(self.unexpectedExits.count) 次", category: "agentd")
                if self.unexpectedExits.count >= Self.exitLimit { return self.markDisconnected(AgentdWire.Failure.keepsExiting) }
            }
            self.markDisconnected(failure)
            self.retryLater()
        }
        try await client.waitUntilReady()
        let listing = try await client.request("session.list"), list = listing.sessions
        for native in listing.startedSessions { onNativeSession(native) }
        var states: [AgentdSessionState] = []
        for state in list {
            // 有过一轮的再取一次完整的：列表里不带对话内容。取的这一会儿里被关掉了就算了。
            guard state.turn != nil else { states.append(state); continue }
            do {
                states += try await client.request("session.get", ["sessionId": state.id]).sessions
            } catch AgentdWire.Failure.rejected {}
        }
        self.client = client
        isUpdateWaiting = bundledBuild.map { client.build < $0 } ?? false
        isAdopting = true
        defer { isAdopting = false }
        capabilities = client.capabilities
        reconcile(states)
        let missed = early ?? []
        early = nil
        // 快照里已经有的再来一遍也不碍事：每条都是当时的完整样子。
        for message in missed { receive(message) }
        refreshAttention(notifies: hasConnected)
        hasConnected = true
        return client
    }

    /// 照 `agentd` 说的对一遍：它有的接上，这里没有的加进来；它没有的（重启过）下次说话时再续接。
    private func reconcile(_ states: [AgentdSessionState]) {
        for state in states {
            attach(state, to: sessions.first { $0.remoteID == state.id } ?? add(state))
        }
        let known = Set(states.map(\.id))
        for session in sessions where session.remoteID.map({ !known.contains($0) }) ?? session.isEnded {
            if session.task != nil { remove(session) } else { session.wasForgotten() }
        }
    }

    private func attach(_ state: AgentdSessionState, to session: AgentdSession) {
        session.attach(state)
        if state.task == nil, session.botID == nil, let native = state.nativeSessionID { onNativeSession(native) }
    }

    private func add(_ state: AgentdSessionState) -> AgentdSession {
        let session = AgentdSession(host: self, state: state)
        sessions.append(session)
        return session
    }

    private func markDisconnected(_ error: any Error) {
        for session in sessions where session.remoteID != nil { session.wasDisconnected(AgentSessionText.message(for: error)) }
    }

    private func retryLater() {
        // 没有连着的会话就不急：下次用到再连。
        guard sessions.contains(where: { $0.remoteID != nil }) else { return }
        retry?.cancel()
        retry = Task { [weak self, retryDelays] in
            for delay in retryDelays {
                guard (try? await Task.sleep(for: delay)) != nil, let self else { return }
                if (try? await self.connected()) != nil { return }
            }
        }
    }

    // MARK: 消息

    private func receive(_ message: AgentdWire.Message) {
        handle(message)
        // 接回来的那一会儿由 `adopt` 统一看；输出在变的时候没有新的事。
        guard client != nil, !isAdopting else { return }
        switch message.event {
        // 排着的拿走一条之后马上开始下一轮：这中间不算做完了。
        case .updated, .queueChanged: break
        case .finished, .autoChanged:
            refreshAttention()
            replaceOldOne()
        default: refreshAttention()
        }
    }

    /// 不认识的事件：不影响别的，但留一条日志。多半是 `agentd` 新加的，App 还没接（docs/agent-session.md「能力登记」）。
    @ObservationIgnored private(set) var unknownEvents: Set<String> = []

    private func handle(_ message: AgentdWire.Message) {
        if case .unknown(let type) = message.event {
            if unknownEvents.insert(type).inserted {
                AppLogger.notice("agentd：不认识的事件 \(type)，跳过了", category: "agentd")
            }
            return
        }
        if case .sessionAdded(let state) = message.event {
            // 自己开的会话由答复接上，这里只会是别处开的和派出的任务。
            if !sessions.contains(where: { $0.remoteID == state.id }) { attach(state, to: add(state)) }
            return
        }
        guard let session = sessions.first(where: { $0.remoteID == message.sessionID }) else { return }
        switch message.event {
        case .sessionClosed:
            remove(session)
        case .opened(let native):
            // 新会话的 ID 是刚生成的，不会有别人占着。
            _ = writers.claim(.init(tool: session.tool, sessionID: native.lowercased()), for: session.id)
            session.receive(message)
            if session.task == nil, session.botID == nil { onNativeSession(native) }
            recordRevision += 1
        case .finished:
            session.receive(message)
            recordRevision += 1
        default:
            session.receive(message)
        }
    }
}

/// 换掉 `agentd` 会打断的：在跑的一轮、排着的话、后台的活、马上要到的定时。
nonisolated enum AgentdUnfinished {
    /// 定时离现在多近就先不换。
    static let notice: TimeInterval = 120

    static func check(isRunning: Bool, isQueued: Bool, background: [AgentRun], auto: AgentdAuto?, now: Date) -> Bool {
        isRunning || isQueued || background.contains(where: \.status.isActive) || (auto?.background ?? 0) > 0
            || auto?.nextRunAt.map { $0 < now.addingTimeInterval(notice) } == true
    }
}

extension AgentdSessionState {
    nonisolated func isUnfinished(now: Date = Date()) -> Bool {
        AgentdUnfinished.check(isRunning: turn.map { $0.result == nil } ?? false || task?.status.isFinished == false, isQueued: !queue.isEmpty,
                               background: background, auto: auto, now: now)
    }
}

extension AgentdSession {
    func isUnfinished(now: Date = Date()) -> Bool {
        AgentdUnfinished.check(isRunning: isBusy || task?.status.isFinished == false, isQueued: !queued.isEmpty, background: background, auto: auto, now: now)
    }
}

extension AgentdTask {
    /// 是不是这个会话派出的（`sessionID` 是编码工具的会话 ID）。
    nonisolated func wasDispatched(by sessionID: String, tool: AgentHistoryTool) -> Bool {
        parentTool == tool && parentNativeSessionID?.lowercased() == sessionID.lowercased()
    }
}
