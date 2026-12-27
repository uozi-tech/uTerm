import Foundation
import Observation

/// 经 `agentd` 跑着的一个编码工具会话。会话在 `agentd` 里（`AgentdHost`），这里是它在界面上的样子：
/// 之前的记录、每一轮的话与内容、等用户处理的审批。
///
/// 说第一句话时才在 `agentd` 里开（`remoteID`），所以新会话、从历史打开还没说话的会话都不占资源。
@MainActor
@Observable
final class AgentdSession: Identifiable {
    nonisolated enum Phase: Equatable, Sendable {
        /// 等着用户说话。
        case idle
        case running
        /// 点了停止，等它收尾。
        case cancelling
        /// 和 `agentd` 断开了，带一句原因。会话还在那边，连上就接回来。从列表里拿掉了的为 nil。
        case ended(String?)
    }

    /// 一轮：用户说的一句，和 Agent 为它做的事。
    struct Turn: Identifiable {
        let id: String
        let prompt: String
        var files: [AgentdAttachment] = []
        /// 做的过程中又插进来的话。
        var steered: [AgentdUserMessage] = []
        /// 没人说话，它自己开始的；用户说的为 nil。
        var origin: AgentdAuto.Origin?
        /// 派出的任务做完了，结果送回来。
        var isReport: Bool { origin == .tasks }
        /// 从 `agentd` 接回来的：记录里多半已经有它的一部分。
        var isAttached = false
        /// 在 `agentd` 里的编号。
        var remoteID: String?
        var isFinished = false
        var startedAt: Date?
        var finishedAt: Date?
        var transcript = AgentdTranscript()
        /// 末尾的一句状态（停止、出错）。
        var note: AgentTranscriptStatusLine?
        var outcome: AgentdTurnResult.Status?
        /// 编码工具出错了，正自己再试。
        var retry: AgentdRetry?
    }

    let id = UUID()
    let tool: AgentHistoryTool
    private(set) var directory: String
    private(set) var title: String?
    /// 输入框里还没发的字：切去看别的会话再回来还在。
    var draft = ""
    var draftFiles: [AgentdDraftFile] = []
    /// 刚才那一下没做成的原因，显示在输入框上面；下次发就清掉。
    var problem: String?
    var options = AgentdTurnOptions()
    private(set) var phase = Phase.idle { didSet { refreshDigest() } }
    /// 之前的记录（只读），往上翻再往前读。
    private(set) var earlier: [AgentTranscriptItem] = []
    private(set) var reachedStart = true
    private(set) var turns: [Turn] = []
    /// 正忙时说的话：等这一轮结束再发。由 `agentd` 排着，几台设备看到的是同一份。
    private(set) var queued: [AgentdUserMessage] = []
    /// 正交给 `agentd` 去排的。
    private(set) var queueing: [AgentdUserMessage] = []
    /// 正插进这一轮的那几条：等结果，按钮先不能按。
    private(set) var steering: Set<String> = []
    private(set) var approvals: [AgentdApproval] = [] { didSet { refreshDigest() } }
    /// 等 App 答复的工具调用（只有 bot 的会话有）。
    private(set) var hostCalls: [AgentdHostCall] = []
    /// 编码工具自己的会话 ID。新会话说了第一句话之后才有。
    private(set) var nativeSessionID: String?
    /// 是主会话派出的任务；主会话、普通会话为 nil。
    private(set) var task: AgentdTask? { didSet { refreshDigest() } }
    /// 在 `agentd` 里的编号；还没开为 nil。
    private(set) var remoteID: String?
    /// 是哪个 bot 的会话；普通会话、任务为 nil。
    let botID: UUID?
    @ObservationIgnored private var bot: AgentdBotSession?
    /// 子代理、后台命令，按出现的先后：一轮结束后还在跑的也在。做完的留着，之前那几轮还要看。
    private(set) var background: [AgentRun] = []
    /// 归常驻条管的：现在这一轮开始之前就在跑的、一轮结束时还在跑的，直到用户再说话（`backgroundRuns`）。
    private var carriedRuns: Set<String> = []
    /// 总览里的那一行。
    let digest = AgentSessionDigest()
    /// 派出它的那次调用 → 是哪个。重新唤起的子代理有好几次。
    private var runIDs: [String: String] = [:]
    /// 没人说话时会不会自己接着做；这种工具没有、`agentd` 旧为 nil。
    private(set) var auto: AgentdAuto?
    /// 上一轮实际用的模型和强度，编码工具自己报的；没跑过、`agentd` 旧为 nil。
    private(set) var modelInUse: AgentdModelInUse?
    /// 没选模型时跟着编码工具的设置走。从记录接着聊的先沿用那个会话自己的，选过又取消了才跟着设置。
    private(set) var followsSettings = true
    /// 用户自己选过审批方式：不再拿缺省的盖掉。
    @ObservationIgnored var hasChosenApproval = false

