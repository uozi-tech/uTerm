import Foundation
import Observation
import SwiftUI

/// 一个会话（`AgentdSession`）画成一个 Metal 文档时的数据源：之前的记录、每一轮的话与工具调用是文档里的内容，
/// 派出的任务、等用户处理的事和「思考中」是嵌进去的槽（里面画什么由平台给，`slotView`）。
@MainActor
@Observable
final class AgentdSessionFeed: AgentTranscriptChatFeed {
    nonisolated enum Slot: Hashable, Sendable {
        /// `session`：这张审批是谁的（主会话自己，或者它派出的任务）。
        case approval(session: UUID, id: String)
        /// 正在做的：在跑的子代理、命令，思考中（`AgentLiveWork`）。
        case live
        /// 用户那句话带的附件；参数是轮次或那条消息的编号。
        case files(String)
        /// 排着的一条下面那一行：插进这一轮、打断、撤回。
        case queued(String)
        /// 计划写好了，照做的按钮。
        case plan

        var id: String {
            switch self {
            case .approval(let session, let id): "chat-approval:\(session.uuidString):\(id)"
            case .live: "chat-live"
            case .files(let id): "chat-files:" + id
            case .queued(let id): "chat-queued:" + id
            case .plan: "chat-plan"
            }
        }

        init?(id: String) {
            let parts = id.split(separator: ":", maxSplits: 2).map(String.init)
            switch parts.first {
            case "chat-live": self = .live
            case "chat-plan": self = .plan
            case "chat-files" where parts.count == 2: self = .files(parts[1])
            case "chat-queued" where parts.count == 2: self = .queued(parts[1])
            case "chat-approval" where parts.count == 3:
                guard let session = UUID(uuidString: parts[1]) else { return nil }
                self = .approval(session: session, id: parts[2])
            default: return nil
            }
        }
    }

    let session: AgentdSession
    /// 展开了哪些。
    let process = AgentProcessState()
    @ObservationIgnored var runActions = AgentRunActions()
    @ObservationIgnored var slotView: ((Slot, AgentdSession) -> AnyView)?
    /// 聊天里还在的卡片：计划编号 → 哪一条、什么内容（bot 的会话才有）。
    @ObservationIgnored var cards: (() -> [String: (itemID: String, plan: ConsolePlanCard)])?
    /// 到聊天里看那张卡片。
    @ObservationIgnored var openCard: ((_ itemID: String) -> Void)?
    private(set) var hasNewBelow = false
    @ObservationIgnored private(set) var followsTail = true
    @ObservationIgnored private var lastTurnID: String?

    init(session: AgentdSession) { self.session = session }

    /// 一轮结束后整个过程收成一行，进行中做完的几步并成一句。
    var foldsProcess: Bool { true }

    var items: [AgentTranscriptItem] {
        var items = placing(session.earlier)
        for turn in session.turns {
            let isRunning = !turn.isFinished
            items.append(AgentTranscriptItem(id: turn.id + ".turn", kind: .turn(AgentTurnMark(isRunning: isRunning, duration: turn.duration))))
            if let origin = turn.origin { items.append(AgentdReport.notice(id: turn.id, text: AgentSessionText.notice(origin))) } else { items += Self.said(turn.prompt, id: turn.id) }
            if !turn.files.isEmpty { items.append(Self.item(.files(turn.id))) }
            let made = Self.adding(turn.steered, to: turn.transcript, placing(turn.transcript.items))
            items += isRunning ? made.filter { !AgentLiveWork.isLive($0, in: made) } : made
            if let note = turn.note { items.append(AgentTranscriptItem(id: turn.id + ".note", kind: .status(note))) }
        }
        for message in session.queued + session.queueing {
            items += Self.items(of: message)
            items.append(Self.item(.queued(message.id)))
        }
        let waiting = ([session] + session.tasks).flatMap { owner in
            owner.approvals.map { Self.item(.approval(session: owner.id, id: $0.id)) }
        }
        if session.isBusy, !liveWork.isEmpty { items.append(Self.item(.live)) }
        items += waiting
        if session.hasPlanReady { items.append(Self.item(.plan)) }
        return naming(items)
    }

