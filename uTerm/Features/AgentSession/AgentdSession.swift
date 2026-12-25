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
        /// 不是用户说的：派出的任务做完了，结果送回来。
        var isReport = false
        /// 从 `agentd` 接回来的：记录里多半已经有它的一部分。
        var isAttached = false
        /// 在 `agentd` 里的编号。
        var remoteID: String?
        var isFinished = false
        var transcript = AgentdTranscript()
        /// 末尾的一句状态（停止、出错）。
        var note: AgentTranscriptStatusLine?
    }

    let id = UUID()
    let tool: AgentHistoryTool
    private(set) var directory: String
    private(set) var title: String?
    /// 输入框里还没发的字：切去看别的会话再回来还在。
    var draft = ""
    /// nil = 编码工具自己的缺省。改了从下一句起生效。
    var model: String?
    var approvalMode = AgentdApprovalMode.ask
    private(set) var phase = Phase.idle
    /// 之前的记录（只读），往上翻再往前读。
    private(set) var earlier: [AgentTranscriptItem] = []
    private(set) var reachedStart = true
    private(set) var turns: [Turn] = []
    /// 任务正忙时说的话：等它这一轮结束再发。
    private(set) var queued: [String] = []
    private(set) var approvals: [AgentdApproval] = []
    /// 等 App 答复的工具调用（只有 bot 的会话有）。
    private(set) var hostCalls: [AgentdHostCall] = []
    /// 编码工具自己的会话 ID。新会话说了第一句话之后才有。
    private(set) var nativeSessionID: String?
    /// 是主会话派出的任务；主会话、普通会话为 nil。
    private(set) var task: AgentdTask?
    /// 在 `agentd` 里的编号；还没开为 nil。
    private(set) var remoteID: String?
    /// 是哪个 bot 的会话；普通会话、任务为 nil。
    let botID: UUID?
    @ObservationIgnored private var bot: AgentdBotSession?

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
    /// 任务正忙时也能说：排在这一轮后面。
    var canSend: Bool { phase == .idle || task != nil && !isEnded }
    /// 什么都没说过、也没有要说的：离开时可以直接丢掉。
    var isBlank: Bool { remoteID == nil && nativeSessionID == nil && turns.isEmpty && draft.isEmpty }
    /// 派出的任务。
    var tasks: [AgentdSession] { host?.tasks(of: self) ?? [] }

    /// 结束它之前要不要问（同终端：前台有程序在跑才问）。
    var activity: TerminalActivity { isBusy ? .running(tool.displayName) : .idle }

    // MARK: 说话

    /// 发一句。此刻不能发（上一轮没完、断开了）为 false，调用方留着输入框里的字。
    @discardableResult
    func send(_ text: String) -> Bool {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend, !prompt.isEmpty, let host else { return false }
        if title == nil { title = ClaudeSessionScan.singleLine(prompt, limit: 60) }
        if task == nil {
            appendTurn(prompt)
            phase = .running
        } else {
            queued.append(prompt)
        }
        Task {
            do {
                try await deliver(prompt, through: host)
            } catch {
                // 断开的由 `wasDisconnected` 收尾；没开成、被拒绝的说清楚。
                if let index = queued.firstIndex(of: prompt) {
                    queued.remove(at: index)
                    if draft.isEmpty { draft = prompt }
                }
                finishTurn(note: .init(text: AgentSessionText.message(for: error), symbol: "exclamationmark.triangle", isError: true))
            }
        }
        return true
    }

    /// 发一句，`agentd` 收下了才返回；没收下就抛，调用方留着这句话。bot 用。
    func submit(_ prompt: String) async throws {
        guard phase == .idle, let host else { throw AgentdWire.Failure.disconnected }
        if title == nil { title = ClaudeSessionScan.singleLine(prompt, limit: 60) }
        appendTurn(prompt)
        phase = .running
        let id = turns.last?.id
        do {
            try await deliver(prompt, through: host)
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

    private func deliver(_ prompt: String, through host: AgentdHost) async throws {
        // 先读之前的记录：发了话记录就变长了，那时候再从末尾读会和这里的重复。
        await readRecord()
        let client = try await host.connected()
        if bot != nil { try client.requireHostTools() }
        let session: String
        if let remoteID {
            session = remoteID
        } else {
            var params: [String: Any] = ["provider": tool.rawValue, "directory": directory,
                                         "approvalMode": approvalMode.rawValue, "dispatch": tool.canDispatch]
            if let model { params["model"] = model }
            if let nativeSessionID { params["nativeSessionId"] = nativeSessionID }
            if let bot { params.merge(bot.parameters(for: tool)) { $1 } }
            session = try await client.request(nativeSessionID == nil ? "session.new" : "session.resume", params).sessionID
            remoteID = session
            // 开的这一会儿里用户点了结束。
            guard phase != .ended(nil) else { return host.close(self) }
        }
        var params: [String: Any] = ["sessionId": session, "prompt": prompt, "model": model ?? ""]
        if task == nil { params["approvalMode"] = approvalMode.rawValue }
        try await client.request("turn.send", params)
    }

    /// 停下这一轮（任务是取消）。输出到一半的留着。
    func cancel() {
        guard phase == .running || task?.status == .queued, let host, let remoteID else { return }
        if phase == .running { phase = .cancelling }
        Task {
            // 这时刚好自己跑完了会被拒绝，`turn.finished` 已经在路上。
            _ = try? await host.connected().request("turn.cancel", ["sessionId": remoteID])
        }
    }

    // MARK: 审批

    /// 答一张审批卡。
    func answer(_ approvalID: String, allow: Bool) {
        guard let approval = approvals.first(where: { $0.id == approvalID }) else { return }
        respond(approvalID, approval.response(allow: allow))
    }

    /// 答提问。空的 = 跳过。
    func answer(_ approvalID: String, answers: [String: [String]]) {
        respond(approvalID, AgentdApproval.response(answers: answers))
    }

    /// 先收起卡片：连点两下只答一次。
    private func respond(_ approvalID: String, _ response: [String: Any]) {
        guard let host, let remoteID, let index = approvals.firstIndex(where: { $0.id == approvalID }) else { return }
        approvals.remove(at: index)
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
        model = state.model.flatMap { $0.isEmpty ? nil : $0 }
        approvalMode = state.approvalMode
        apply(state.task)
        if let native = state.nativeSessionID, nativeSessionID != native { nativeSessionID = native }
        if let nativeSessionID { _ = host?.writers.claim(.init(tool: tool, sessionID: nativeSessionID.lowercased()), for: id) }
        approvals = state.turn?.approvals ?? []
        hostCalls = state.turn?.hostCalls ?? []
        phase = .idle
        for turn in state.earlierTurns { place(turn) }
        if let turn = state.turn, let prompt = turn.prompt {
            place(turn)
            if turn.result == nil { phase = .running }
            if title == nil, !turn.isReport { title = ClaudeSessionScan.singleLine(prompt, limit: 60) }
        }
        // bot 说的话排在它自己的队里：那边没有的就是没收到，由它重新交。
        if botID != nil { turns.removeAll { $0.remoteID == nil && !$0.isFinished } }
    }

    /// 那边的一轮放到该在的位置：断开之前就在看的接着用它的位置，别的都当成新的一轮。
    private func place(_ turn: AgentdSessionState.Turn) {
        guard let prompt = turn.prompt else { return }
        let index = turns.lastIndex { $0.remoteID == turn.id }
            ?? turns.lastIndex { $0.remoteID == nil && !$0.isFinished && $0.prompt == prompt }
        if index == nil { turns.append(Turn(id: turn.id, prompt: prompt, isReport: turn.isReport, isAttached: !hasReadRecord)) }
        let place = index ?? turns.count - 1
        turns[place].remoteID = turn.id
        turns[place].transcript = turn.transcript ?? AgentdTranscript()
        turns[place].note = turn.result.flatMap(Self.note(for:))
        turns[place].isFinished = turn.result != nil
    }

    func receive(_ message: AgentdWire.Message) {
        // 自己发的那一轮，编号随它的第一条消息到。
        // `turn.started` 说的总是别处开的一轮。
        if case .started = message.event {} else if isBusy, !message.turnID.isEmpty, let last = turns.indices.last, turns[last].remoteID == nil {
            turns[last].remoteID = message.turnID
        }
        switch message.event {
        case .opened(let native):
            nativeSessionID = native
        case .started(let prompt, let isReport):
            // 连上那一刻接回来的就是这一轮。
            guard turns.last?.remoteID != message.turnID else { return }
            queued = []
            turns.append(Turn(id: message.turnID, prompt: prompt, isReport: isReport, remoteID: message.turnID))
            phase = .running
        case .updated(let transcript):
            guard isBusy, !turns.isEmpty else { return }
            turns[turns.count - 1].transcript = transcript
        case .approvalRequested(let approval):
            if !approvals.contains(where: { $0.id == approval.id }) { approvals.append(approval) }
        case .hostCallRequested(let call):
            if !hostCalls.contains(where: { $0.id == call.id }) { hostCalls.append(call) }
        case .hostCallGone(let id):
            hostCalls.removeAll { $0.id == id }
        case .approvalGone(let id):
            approvals.removeAll { $0.id == id }
        case .taskUpdated(let task):
            apply(task)
        case .finished(let result):
            guard isBusy, !turns.isEmpty else { return }
            // 取消、出错的最后一份可能是空的：留着已经显示出来的。
            if result.status == .completed || !result.transcript.items.isEmpty {
                turns[turns.count - 1].transcript = result.transcript
            }
            finishTurn(note: Self.note(for: result))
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
        queued = []
        if let last = turns.indices.last, !turns[last].isFinished {
            turns[last].isFinished = true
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
        turns.append(Turn(id: "turn-\(nextTurn)", prompt: prompt))
    }

    private func finishTurn(note: AgentTranscriptStatusLine?) {
        guard isBusy, let last = turns.indices.last else { return }
        turns[last].note = note
        turns[last].isFinished = true
        approvals = []
        hostCalls = []
        phase = .idle
    }

    private static func note(for result: AgentdTurnResult) -> AgentTranscriptStatusLine? {
        switch result.status {
        case .completed: nil
        case .cancelled: .init(text: AgentSessionText.stopped, symbol: "stop.circle")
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
            if let cut = items.lastIndex(where: { $0.isPrompt(attached.prompt) }) {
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

private extension AgentTranscriptItem {
    /// 用户说的就是这一句。任务的结果会附在用户的话前面一起发，所以比末尾。
    func isPrompt(_ prompt: String) -> Bool {
        guard case .userText(let text) = kind else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(prompt)
    }
}