    @ObservationIgnored private weak var host: AgentdHost?
    @ObservationIgnored private var paging: (any AgentTranscriptPaging)?
    @ObservationIgnored private var hasReadRecord = false
    @ObservationIgnored private var isLoadingEarlier = false
    @ObservationIgnored private var nextTurn = 0

    /// - Parameters:
    ///   - resuming: 续接哪个会话（编码工具的会话 ID）；调用方已经替它占住（`AgentSessionWriters.claim`）。nil = 新会话。
    ///   - paging: 续接的那份记录怎么读。
    init(host: AgentdHost, tool: AgentHistoryTool, directory: String, title: String? = nil, resuming: String? = nil,
         paging: (any AgentTranscriptPaging)? = nil, bot: AgentdBotSession? = nil) {
        self.host = host
        self.tool = tool
        self.directory = directory
        self.title = title
        nativeSessionID = resuming
        self.paging = paging
        self.bot = bot
        botID = bot?.botID
        followsSettings = resuming == nil || bot != nil
        reachedStart = paging == nil
    }

    /// `agentd` 里已有的会话，随后 `attach`。
    init(host: AgentdHost, state: AgentdSessionState) {
        self.host = host
        tool = state.tool
        directory = state.directory
        remoteID = state.id
        botID = AgentdBotSession.botID(ofTag: state.tag)
    }

    /// `agentd` 重启过、从它那里接回来的会话再续接时要带上的。
    func configure(_ bot: AgentdBotSession) { self.bot = bot }

    var isEnded: Bool { if case .ended = phase { true } else { false } }
    var isBusy: Bool { phase == .running || phase == .cancelling }
    /// 正忙时也能说：排在这一轮后面。
    var canSend: Bool { phase == .idle || !isEnded && (task != nil || remoteID != nil && host?.canQueue == true) }
    /// 排着的能插进这一轮。停在审批上的不行：要等审批答完它才看得到。
    var canSteer: Bool { phase == .running && approvals.isEmpty && task == nil }

    /// 命令（`/compact`）要等轮到它：插进去只会被当成一句话。
    func canSteer(queued id: String) -> Bool {
        canSteer && !queued.contains { $0.id == id && AgentdCommand.isCommand($0.prompt, tool: tool) }
    }
    /// 什么都没说过、也没有要说的：离开时可以直接丢掉。
    var isBlank: Bool { remoteID == nil && nativeSessionID == nil && turns.isEmpty && draft.isEmpty && draftFiles.isEmpty }
    /// 派出的任务。
    var tasks: [AgentdSession] { host?.tasks(of: self) ?? [] }

    /// 最后一次知道的上下文用量，和是不是这一轮的（Claude Code 做完一轮才说窗口多大）；没跑过为 nil。
    var contextUsage: AgentLiveContext? {
        guard let index = turns.lastIndex(where: { $0.transcript.context != nil }), let usage = turns[index].transcript.context else { return nil }
        return AgentLiveContext(usage: usage, isCurrent: index == turns.count - 1)
    }

    /// 结束它之前要不要问（同终端：前台有程序在跑才问）。
    var activity: TerminalActivity { isBusy || (auto?.background ?? 0) > 0 ? .running(tool.displayName) : .idle }

    // MARK: 说话

    /// 把输入框里的发出去。
    func sendDraft() {
        guard send(draft, files: draftFiles) else { return }
        draft = ""
        draftFiles = []
    }

