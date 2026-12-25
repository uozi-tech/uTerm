import Foundation
import Observation
import SwiftUI

/// 一个聊天（`AgentdSession`）画成一个 Metal 文档时的数据源：续接之前的记录、每一轮的话与工具调用是文档里的内容，
/// 等用户点头的事和「思考中」是嵌在末尾的槽（里面画什么由平台给，`slotView`）。
@MainActor
@Observable
final class AgentdSessionFeed: AgentTranscriptChatFeed {
    nonisolated enum Slot: Hashable, Sendable {
        case approval(String)
        case thinking

        var id: String {
            switch self {
            case .approval(let id): return "chat-approval:" + id
            case .thinking: return "chat-thinking"
            }
        }

        init?(id: String) {
            if id == "chat-thinking" { self = .thinking }
            else if id.hasPrefix("chat-approval:") { self = .approval(String(id.dropFirst(14))) }
            else { return nil }
        }
    }

    let session: AgentdSession
    @ObservationIgnored var slotView: ((Slot, AgentdSession) -> AnyView)?
    private(set) var hasNewBelow = false
    @ObservationIgnored private(set) var followsTail = true
    @ObservationIgnored private var lastTurnID: String?

    init(session: AgentdSession) { self.session = session }

    var items: [AgentTranscriptItem] {
        var items = session.earlier
        for turn in session.turns {
            items.append(AgentTranscriptItem(id: turn.id, kind: .userText(turn.prompt)))
            items += turn.transcript.items
            if let note = turn.note { items.append(AgentTranscriptItem(id: turn.id + ".note", kind: .status(note))) }
        }
        for approval in session.approvals { items.append(Self.item(.approval(approval.id))) }
        if session.isBusy, session.approvals.isEmpty { items.append(Self.item(.thinking)) }
        return items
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

    /// 自己发了一句：不管翻到哪里都回到底部。
    func itemsWillChange() {
        guard let last = session.turns.last?.id, last != lastTurnID else { return }
        lastTurnID = last
        followsTail = true
        guard hasNewBelow else { return }
        Task { @MainActor [weak self] in
            guard let self, self.followsTail else { return }
            self.hasNewBelow = false
        }
    }

    func slotContent(_ id: String) -> AnyView? { Slot(id: id).flatMap { slotView?($0, session) } }

    func slotVersion(_ id: String) -> Int {
        guard case .approval(let approvalID)? = Slot(id: id),
              let approval = session.approvals.first(where: { $0.id == approvalID }) else { return 0 }
        return session.detail(of: approval).count
    }
}