    /// 用户的一句话：给模型看的那几种换成看得懂的。
    private static func said(_ text: String, id: String) -> [AgentTranscriptItem] {
        let item = AgentTranscriptItem(id: id, kind: .userText(text))
        return AgentSentText.items(for: item, text: text) ?? [item]
    }

    /// 在卡片上点的几下，写上卡片原来的标题和按钮。
    private func naming(_ items: [AgentTranscriptItem]) -> [AgentTranscriptItem] {
        guard let cards, items.contains(where: { if case .sent = $0.kind { true } else { false } }) else { return items }
        let known = cards()
        return items.map { item in
            guard case .sent(var note) = item.kind else { return item }
            for index in note.rows.indices {
                let row = note.rows[index]
                guard let card = known[row.plan], let found = card.plan.items.first(where: { $0.key == row.key }) else { continue }
                note.rows[index].card = .init(summary: found.summary, label: found.option(row.option)?.label, itemID: card.itemID)
            }
            var item = item
            item.kind = .sent(note)
            return item
        }
    }

    func keyPressed(_ key: String) -> Bool {
        guard key.hasPrefix(AgentSentText.cardKeyPrefix), let openCard else { return false }
        openCard(String(key.dropFirst(AgentSentText.cardKeyPrefix.count)))
        return true
    }

    /// 派出去的那几次调用带上它们此刻怎样。
    private func placing(_ items: [AgentTranscriptItem]) -> [AgentTranscriptItem] {
        let tasks = session.tasks
        guard !tasks.isEmpty || !session.background.isEmpty else { return items }
        return items.map { item in
            guard case .toolCall(var call) = item.kind else { return item }
            if let id = AgentdReport.dispatchedTask(by: call), let child = tasks.first(where: { $0.task?.id == id }) {
                call.run = AgentRun(child)
            } else if let callID = call.toolUseID, var run = session.run(ofCall: callID), run.kind == .subagent {
                if run.steps.isEmpty { run.steps = call.run?.steps ?? [] }
                if run.prompt.isEmpty { run.prompt = call.run?.prompt ?? "" }
                call.run = session.waiting(run)
            } else {
                return item
            }
            var item = item
            item.kind = .toolCall(call)
            return item
        }
    }

    /// 此刻正在做的。
    var liveWork: AgentLiveWork {
        guard let turn = session.turns.last, !turn.isFinished else { return AgentLiveWork() }
        let made = placing(turn.transcript.items)
        var work = AgentLiveWork(retry: turn.retry)
        for item in made where AgentLiveWork.isLive(item, in: made) {
            guard case .toolCall(let call) = item.kind else { continue }
            if let run = call.run { work.runs.append(run) } else {
                let approval = session.approvals.first { $0.toolItemID == call.toolUseID }
                work.steps.append(.init(item: item, approvalSlot: approval.map { Slot.approval(session: session.id, id: $0.id).id }))
            }
        }
        // 这一轮放到后台的命令、又唤起的子代理：派它们的调用已经算做完了。更早留下的在常驻条里。
        let listed = Set(work.runs.map(\.id))
        work.runs += session.turnRuns.filter { !listed.contains($0.id) }
        if work.steps.isEmpty, !work.runs.contains(where: { $0.status == .running && $0.kind != .command && $0.kind != .workflow }), session.approvals.isEmpty {
            work.thinkingSince = made.compactMap { $0.endedAt ?? $0.timestamp }.max() ?? turn.startedAt ?? Date()
        }
        return work
    }

    var backgroundRuns: [AgentRun] { session.backgroundRuns }

    private static func items(of message: AgentdUserMessage) -> [AgentTranscriptItem] {
        said(message.prompt, id: message.id) + (message.files.isEmpty ? [] : [item(.files(message.id))])
    }