    /// 发一句。此刻不能发（断开了，或者旧的 `agentd` 不会排队）为 false，调用方留着输入框里的字。
    @discardableResult
    func send(_ text: String, files: [AgentdDraftFile] = []) -> Bool {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend, !prompt.isEmpty || !files.isEmpty, let host else { return false }
        problem = nil
        nameIfNeeded(prompt, files: files)
        let shown = prompt.isEmpty ? "[" + files.map(\.name).joined(separator: ", ") + "]" : prompt
        let waiting = task != nil || isBusy ? AgentdUserMessage(id: UUID().uuidString, prompt: shown) : nil
        if let waiting { queueing.append(waiting) } else {
            appendTurn(shown)
            phase = .running
        }
        let turn = turns.last?.id
        Task {
            defer { queueing.removeAll { $0.id == waiting?.id } }
            do {
                let sent = try await deliver(prompt, files: files, queues: waiting != nil, through: host)
                if waiting == nil, let index = turns.lastIndex(where: { $0.id == turn }) { turns[index].files = sent }
                // 任务的队不报给我们：先记着，它开始下一轮时清掉。
                if task != nil, let waiting { queued.append(.init(id: waiting.id, prompt: shown, files: sent)) }
            } catch {
                let message = AgentSessionText.message(for: error)
                if waiting != nil || !files.isEmpty {
                    // 字和附件放回输入框（已经又写了别的就不动它）。
                    if draft.isEmpty, draftFiles.isEmpty { (draft, draftFiles) = (prompt, files) }
                    problem = message
                }
                // 断开的由 `wasDisconnected` 收尾；没开成、被拒绝的说清楚。
                if waiting == nil { finishTurn(note: .init(text: message, symbol: "exclamationmark.triangle", isError: true)) }
            }
        }
        return true
    }

    private func nameIfNeeded(_ prompt: String, files: [AgentdDraftFile]) {
        if title == nil { title = ClaudeSessionScan.singleLine(prompt.isEmpty ? files.first?.name ?? "" : prompt, limit: 60) }
    }

    // MARK: 排着的

    /// 不等这一轮做完，现在就交给它。
    func steer(queued id: String) {
        guard canSteer(queued: id), let host, let remoteID, steering.insert(id).inserted else { return }
        problem = nil
        Task {
            defer { steering.remove(id) }
            do { try await host.connected().request("turn.steer", ["sessionId": remoteID, "messageId": id]) } catch {
                // 这一轮正好结束了之类：它还排着，随后照常发。
                problem = ConsoleCopy.steerRefused
            }
        }
    }

    /// 撤回排着的一条：放回输入框，好改了再发。
    func withdraw(queued id: String) {
        guard let host, let remoteID, let message = queued.first(where: { $0.id == id }) else { return }
        Task {
            // 被拒绝 = 正好发出去了。
            guard (try? await host.connected().request("queue.remove", ["sessionId": remoteID, "messageId": id])) != nil,
                  draft.isEmpty, draftFiles.isEmpty else { return }
            draft = message.prompt
            draftFiles = message.files.map { .init(name: $0.name, content: .uploaded($0)) }
        }
    }

    /// 发一句，`agentd` 收下了才返回；没收下就抛，调用方留着这句话。bot 用。
    func submit(_ prompt: String, files: [AgentdDraftFile] = []) async throws {
        guard phase == .idle, let host else { throw AgentdWire.Failure.disconnected }
        nameIfNeeded(prompt, files: files)
        appendTurn(prompt.isEmpty ? "[" + files.map(\.name).joined(separator: ", ") + "]" : prompt)
        phase = .running
        let id = turns.last?.id
        do {
            let sent = try await deliver(prompt, files: files, through: host)
            if let index = turns.lastIndex(where: { $0.id == id }) { turns[index].files = sent }
        } catch {
            // 断开的那一轮不知道收没收下：留着，连上时对得出来（`attach`）。没收下的当没说过。
            if phase == .running {
                turns.removeAll { $0.id == id }
                // 正好有任务的结果送回来、先开了一轮。
                if turns.last?.isFinished ?? true { phase = .idle }
            }
            throw error
        }
    }

    /// 加进正在做的这一轮。
    func steer(_ prompt: String) async throws {
        guard phase == .running, let host, let remoteID else { throw AgentdWire.Failure.disconnected }
        try await host.connected().request("turn.steer", ["sessionId": remoteID, "prompt": prompt])
    }

    /// 另一台 Mac 上的：它说这个会话可能正在别处用着，用户看过之后仍要继续。
    @ObservationIgnored var ignoresSuspectedUse = false

