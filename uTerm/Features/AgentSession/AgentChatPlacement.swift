import Foundation

/// 经 `agentd` 跑的会话在 Code 的列表里放哪。两端共用。
@MainActor
struct AgentChatPlacement {
    let chats: [AgentdSession]
    /// bot 用过的会话（编码工具的会话 ID）。
    let botSessionIDs: Set<String>
    /// 派出这个任务的会话的记录，列表里有才给。
    let parentRecord: (AgentdTask) -> AgentHistorySessionFile?

    /// 自己占一行的：主会话、普通会话，和找不到主会话的任务（主会话的记录删掉了、还没列到）。bot 和它派出的任务另有一组。
    var topLevel: [AgentdSession] {
        let placed = Set(chats.filter { $0.task == nil }.flatMap(\.tasks).map(\.id))
        return chats.filter { chat in
            guard chat.botID == nil, !isBotTask(chat) else { return false }
            guard let task = chat.task else { return true }
            return !placed.contains(chat.id) && parentRecord(task) == nil
        }
    }

    func isBotTask(_ chat: AgentdSession) -> Bool {
        guard let task = chat.task else { return false }
        if let parent = task.parentNativeSessionID, botSessionIDs.contains(parent) { return true }
        return chats.contains { $0.botID != nil && $0.remoteID == task.parentSessionID }
    }

    /// 派出的任务自己的会话 ID：它们在主会话下面，不在历史里另占一行。
    var taskSessionIDs: Set<String> {
        let topLevel = Set(topLevel.map(\.id))
        return Set(chats.filter { $0.task != nil && !topLevel.contains($0.id) }.compactMap(\.nativeSessionID))
    }

    /// 派出的任务放在主会话那一行下面；主会话没在 `agentd` 里的（重启过），放在它的记录下面。
    func tasks(under chat: UUID?, record path: String?) -> [AgentdSession] {
        let tasks = chats.filter { $0.task != nil && !isBotTask($0) }
        if let chat, let parent = chats.first(where: { $0.id == chat }) {
            let mine = parent.tasks
            return tasks.filter { task in mine.contains { $0 === task } }
        }
        guard let path else { return [] }
        return tasks.filter { chat in parent(of: chat) == nil && chat.task.flatMap(parentRecord)?.path == path }
    }

    func parent(of chat: AgentdSession) -> AgentdSession? {
        chat.task == nil ? nil : chats.first { $0.task == nil && $0.tasks.contains { $0 === chat } }
    }
}

extension AgentdHost {
    /// 续接那台 Mac 上的一份记录，说第一句话。能不能续接由那台 Mac 查（`AgentdRelay`），它不让就抛，什么都不留下。
    func resumeRemotely(_ file: AgentHistorySessionFile, in directory: String, title: String, paging: (any AgentTranscriptPaging)?,
                        prompt: String, files: [AgentdDraftFile] = [], options: AgentdTurnOptions, ignoringSuspicion: Bool = false) async throws -> AgentdSession {
        let chat = makeSession(tool: file.tool, directory: directory, title: title, resuming: file.sessionID, paging: paging)
        _ = writers.claim(.init(AgentHistoryPinKey(file)), for: chat.id)
        chat.options = options
        chat.ignoresSuspectedUse = ignoringSuspicion
        do { try await chat.submit(prompt, files: files) } catch {
            close(chat)
            throw error
        }
        return chat
    }
}

extension AgentdSession {
    /// 侧栏那一行上的状态，和终端里跑的同一套标记。
    var runStatus: CodeRunStatus {
        let isBlocked = !approvals.isEmpty
        let state: ProgramState = isBlocked ? .blocked : isBusy ? .working : turns.last?.note?.isError == true ? .error : .idle
        return .program(ProgramStatusRecord(state: state, kind: isBlocked ? .permission : nil))
    }
}

extension AgentSessionWriters.Key {
    init(_ key: AgentHistoryPinKey) { self.init(tool: key.tool, sessionID: key.sessionID.lowercased()) }
}

/// 回答 Agent 的提问时选了什么、写了什么。
struct AgentdQuestionDraft {
    private(set) var selected: [String: Set<String>] = [:]
    private(set) var written: [String: String] = [:]

    func isSelected(_ label: String, for question: AgentdApproval.Question) -> Bool { selected[question.id]?.contains(label) == true }

    mutating func choose(_ label: String, for question: AgentdApproval.Question) {
        guard question.allowsMultiple else {
            selected[question.id] = [label]
            written[question.id] = nil
            return
        }
        selected[question.id, default: []].formSymmetricDifference([label])
    }

    /// 单选的自己写了就不算选了别的。
    mutating func write(_ text: String, for question: AgentdApproval.Question) {
        written[question.id] = text
        if !question.allowsMultiple, !text.isEmpty { selected[question.id] = nil }
    }

    func answers(to questions: [AgentdApproval.Question]) -> [String: [String]] {
        AgentdApproval.answers(to: questions, selected: selected, written: written)
    }
}
