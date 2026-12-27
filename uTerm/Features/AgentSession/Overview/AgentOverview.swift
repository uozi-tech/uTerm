import Foundation

/// 总览列哪些会话：一个项目的，或者一个 bot 派出的任务。
nonisolated enum AgentOverviewScope: Hashable, Sendable {
    case project(AgentHistoryListing.ProjectKey)
    /// `sessionIDs`：bot 用过的会话，`agentd` 重启过之后按它认任务。
    case bot(id: UUID, name: String, sessionIDs: Set<String>)

    var isBot: Bool { if case .bot = self { true } else { false } }

    /// 换了名字、bot 又开了新会话的还是同一个。
    var id: String {
        switch self {
        case .project(.directory(let path)): "project:" + path
        case .project(.unresolved(let tool, let name)): "project?\(tool.rawValue):\(name)"
        case .bot(let id, _, _): "bot:" + id.uuidString
        }
    }
}

nonisolated struct AgentOverviewEntry: Identifiable, Equatable, Sendable {
    nonisolated enum Target: Hashable, Sendable {
        case chat(UUID)
        /// 历史记录的路径。
        case record(String)
    }

    let target: Target
    /// 「看过」「已解决」按它记；还没有会话 ID 的新会话为 nil。
    var key: String?
    var title: String
    var tool: AgentHistoryTool
    var kind = AgentSessionDigest.Kind.idle
    /// 最后有动静的时间：行上写的、组里的先后都是它。
    var activity: Date?
    /// 最后一次做完的时间；只有 `agentd` 里的会话知道。
    var resultAt: Date?
    /// 在哪个项目、哪个分支。
    var place = ""
    /// 派出它的会话的标题。
    var parent: String?
    var isUnread = false
    var isResolved = false

    var id: Target { target }
    /// 要用户做决定的、正在跑的不能标。出错停下的可以：不标它会一直占着「等你处理」。
    var canResolve: Bool { key != nil && (kind == .idle || kind == .failed) }
}

nonisolated struct AgentOverviewGroup: Identifiable, Equatable, Sendable {
    nonisolated enum Kind: String, CaseIterable, Sendable {
        case waiting, running, idle, resolved
    }

    let kind: Kind
    var ids: [AgentOverviewEntry.Target]

    var id: Kind { kind }
}

nonisolated enum AgentOverviewListing {
    static func kind(of entry: AgentOverviewEntry) -> AgentOverviewGroup.Kind {
        if entry.canResolve, entry.isResolved { return .resolved }
        return switch entry.kind {
        case .waiting, .failed: .waiting
        case .running: .running
        case .idle: .idle
        }
    }

    /// 空的组不出；组里新的在前，同一刻的照原来的先后。
    static func groups(_ entries: [AgentOverviewEntry]) -> [AgentOverviewGroup] {
        let byKind = Dictionary(grouping: entries.indices) { kind(of: entries[$0]) }
        return AgentOverviewGroup.Kind.allCases.compactMap { kind in
            guard let mine = byKind[kind] else { return nil }
            let sorted = mine.sorted { a, b in
                let (left, right) = (entries[a].activity ?? .distantPast, entries[b].activity ?? .distantPast)
                return left != right ? left > right : a < b
            }
            return AgentOverviewGroup(kind: kind, ids: sorted.map { entries[$0].target })
        }
    }
}

/// 能给总览列会话的：Mac 的 Code 窗口、手机的 Code 页。
@MainActor
protocol AgentOverviewSource: AnyObject {
    var chats: [AgentdSession] { get }
    var chatPlacement: AgentChatPlacement { get }
    var overviewHistory: AgentHistoryModel? { get }
    func record(of chat: AgentdSession) -> AgentHistorySessionFile?
    func title(of chat: AgentdSession) -> String
}

extension AgentOverviewSource {
    var overviewMarks: AgentOverviewMarks? { overviewHistory?.overviewMarks }

    func overviewKey(of chat: AgentdSession) -> String? {
        if let native = chat.nativeSessionID { return AgentHistoryPinKey(tool: chat.tool, sessionID: native).stored }
        return chat.task.map { "task:" + $0.id }
    }