    /// 插进来的话放在它来的那一刻。`items` 和 `transcript.items` 一一对应。
    private static func adding(_ messages: [AgentdUserMessage], to transcript: AgentdTranscript,
                               _ items: [AgentTranscriptItem]) -> [AgentTranscriptItem] {
        guard !messages.isEmpty else { return items }
        var result: [AgentTranscriptItem] = [], placed = 0
        for message in messages {
            let end = max(placed, message.afterPart.map { transcript.ends[$0] ?? items.count } ?? 0)
            result += items[placed..<end] + Self.items(of: message)
            placed = end
        }
        return result + items[placed...]
    }

    /// 这个槽说的是哪句话带的附件。
    static func files(_ id: String, in session: AgentdSession) -> [AgentdAttachment] {
        session.turns.first { $0.id == id }?.files
            ?? (session.queued + session.turns.flatMap(\.steered)).first { $0.id == id }?.files ?? []
    }

    private static func item(_ slot: Slot) -> AgentTranscriptItem { AgentTranscriptItem(id: slot.id, kind: .slot(slot.id)) }

    var reachedStart: Bool { session.reachedStart }
    func loadEarlier() async { await session.loadEarlier() }
    /// 连着的几次调用并成一组，同历史记录。
    func isGroupable(_ call: AgentToolCall) -> Bool { call.result != nil }

    func setFollowsTail(_ follows: Bool) {
        followsTail = follows
        if follows, hasNewBelow { hasNewBelow = false }
    }

    func didGrow() {
        guard !followsTail, !hasNewBelow else { return }
        // 在视图更新里叫的，露在界面上的状态等这一轮过去再改。
        Task { @MainActor [weak self] in
            guard let self, !self.followsTail else { return }
            self.hasNewBelow = true
        }
    }

    /// 自己发了一句：不管翻到哪里都回到底部。任务的结果自己送回来的不算，不打断往上翻着看的人。
    func itemsWillChange() {
        guard let last = session.turns.last, last.id != lastTurnID else { return }
        lastTurnID = last.id
        guard last.origin == nil else { return }
        followsTail = true
        guard hasNewBelow else { return }
        Task { @MainActor [weak self] in
            guard let self, self.followsTail else { return }
            self.hasNewBelow = false
        }
    }

    func slotContent(_ id: String) -> AnyView? { Slot(id: id).flatMap { slotView?($0, session) } }

    /// 这张卡是谁的。
    static func owner(_ id: UUID, in session: AgentdSession) -> AgentdSession? {
        session.id == id ? session : session.tasks.first { $0.id == id }
    }

    /// 槽里的内容变了没有（高度可能跟着变）。
    func slotVersion(_ id: String) -> Int {
        var hasher = Hasher()
        switch Slot(id: id) {
        case .approval(let owner, let approvalID)?:
            guard let owner = Self.owner(owner, in: session),
                  let approval = owner.approvals.first(where: { $0.id == approvalID }) else { return 0 }
            hasher.combine(owner.detail(of: approval))
        case .queued(let id)?:
            hasher.combine(session.queueing.contains { $0.id == id })
            hasher.combine(session.steering.contains(id))
            hasher.combine(session.canSteer)
        case .files(let id)?:
            hasher.combine(Self.files(id, in: session).map(\.name))
        case .live?, .plan?, nil:
            return 0
        }
        return hasher.finalize()
    }
}

/// 把看着的会话自己报的上下文交给侧栏底部。单独一层：出字时一直在变，不连带别的重算。
struct AgentLiveContextSync: ViewModifier {
    let history: AgentHistoryModel
    let session: AgentdSession?

    func body(content: Content) -> some View {
        content.onChange(of: session?.contextUsage, initial: true) { _, context in history.liveContext = context }
    }
}