    /// 答一次工具调用。没送到的（断开了）连上时还在 `hostCalls` 里。
    func respond(to call: AgentdHostCall, _ content: String, isError: Bool) async {
        guard let host, let remoteID else { return }
        _ = try? await host.connected().request("hostTool.respond", [
            "sessionId": remoteID, "callId": call.id, "content": content, "isError": isError,
        ])
        hostCalls.removeAll { $0.id == call.id }
    }

    /// 只留最近几轮：bot 的会话一直开着，过程不在内存里越攒越多。
    func trimTurns(keeping limit: Int) {
        if turns.count > limit { turns.removeFirst(turns.count - limit) }
    }

    /// 在 `agentd` 里开这个会话（续接或新开），返回编号。不说话。
    private func open(through client: AgentdClient) async throws -> String {
        var params: [String: Any] = ["provider": tool.rawValue, "directory": directory,
                                     "approvalMode": options.approvalMode.rawValue, "dispatch": tool.takesTools(client.capabilities)]
        if let model = options.model { params["model"] = model }
        if let nativeSessionID { params["nativeSessionId"] = nativeSessionID }
        if nativeSessionID != nil, followsSettings, client.capabilities.contains(AgentdWire.modelInUseCapability) { params["followSettings"] = true }
        if ignoresSuspectedUse { params[AgentSessionUse.ignoresSuspicion] = true }
        if let bot { params.merge(bot.parameters(for: tool, capabilities: client.capabilities)) { $1 } }
        let session = try await client.request(nativeSessionID == nil ? "session.new" : "session.resume", params).sessionID
        remoteID = session
        return session
    }

    /// 接上之前的会话，不说话：定好的时间到了，它要在那边才能自己开始。
    func open() async throws {
        guard remoteID == nil, phase == .idle, nativeSessionID != nil, let host else { return }
        let client = try await host.connected()
        guard remoteID == nil else { return }
        _ = try await open(through: client)
        if phase == .ended(nil) { host.close(self) }
    }

    /// 开关自动运行；到了上限停下的，再开一次就接着。它自己开始的那几轮按 `options` 里的模型和审批方式。
    /// `start`：用户要它现在就开工，不等定时。
    func setRunsAlone(_ isOn: Bool, start: Bool = false) async throws {
        bot?.runsAlone = isOn
        guard let host, let remoteID else { return }
        let client = try await host.connected()
        guard client.capabilities.contains(AgentdWire.autoRunCapability) else { return }
        try await client.request("session.auto", ["sessionId": remoteID, "autoRun": isOn, "start": start,
                                                    "approvalMode": options.approvalMode.rawValue, "model": options.model ?? "",
                                                    "reasoningEffort": options.effort ?? ""])
    }

    /// 返回随它发出去的附件。
    @discardableResult
    private func deliver(_ prompt: String, files: [AgentdDraftFile], queues: Bool = false, through host: AgentdHost) async throws -> [AgentdAttachment] {
        if !files.isEmpty, AgentdCommand.isCommand(prompt, tool: tool) { throw AgentdWire.Failure.commandTakesNoFiles }
        // 先读之前的记录：发了话记录就变长了，那时候再从末尾读会和这里的重复。
        await readRecord()
        let client = try await host.connected()
        if bot != nil { try client.requireHostTools(for: tool) }
        // 先传附件：传不过去就什么都没发生。
        var sent: [AgentdAttachment] = []
        for file in files { sent.append(try await file.upload(through: client)) }
        let session: String
        if let remoteID {
            session = remoteID
        } else {
            session = try await open(through: client)
            // 开的这一会儿里用户点了结束。
            guard phase != .ended(nil) else {
                host.close(self)
                return sent
            }
        }
        // 任务沿用派活时定的，只能换模型。
        var params: [String: Any] = task == nil ? try options.parameters(for: client.capabilities) : ["model": options.model ?? ""]
        params["sessionId"] = session
        params["prompt"] = prompt
        if queues, task == nil { params["queue"] = true }
        if !sent.isEmpty { params["attachments"] = sent.map(\.id) }
        try await client.request("turn.send", params)
        if options.model != nil { followsSettings = true }
        return sent
    }