    /// 这个会话在哪个范围里看：bot 派出的任务归 bot，别的归项目。
    func overviewScope(of chat: AgentdSession, bots: [(id: UUID, name: String, sessionIDs: Set<String>)]) -> AgentOverviewScope? {
        if chat.task != nil, let bot = bots.first(where: { isTask(chat, of: $0.id, sessionIDs: $0.sessionIDs) }) {
            return .bot(id: bot.id, name: bot.name, sessionIDs: bot.sessionIDs)
        }
        return Self.project(of: chat).map { .project(.directory($0)) }
    }

    func overviewScope(of file: AgentHistorySessionFile) -> AgentOverviewScope {
        .project(AgentHistoryListing.projectKey(file, metadata: overviewHistory?.metadata[file.path]))
    }

    /// 不读 `turns`：出字时不重算。
    func overviewEntries(in scope: AgentOverviewScope) -> [AgentOverviewEntry] {
        let placement = chatPlacement, marks = overviewMarks, history = overviewHistory
        let metadata = history?.metadata ?? [:]
        var entries: [AgentOverviewEntry] = [], covered: Set<String> = []

        for chat in chats {
            switch scope {
            case .bot(let id, _, let sessionIDs):
                guard isTask(chat, of: id, sessionIDs: sessionIDs) else { continue }
            case .project(let key):
                guard chat.botID == nil, !placement.isBotTask(chat), let mine = Self.project(of: chat), key == .directory(mine) else { continue }
                // 刚点了「＋」、什么都没说的不列。
                guard chat.remoteID != nil || chat.nativeSessionID != nil || chat.title != nil else { continue }
            }
            let file = record(of: chat), info = file.flatMap { metadata[$0.path] }, status = chat.digest.status
            if let file { covered.insert(file.path) }
            let folder = ((chat.task?.directory ?? chat.directory) as NSString).lastPathComponent
            var entry = AgentOverviewEntry(target: .chat(chat.id), key: overviewKey(of: chat), title: title(of: chat), tool: chat.tool, kind: status.kind,
                                           activity: status.since ?? file.flatMap { history?.recordedActivity(of: $0) }, resultAt: status.resultAt,
                                           place: [folder, chat.task?.branch ?? info?.gitBranch].compactMap(\.self).joined(separator: " · "))
            if !scope.isBot, let task = chat.task {
                entry.parent = placement.parent(of: chat).map(title(of:)) ?? placement.parentRecord(task).flatMap { metadata[$0.path]?.title }
            }
            entries.append(entry)
        }

        if case .project(let key) = scope, let history {
            let statuses = history.listSnapshot.hostRunStatuses
            for file in history.listSnapshot.allEligibleOrdered where !covered.contains(file.path) && Self.isIn(key, file, metadata[file.path]) {
                let info = metadata[file.path]
                let folder = (info?.lastDirectory ?? file.project.directory).map { ($0 as NSString).lastPathComponent } ?? AgentHistoryText.projectName(file.project)
                entries.append(AgentOverviewEntry(target: .record(file.path), key: AgentHistoryPinKey(file).stored,
                                                  title: AgentHistoryText.sessionTitle(file, metadata: info), tool: file.tool,
                                                  kind: statuses[file.path].map(Self.kind) ?? .idle, activity: history.recordedActivity(of: file),
                                                  place: [folder, info?.gitBranch].compactMap(\.self).joined(separator: " · ")))
            }
        }

        guard let marks else { return entries }
        for index in entries.indices {
            guard let key = entries[index].key else { continue }
            entries[index].isUnread = entries[index].kind == .idle && marks.isUnread(key, resultAt: entries[index].resultAt)
            entries[index].isResolved = marks.isResolved(key, activity: entries[index].activity)
        }
        return entries
    }

    /// 这个项目里还没读到标题的记录，新的在前。只读记录末尾一小块（同侧栏），不读完整的。
    func unreadRecords(in scope: AgentOverviewScope) -> [AgentHistorySessionFile] {
        guard case .project(let key) = scope, let history = overviewHistory else { return [] }
        return history.files.filter { history.metadata[$0.path] == nil && Self.isIn(key, $0, nil) }
    }

    private func isTask(_ chat: AgentdSession, of bot: UUID, sessionIDs: Set<String>) -> Bool {
        guard let task = chat.task else { return false }
        if let parent = task.parentNativeSessionID, sessionIDs.contains(parent) { return true }
        return chats.contains { $0.botID == bot && $0.remoteID == task.parentSessionID }
    }