/// 进行中的那一轮此刻在做的几件：各占一行，在做完的那几句后面。
nonisolated struct AgentLiveWork: Equatable, Sendable {
    nonisolated struct Step: Equatable, Sendable, Identifiable {
        var item: AgentTranscriptItem
        /// 等用户批准：是哪张卡。
        var approvalSlot: String?
        var id: String { item.id }
    }

    var runs: [AgentRun] = []
    var steps: [Step] = []
    /// 没有别的在跑：在想。
    var thinkingSince: Date?
    /// 出错了，正自己再试。
    var retry: AgentdRetry?

    var isEmpty: Bool { runs.isEmpty && steps.isEmpty && thinkingSince == nil && retry == nil }

    /// 在跑的，和同一轮里的子代理（有一个还没完就都留着：几个一起看才知道进度）。
    static func isLive(_ item: AgentTranscriptItem, in turn: [AgentTranscriptItem]) -> Bool {
        guard case .toolCall(let call) = item.kind else { return false }
        guard call.run != nil else { return call.isRunning }
        return turn.contains { if case .toolCall(let other) = $0.kind { other.run?.status.isActive == true } else { false } }
    }
}

extension AgentdSession.Turn {
    var duration: TimeInterval? {
        guard let startedAt, let finishedAt else { return nil }
        return max(0, finishedAt.timeIntervalSince(startedAt))
    }
}

extension AgentdSession {
    /// 子代理停下来等批准了，就写它在等什么。
    func waiting(_ run: AgentRun) -> AgentRun {
        guard run.status.isActive, let approval = approvals.first(where: { $0.subagentID == run.id }) else { return run }
        var run = run
        run.status = .waiting
        run.step = AgentSessionText.request(approval, detail: detail(of: approval))
        run.approvalSlot = AgentdSessionFeed.Slot.approval(session: id, id: approval.id).id
        return run
    }
}

extension AgentRun {
    /// 派给别的会话的任务。
    @MainActor init?(_ child: AgentdSession) {
        guard let task = child.task else { return nil }
        let steps = child.turns.last?.transcript.items.filter(\.isStep) ?? []
        self.init(id: task.id, kind: .task, name: task.title, prompt: task.prompt, status: .running, startedAt: task.createdAt,
                  completedAt: task.finishedAt, steps: steps, failedSteps: steps.count(where: \.hasFailed))
        switch task.status {
        case .completed: status = .completed
        case .failed: (status, step) = (.failed, task.errorMessage ?? "")
        case .cancelled: (status, step) = (.interrupted, AgentSessionText.status(.cancelled))
        case .interrupted: status = .interrupted
        case .queued: step = AgentSessionText.status(.queued)
        case .running:
            if let approval = child.approvals.first {
                status = .waiting
                step = AgentSessionText.request(approval, detail: child.detail(of: approval))
                approvalSlot = AgentdSessionFeed.Slot.approval(session: child.id, id: approval.id).id
            } else if case .toolCall(let call)? = steps.last?.kind {
                let shown = AgentToolPresentation(call)
                step = [shown.label, shown.target].filter { !$0.isEmpty }.joined(separator: " ")
            }
        }
    }
}

/// bot 在后台的事经远控给手机看的那一份：只带常驻条上用得到的。
extension RemoteConsoleInfo.Run {
    init(_ run: AgentRun) {
        var approval: String?
        if case .approval(_, let id)? = run.approvalSlot.flatMap(AgentdSessionFeed.Slot.init(id:)) { approval = id }
        self.init(id: run.id, name: String(run.name.prefix(200)), step: String(run.step.prefix(200)), isWaiting: run.status == .waiting,
                  startedAt: run.startedAt, approval: approval, ended: run.status == .failed ? "failed" : run.status == .interrupted ? "stopped" : nil,
                  endedAt: run.status.isActive ? nil : run.completedAt)
    }

    var agentRun: AgentRun {
        AgentRun(id: id, name: name, status: ended == "failed" ? .failed : ended != nil ? .interrupted : isWaiting ? .waiting : .running,
                 step: step, startedAt: startedAt, completedAt: endedAt, approvalSlot: approval)
    }
}