    /// 停下这一轮（任务是取消）。输出到一半的留着；有排着的接着发下一条。
    func cancel() {
        guard phase == .running || task?.status == .queued, let host, let remoteID else { return }
        if phase == .running { phase = .cancelling }
        Task {
            // 这时刚好自己跑完了会被拒绝，`turn.finished` 已经在路上。
            _ = try? await host.connected().request("turn.cancel", ["sessionId": remoteID])
        }
    }

    /// Codex 写完计划就停下，不来问：等用户说照做，还是接着改。
    var hasPlanReady: Bool {
        tool == .codex && options.isPlanning && !isBusy && queued.isEmpty && turns.last?.outcome == .completed && turns.last?.transcript.hasPlan == true
    }

    /// 照刚写好的计划做。
    func startPlan() {
        guard hasPlanReady, canSend else { return }
        options.isPlanning = false
        send(AgentSessionText.startPlan)
    }

    // MARK: 审批

    /// 答一张审批卡。
    func answer(_ approvalID: String, allow: Bool) { answer(approvalID, allow ? .allow : .deny()) }

    func answer(_ approvalID: String, _ answer: AgentdApproval.Answer) {
        guard let approval = approvals.first(where: { $0.id == approvalID }) else { return }
        // 同意了计划就开始做：之后是普通的会话。
        if approval.kind == .plan, answer == .allow { options.isPlanning = false }
        respond(approvalID, approval.response(answer))
    }

    /// 答提问。空的 = 跳过。
    func answer(_ approvalID: String, answers: [String: [String]]) {
        respond(approvalID, AgentdApproval.response(answers: answers))
    }

    /// 先收起卡片：连点两下只答一次。
    private func respond(_ approvalID: String, _ response: [String: Any]) {
        guard let host, let remoteID, let index = approvals.firstIndex(where: { $0.id == approvalID }) else { return }
        approvals.remove(at: index)
        host.refreshAttention()
        Task {
            // 被拒绝 = 已经失效（这一轮刚取消）。
            _ = try? await host.connected().request("approval.respond", [
                "sessionId": remoteID, "approvalId": approvalID, "response": response,
            ])
        }
    }

    /// 卡片上给用户看的内容：请求里没写的（Codex 改文件）到这一轮的工具调用里找。
    func detail(of approval: AgentdApproval) -> String {
        if !approval.detail.isEmpty { return approval.detail }
        return approval.toolItemID.flatMap { turns.last?.transcript.toolTargets[$0] } ?? ""
    }

    // MARK: agentd 那边的变化

    /// 照 `agentd` 说的接上：刚连上、别处开的、派出的任务。
    func attach(_ state: AgentdSessionState) {
        remoteID = state.id
        directory = state.directory
        options = state.options
        apply(state.task)
        auto = state.auto
        modelInUse = state.modelInUse
        followsSettings = state.followsSettings || state.options.model != nil || botID != nil
        note(state.background, isComplete: true)
        if let started = state.turn?.startedAt, state.turn?.result == nil {
            // 两个时间都是那边的，能直接比。
            carriedRuns = Set(state.background.filter { ($0.startedAt ?? .distantPast) < started }.map(\.id)
                + tasks.compactMap(\.task).filter { ($0.createdAt ?? .distantPast) < started }.map(\.id))
        } else {
            carriedRuns = Set(state.background.map(\.id))
        }
        if let native = state.nativeSessionID, nativeSessionID != native { nativeSessionID = native }
        noteEndedRuns()
        if let nativeSessionID { _ = host?.writers.claim(.init(tool: tool, sessionID: nativeSessionID.lowercased()), for: id) }
        approvals = state.turn?.approvals ?? []
        hostCalls = state.turn?.hostCalls ?? []
        // 任务的队 `agentd` 不报。
        if state.task == nil { queued = state.queue }
        phase = .idle
        for turn in state.earlierTurns { place(turn) }
        if let turn = state.turn, let prompt = turn.prompt {
            place(turn)
            if turn.result == nil { phase = .running }
            if title == nil, turn.origin == nil { title = ClaudeSessionScan.singleLine(prompt, limit: 60) }
        }
        // bot 说的话排在它自己的队里：那边没有的就是没收到，由它重新交。
        if botID != nil { turns.removeAll { $0.remoteID == nil && !$0.isFinished } }
        refreshDigest()
    }

