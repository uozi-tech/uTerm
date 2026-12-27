import Observation

/// 从正在聊着的会话里点开的子代理记录：盖在上面看，关掉回到原处。
@MainActor
@Observable
final class AgentRunRecord {
    var shown: AgentTranscriptModel?
    @ObservationIgnored private var opening: Task<Void, Never>?

    func open(_ run: AgentRun, of session: AgentdSession, in history: AgentHistoryModel?) {
        guard let history, let sessionID = session.nativeSessionID else { return }
        opening?.cancel()
        opening = Task {
            guard let record = await history.subagentRecord(of: sessionID, agentID: run.id), !Task.isCancelled else { return }
            record.setFollowing(true)
            shown = record
        }
    }

    func close() {
        shown?.setFollowing(false)
        shown = nil
    }

    /// 点一个子代理、任务能做什么。`select`：打开任务自己的会话。
    func actions(for session: AgentdSession, history: AgentHistoryModel?, control: AgentTranscriptMetalControl?,
                 select: @escaping @MainActor (AgentdSession) -> Void) -> AgentRunActions {
        AgentRunActions(record: { [weak self, weak session] run in
            guard let session else { return nil }
            switch run.kind {
            case .task:
                guard let child = session.tasks.first(where: { $0.task?.id == run.id }) else { return nil }
                return { select(child) }
            case .subagent where session.tool == .claude && history != nil && session.nativeSessionID != nil:
                return { self?.open(run, of: session, in: history) }
            case .subagent, .command, .workflow:
                return nil
            }
        }, reveal: { [weak control] slot in control?.reveal(itemID: slot) })
    }
}
