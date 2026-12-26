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
        case task(String)
        case thinking
        /// 用户那句话带的附件；参数是轮次或那条消息的编号。
        case files(String)
        /// 排着的一条下面那一行：插进这一轮、打断、撤回。
        case queued(String)
        /// 计划写好了，照做的按钮。
        case plan

        var id: String {
            switch self {
            case .approval(let session, let id): "chat-approval:\(session.uuidString):\(id)"
            case .task(let id): "chat-task:" + id
            case .thinking: "chat-thinking"
            case .files(let id): "chat-files:" + id
            case .queued(let id): "chat-queued:" + id
            case .plan: "chat-plan"
            }
        }

        init?(id: String) {
            let parts = id.split(separator: ":", maxSplits: 2).map(String.init)
            switch parts.first {
            case "chat-thinking": self = .thinking
            case "chat-plan": self = .plan
            case "chat-files" where parts.count == 2: self = .files(parts[1])
            case "chat-queued" where parts.count == 2: self = .queued(parts[1])
            case "chat-task" where parts.count == 2: self = .task(parts[1])
            case "chat-approval" where parts.count == 3:
                guard let session = UUID(uuidString: parts[1]) else { return nil }
                self = .approval(session: session, id: parts[2])
            default: return nil
            }
        }
    }

    let session: AgentdSession
    @ObservationIgnored var slotView: ((Slot, AgentdSession) -> AnyView)?
    private(set) var hasNewBelow = false
    @ObservationIgnored private(set) var followsTail = true
    @ObservationIgnored private var lastTurnID: String?

    init(session: AgentdSession) { self.session = session }

    var items: [AgentTranscriptItem] {
        let tasks = session.tasks
        var unplaced = Set(tasks.compactMap { $0.task?.id })
        // 「派任务」的那次调用换成任务的卡片；一个任务只放一处。
        func placing(_ items: [AgentTranscriptItem]) -> [AgentTranscriptItem] {
            guard !unplaced.isEmpty else { return items }
            return items.map { item in
                guard case .toolCall(let call) = item.kind, let id = AgentdReport.dispatchedTask(by: call),
                      unplaced.remove(id) != nil else { return item }
                return Self.item(.task(id))
            }
        }
        var items = placing(session.earlier)
        for turn in session.turns {
            items.append(turn.origin.map { AgentdReport.notice(id: turn.id, text: AgentSessionText.notice($0)) } ?? AgentTranscriptItem(id: turn.id, kind: .userText(turn.prompt)))
            if !turn.files.isEmpty { items.append(Self.item(.files(turn.id))) }
            items += Self.adding(turn.steered, to: turn.transcript, placing(turn.transcript.items))
            if let note = turn.note { items.append(AgentTranscriptItem(id: turn.id + ".note", kind: .status(note))) }
        }
        for message in session.queued + session.queueing {
            items += Self.items(of: message)
            items.append(Self.item(.queued(message.id)))
        }
        // 找不到是哪次调用派出的（还没翻到那么早的记录）：没了结的放在最后，不漏掉。
        for case let task? in tasks.map(\.task) where unplaced.contains(task.id) && !(task.status.isFinished && task.isReported) {
            items.append(Self.item(.task(task.id)))
        }
        let waiting = ([session] + tasks).flatMap { owner in
            owner.approvals.map { Self.item(.approval(session: owner.id, id: $0.id)) }
        }
        items += waiting
        if session.hasPlanReady { items.append(Self.item(.plan)) }
        if session.isBusy, session.approvals.isEmpty { items.append(Self.item(.thinking)) }
        return items
    }

    private static func items(of message: AgentdUserMessage) -> [AgentTranscriptItem] {
        [AgentTranscriptItem(id: message.id, kind: .userText(message.prompt))] + (message.files.isEmpty ? [] : [item(.files(message.id))])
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
        case .task(let id)?:
            guard let task = session.tasks.compactMap(\.task).first(where: { $0.id == id }) else { return 0 }
            hasher.combine(task.status)
            hasher.combine(task.errorMessage)
            hasher.combine(task.branch)
        case .queued(let id)?:
            hasher.combine(session.queueing.contains { $0.id == id })
            hasher.combine(session.steering.contains(id))
            hasher.combine(session.canSteer)
        case .files(let id)?:
            hasher.combine(Self.files(id, in: session).map(\.name))
        case .thinking?, .plan?, nil:
            return 0
        }
        return hasher.finalize()
    }
}