    /// 那边的一轮放到该在的位置：断开之前就在看的接着用它的位置，别的都当成新的一轮。
    private func place(_ turn: AgentdSessionState.Turn) {
        guard let prompt = turn.prompt else { return }
        let index = turns.lastIndex { $0.remoteID == turn.id }
            ?? turns.lastIndex { $0.remoteID == nil && !$0.isFinished && $0.prompt == prompt }
        if index == nil { turns.append(Turn(id: turn.id, prompt: prompt, origin: turn.origin, isAttached: !hasReadRecord)) }
        let place = index ?? turns.count - 1
        turns[place].remoteID = turn.id
        turns[place].files = turn.files
        turns[place].startedAt = turn.startedAt ?? turns[place].startedAt
        turns[place].finishedAt = turn.finishedAt
        turns[place].steered = turn.steered
        turns[place].outcome = turn.result?.status
        turns[place].transcript = turn.transcript ?? AgentdTranscript()
        turns[place].note = turn.result.flatMap(note(for:))
        turns[place].isFinished = turn.result != nil
        turns[place].retry = turn.result == nil ? turn.retry : nil
    }

    private func note(_ runs: [AgentRun], isComplete: Bool) {
        let listed = Set(runs.map(\.id))
        for index in background.indices where isComplete && background[index].status.isActive && !listed.contains(background[index].id) {
            background[index].status = .interrupted // `agentd` 重启过。
        }
        for run in runs {
            if let call = run.toolCallID, !call.isEmpty { runIDs[call] = run.id }
            if let index = background.firstIndex(where: { $0.id == run.id }) { background[index] = run } else { background.append(run) }
        }
        if background.count > 200 { background.removeSubrange(..<(background.count - 200)) }
        noteEndedRuns()
        refreshDigest()
    }

    /// 这次调用派出的子代理现在怎样；只有 Claude Code 报。
    func run(ofCall id: String) -> AgentRun? {
        runIDs[id].flatMap { id in background.first { $0.id == id } }
    }

    func receive(_ message: AgentdWire.Message) {
        let messageTurn = message.turnID
        // 自己发的那一轮，编号随它的第一条消息到。
        // `turn.started` 说的总是别处开的一轮。
        if case .started = message.event {} else if isBusy, !message.turnID.isEmpty, let last = turns.indices.last, turns[last].remoteID == nil {
            turns[last].remoteID = message.turnID
        }
        switch message.event {
        case .opened(let native):
            nativeSessionID = native
        case .started(let prompt, let origin, let files, let startedAt):
            // 连上那一刻接回来的就是这一轮。
            guard turns.last?.remoteID != message.turnID else { return }
            if task != nil { queued = [] }
            carryRuns(isUserTurn: origin == nil)
            turns.append(Turn(id: message.turnID, prompt: prompt, files: files, origin: origin, remoteID: message.turnID, startedAt: startedAt ?? Date()))
            phase = .running
        case .autoChanged(let auto):
            self.auto = auto
        case .backgroundChanged(let runs, let isComplete):
            note(runs, isComplete: isComplete)
        case .modelChanged(let model):
            modelInUse = model
        case .queueChanged(let messages):
            queued = messages
        case .steered(let message):
            guard let index = turns.lastIndex(where: { $0.remoteID == nil || $0.remoteID == messageTurn }),
                  !turns[index].steered.contains(where: { $0.id == message.id }) else { return }
            turns[index].steered.append(message)
        case .updated(let transcript):
            guard isBusy, !turns.isEmpty else { return }
            turns[turns.count - 1].transcript = transcript
            turns[turns.count - 1].retry = nil
            noteDigestOutput()
        case .retrying(let retry):
            guard isBusy, !turns.isEmpty else { return }
            turns[turns.count - 1].retry = retry
            noteDigestOutput()
        case .approvalRequested(let approval):
            if !approvals.contains(where: { $0.id == approval.id }) { approvals.append(approval) }
        case .hostCallRequested(let call):
            if !hostCalls.contains(where: { $0.id == call.id }) { hostCalls.append(call) }
        case .hostCallGone(let id):
            hostCalls.removeAll { $0.id == id }
        case .approvalGone(let id, let endsPlan):
            approvals.removeAll { $0.id == id }
            if endsPlan { options.isPlanning = false }
        case .taskUpdated(let task):
            apply(task)
        case .finished(let result):
            guard isBusy, !turns.isEmpty else { return }
            // 取消、出错的最后一份可能是空的：留着已经显示出来的。
            if result.status == .completed || !result.transcript.items.isEmpty {
                turns[turns.count - 1].transcript = result.transcript
            }
            if let startedAt = result.startedAt { turns[turns.count - 1].startedAt = startedAt }
            turns[turns.count - 1].finishedAt = result.finishedAt
            finishTurn(note: note(for: result), outcome: result.status)
        case .ready, .response, .rejected, .sessionAdded, .sessionClosed, .unknown:
            break
        }
    }