    /// 任务按派活时的目录算，不按 worktree 的位置（同侧栏）。
    private static func project(of chat: AgentdSession) -> String? {
        ClaudeProjectPath.normalized(chat.task?.directory ?? chat.directory)
    }

    private static func isIn(_ key: AgentHistoryListing.ProjectKey, _ file: AgentHistorySessionFile, _ metadata: AgentHistorySessionMetadata?) -> Bool {
        let mine = AgentHistoryListing.projectKey(file, metadata: metadata)
        if mine == key { return true }
        // Claude Code 的目录名换不回路径，换算过去对得上就是（同 `projectGroups`）。
        if case .unresolved(.claude, let name) = mine, case .directory(let directory) = key { return name == ClaudeProjectPath.encode(directory) }
        return false
    }

    private static func kind(_ status: CodeRunStatus) -> AgentSessionDigest.Kind {
        switch AgentHistoryRunIndicator(status) {
        case .working: .running
        case .needsInput: .waiting
        case .error: .failed
        case .none: .idle
        }
    }
}

/// 总览里的字。
enum AgentOverviewText {
    static var title: String { String(localized: "会话总览", comment: "Code 顶栏右上角的开关：列出这个项目的会话、bot 派出的任务") }
    static var planReady: String { String(localized: "计划写好了，等你看", comment: "会话总览的一行：一句话进展") }
    static func asks(_ question: String) -> String { String(localized: "问你：\(headline(question))", comment: "会话总览的一行：Agent 提了问题，等用户回答") }
    static func asksApproval(_ request: String) -> String { String(localized: "等审批：\(request)", comment: "对话：子代理停下来等用户批准；参数是要做什么") }
    static func failed(_ reason: String) -> String {
        reason.isEmpty ? String(localized: "出错") : String(localized: "出错：\(headline(reason))", comment: "会话总览的一行：最后一轮出错停下；参数是原因")
    }
    static func subagents(_ count: Int) -> String { String(localized: "\(count) 个子代理", comment: "会话总览的一行：正在跑几个子代理，接在当前步骤后面") }
    static func dispatched(by parent: String) -> String { String(localized: "「\(parent)」派出", comment: "会话总览的一行：这个任务是哪个会话派出的") }
    static func files(_ count: Int) -> String { String(localized: "\(count) 个文件", comment: "会话总览的一行：改了几个文件") }

    static func scope(_ scope: AgentOverviewScope) -> String {
        switch scope {
        case .bot(_, let name, _): String(localized: "\(name) 派出的任务", comment: "会话总览的标题；参数是 bot 的名字")
        case .project(.directory(let path)): String(localized: "\((path as NSString).lastPathComponent) 的会话", comment: "会话总览的标题；参数是项目名")
        case .project(.unresolved): String(localized: "这个项目的会话", comment: "会话总览的标题：不知道项目叫什么")
        }
    }

    static func empty(_ scope: AgentOverviewScope) -> String {
        scope.isBot ? String(localized: "还没有派出任务", comment: "会话总览空着：bot 没派过任务")
            : String(localized: "这个项目还没有会话", comment: "会话总览空着")
    }

    static func group(_ kind: AgentOverviewGroup.Kind) -> String {
        switch kind {
        case .waiting: String(localized: "等你处理", comment: "会话总览的分组：等批准、等回答、出错")
        case .running: String(localized: "运行中")
        case .idle: String(localized: "空闲")
        case .resolved: String(localized: "已解决", comment: "会话总览的分组：用户标过的")
        }
    }

    static var openBeside: String { String(localized: "在右侧打开", comment: "对话：子代理、任务那一行点了做什么（读屏）；也是右键菜单里的一项") }
    static var resolve: String { String(localized: "标为已解决", comment: "会话总览：把一个空闲的会话收进「已解决」") }
    static var unresolve: String { String(localized: "取消已解决", comment: "会话总览：从「已解决」里拿出来") }
    static var unread: String { String(localized: "有新结果", comment: "会话总览：做完了还没看过") }
    static var more: String { String(localized: "显示更多") }

    /// 一段话的第一句能看的：跳过空行和标题、列表的记号。
    static func headline(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#>*-` ").union(.whitespaces)) }.first { !$0.isEmpty } ?? ""
        return ClaudeSessionScan.singleLine(line.replacing("**", with: "").replacing("`", with: ""), limit: 120)
    }
}