    private func apply(_ task: AgentdTask?) {
        guard let task else { return }
        self.task = task
        title = task.title
        directory = task.worktree ?? task.directory
        if task.status.isFinished { queued = [] }
    }

    /// 连接断了。会话还在 `agentd` 里；`agentd` 自己没了的，连上时由 `wasForgotten` 收尾。
    func wasDisconnected(_ reason: String) {
        approvals = []
        hostCalls = []
        phase = .ended(reason)
    }

    /// `agentd` 重启过，不认得这个会话了：下次说话时按会话 ID 续接。
    func wasForgotten() {
        remoteID = nil
        approvals = []
        hostCalls = []
        // 排着的只在它的内存里：放回输入框，不自己发。附件也没了，写着文件名。
        if !queued.isEmpty { draft = ([draft] + queued.map(\.prompt)).filter { !$0.isEmpty }.joined(separator: "\n\n") }
        queued = []
        carryRuns(isUserTurn: false)
        // 后台的活和它一起没了：留在常驻条里写明中断，不当成还在跑。
        for index in background.indices where background[index].status.isActive { background[index].status = .interrupted }
        noteEndedRuns()
        if let last = turns.indices.last, !turns[last].isFinished {
            turns[last].isFinished = true
            turns[last].retry = nil
            turns[last].note = .init(text: AgentSessionText.interrupted, symbol: "exclamationmark.triangle", isError: true)
        }
        phase = .idle
    }

    func wasRemoved() {
        approvals = []
        phase = .ended(nil)
    }

    private func appendTurn(_ prompt: String) {
        nextTurn += 1
        carryRuns(isUserTurn: true)
        turns.append(Turn(id: "turn-\(nextTurn)", prompt: prompt, startedAt: Date()))
    }

    private func finishTurn(note: AgentTranscriptStatusLine?, outcome: AgentdTurnResult.Status = .failed) {
        guard isBusy, let last = turns.indices.last else { return }
        turns[last].note = note
        turns[last].outcome = outcome
        turns[last].isFinished = true
        turns[last].retry = nil
        turns[last].finishedAt = turns[last].finishedAt ?? Date()
        approvals = []
        hostCalls = []
        carryRuns(isUserTurn: false)
        phase = .idle
    }

    // MARK: 常驻条

    /// 还在后台的子代理、后台命令、派出的任务。一直都在：开始了新的一轮，之前留下的也还在这里，这一轮新开的在过程里
    /// （`AgentdSessionFeed.liveWork`），结束后再归过来，同一个只出现在一处。做完的拿掉，停了、失败的留到用户再说话，好看到结果。
    var backgroundRuns: [AgentRun] { runs(inTurn: false).filter { $0.status.isActive || $0.status != .completed && carriedRuns.contains($0.id) } }

    /// 正在跑的全部，和之前停了、失败还没看过的：bot 的聊天里没有过程，任务条、标题、右侧列表数的都是这一份。
    var chatRuns: [AgentRun] {
        let ended = Set(backgroundRuns.map(\.id))
        return allRuns.filter { $0.status.isActive || ended.contains($0.id) }
    }

    /// 子代理、工作流、后台命令和派出的任务，每个一次。
    private var allRuns: [AgentRun] { background.map(waiting) + tasks.compactMap(AgentRun.init) }

    /// 右侧列表用：在跑的，和结束了的（`agentd` 忘了的从记下来的里补）。不含派出的任务，它们自己各是一行。
    var listedRuns: [AgentRun] {
        let known = background.map(waiting), ids = Set(known.map(\.id))
        return known + endedRuns.filter { !ids.contains($0.id) }
    }

    /// 记下来的那些。
    var endedRuns: [AgentRun] { nativeSessionID.flatMap { host?.runLedger?.runs(of: $0) } ?? [] }

    private func noteEndedRuns() {
        guard let nativeSessionID, task == nil || !background.isEmpty else { return }
        host?.runLedger?.note(background, of: nativeSessionID)
    }

    /// 这一轮里新开的、还在跑的。
    var turnRuns: [AgentRun] { isBusy ? runs(inTurn: true).filter(\.status.isActive) : [] }

    private func runs(inTurn: Bool) -> [AgentRun] {
        // 又被唤起的子代理编号不变，派它的调用是这一轮的。
        let calls = isBusy ? turns.last?.transcript.callIDs ?? [] : []
        func isInTurn(_ run: AgentRun) -> Bool { isBusy && (!carriedRuns.contains(run.id) || run.toolCallID.map(calls.contains) == true) }
        return allRuns.filter { isInTurn($0) == inTurn }
    }

    /// 用户说话：之前停了、失败的看过了，不再列。它自己开始的一轮、一轮结束：都接着留。
    private func carryRuns(isUserTurn: Bool) {
        let active = Set(background.filter(\.status.isActive).map(\.id) + tasks.compactMap(\.task).filter { !$0.status.isFinished }.map(\.id))
        carriedRuns = isUserTurn ? active : carriedRuns.union(active)
    }

    private func note(for result: AgentdTurnResult) -> AgentTranscriptStatusLine? {
        switch result.status {
        case .completed: nil
        case .cancelled: .init(text: AgentSessionText.stopped, symbol: "stop.circle")
        case .failed where result.isSignedOut:
            .init(text: AgentSessionText.signedOut(tool, keychainOutOfReach: result.isKeychainOutOfReach),
                  symbol: "exclamationmark.triangle", isError: true)
        case .failed: .init(text: result.errorMessage ?? AgentSessionText.failed, symbol: "exclamationmark.triangle", isError: true)
        }
    }

    // MARK: 之前的记录

    /// 从 `agentd` 接回来的会话，第一次显示时给它读记录的办法。
    func provideRecord(_ makePaging: () -> (any AgentTranscriptPaging)?) {
        guard paging == nil, !hasReadRecord, let made = makePaging() else { return }
        paging = made
        reachedStart = false
    }

    /// 第一次读之前的记录。接回来的那一轮记录里多半已经有了：从用户说那句话的地方截掉，不显示两遍。
    func readRecord() async {
        guard let paging, !hasReadRecord, !isLoadingEarlier else { return }
        isLoadingEarlier = true
        defer { isLoadingEarlier = false }
        hasReadRecord = true
        let attached = turns.first.flatMap { $0.isAttached ? $0 : nil }
        var items: [AgentTranscriptItem] = []
        var isAtStart = false
        for _ in 0..<(attached == nil ? 1 : 5) {
            guard let page = try? await paging.loadPrevious() else {
                isAtStart = true
                break
            }
            items = page.items + items
            isAtStart = page.reachedStart
            guard let attached else { break }
            if let cut = items.lastIndex(where: { $0.isPrompt(attached.prompt, files: attached.files) }) {
                items.removeSubrange(cut...)
                break
            }
            if isAtStart { break }
        }
        earlier = AgentTranscriptAssembler.attachResults(items)
        reachedStart = isAtStart
    }

    /// 往前读一页。读不了就当没有更早的：不挡着继续聊。
    func loadEarlier() async {
        guard hasReadRecord else { return await readRecord() }
        guard let paging, !reachedStart, !isLoadingEarlier else { return }
        isLoadingEarlier = true
        defer { isLoadingEarlier = false }
        guard let page = try? await paging.loadPrevious() else {
            reachedStart = true
            return
        }
        earlier = AgentTranscriptAssembler.attachResults(page.items + earlier)
        reachedStart = page.reachedStart
    }
}

extension AgentTranscriptItem {
    /// 用户说的就是这一句。任务的结果会附在用户的话前面一起发，所以比末尾。
    /// 不能当图片给的附件在末尾，一行一个路径。
    func isPrompt(_ prompt: String, files: [AgentdAttachment]) -> Bool {
        if case .sent(let note) = kind { return note.original.hasSuffix(prompt) }
        guard case .userText(let text) = kind else { return false }
        var lines = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        while let last = lines.last, files.contains(where: { $0.path == last }) { lines.removeLast() }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(prompt)
    }
}
