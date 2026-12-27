import Foundation

/// 总览列什么：一个项目的会话，或者一个 bot 派出的任务；连同它们的子代理、工作流和后台命令。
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
        /// 一个会话里的子代理、工作流、后台命令。
        case run(session: UUID, id: String)
    }

    /// 子代理、工作流、后台命令才有的几样。
    nonisolated struct Run: Equatable, Sendable {
        var kind: AgentRun.Kind
        var status: AgentRun.Status
        /// 在跑的是当前步骤，停下的是结果。
        var detail: String
        var startedAt: Date?
        var completedAt: Date?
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
    var run: Run?
    /// 做完、停下的任务：和结束了的子代理一样归「最近结束」。
    var isEndedTask = false
    /// 归在谁下面（同一组里缩进排）。
    var parentTarget: Target?

    var id: Target { target }
    /// 要用户做决定的、正在跑的不能标。出错停下的可以：不标它会一直占着「等你处理」。子代理、后台命令不用标，旧的自己让位。
    var canResolve: Bool { key != nil && run == nil && (kind == .idle || kind == .failed) }
}

nonisolated struct AgentOverviewGroup: Identifiable, Equatable, Sendable {
    nonisolated enum Kind: String, CaseIterable, Sendable {
        case waiting, running, recent, idle, resolved
    }

    let kind: Kind
    var ids: [AgentOverviewEntry.Target]
    /// 缩进几层；不缩进的不在里面。
    var depths: [AgentOverviewEntry.Target: Int] = [:]

    var id: Kind { kind }
}

nonisolated enum AgentOverviewListing {
    static func kind(of entry: AgentOverviewEntry) -> AgentOverviewGroup.Kind {
        if entry.canResolve, entry.isResolved { return .resolved }
        if let run = entry.run { return run.status == .waiting ? .waiting : run.status == .running ? .running : .recent }
        if entry.isEndedTask, entry.kind == .idle || entry.kind == .failed { return .recent }
        return switch entry.kind {
        case .waiting, .failed: .waiting
        case .running: .running
        case .idle: .idle
        }
    }

    /// 等你处理的有几件。子代理等的那一次批准，它的会话已经算过了。
    static func waiting(_ entries: [AgentOverviewEntry]) -> Int {
        let sessions = Set(entries.filter { $0.run == nil }.map(\.target))
        return entries.count { entry in
            guard kind(of: entry) == .waiting else { return false }
            guard case .run(let session, _) = entry.target else { return true }
            return !sessions.contains(.chat(session))
        }
    }

    /// 空的组不出；组里新的在前，同一刻的照原来的先后。谁派出的在同一组里，就跟在它下面。
    static func groups(_ entries: [AgentOverviewEntry]) -> [AgentOverviewGroup] {
        let byKind = Dictionary(grouping: entries.indices) { kind(of: entries[$0]) }
        return AgentOverviewGroup.Kind.allCases.compactMap { kind in
            guard let mine = byKind[kind] else { return nil }
            let sorted = mine.sorted { a, b in
                let (left, right) = (entries[a].activity ?? .distantPast, entries[b].activity ?? .distantPast)
                return left != right ? left > right : a < b
            }
            let here = Set(mine.map { entries[$0].target })
            let children = Dictionary(grouping: sorted.filter { entries[$0].parentTarget.map(here.contains) == true }) { entries[$0].parentTarget }
            guard !children.isEmpty else { return AgentOverviewGroup(kind: kind, ids: sorted.map { entries[$0].target }) }
            var group = AgentOverviewGroup(kind: kind, ids: []), placed: Set<AgentOverviewEntry.Target> = []
            func place(_ index: Int, depth: Int) {
                let target = entries[index].target
                guard placed.insert(target).inserted else { return }
                group.ids.append(target)
                if depth > 0 { group.depths[target] = min(depth, 2) }
                for child in (children[target] ?? []).reversed() { place(child, depth: depth + 1) } // 先派出的在上。
            }
            for index in sorted where entries[index].parentTarget.map(here.contains) != true { place(index, depth: 0) }
            for index in sorted { place(index, depth: 0) } // 互相指着的，不该有，也别丢。
            return group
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
    /// 不在 `chats` 里的 bot 会话（手机上只有它报过来的几样）。
    func overviewRuns(ofBot id: UUID) -> [AgentRun]
}

extension AgentOverviewSource { func overviewRuns(ofBot id: UUID) -> [AgentRun] { [] } }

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
            entry.isEndedTask = chat.task?.status.isFinished == true && !chat.isBusy
            if !scope.isBot, let task = chat.task {
                entry.parent = placement.parent(of: chat).map(title(of:)) ?? placement.parentRecord(task).flatMap { metadata[$0.path]?.title }
            }
            entries.append(entry)
            entries += Self.runs(of: chat, title: scope.isBot ? nil : entry.title, tool: chat.tool)
        }

        if case .bot(let id, _, _) = scope {
            if let chat = chats.last(where: { $0.botID == id }) { entries += Self.runs(of: chat, title: nil, tool: chat.tool) } else {
                entries += overviewRuns(ofBot: id).map { Self.entry($0, session: id, title: nil, tool: .claude) }
            }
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

    private static func runs(of chat: AgentdSession, title: String?, tool: AgentHistoryTool) -> [AgentOverviewEntry] {
        chat.listedRuns.map { entry($0, session: chat.id, title: title, tool: tool) }
    }

    /// `title`：它所在的会话叫什么；看 bot 时都是同一个，不写。
    private static func entry(_ run: AgentRun, session: UUID, title: String?, tool: AgentHistoryTool) -> AgentOverviewEntry {
        let kind: AgentSessionDigest.Kind = switch run.status { case .waiting: .waiting; case .running: .running; case .failed: .failed; default: .idle }
        var entry = AgentOverviewEntry(target: .run(session: session, id: run.id), title: run.name, tool: tool, kind: kind,
                                       activity: run.status.isActive ? run.startedAt : run.completedAt ?? run.startedAt)
        entry.run = .init(kind: run.kind, status: run.status, detail: AgentOverviewText.detail(run), startedAt: run.startedAt, completedAt: run.completedAt)
        entry.place = AgentOverviewText.kind(run)
        entry.parent = title
        entry.parentTarget = run.parentID.map { .run(session: session, id: $0) } ?? (title == nil ? nil : .chat(session))
        return entry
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
        case .bot(_, let name, _): String(localized: "\(name) 的工作", comment: "会话总览的标题：bot 派出的任务、子代理、工作流和后台命令；参数是 bot 的名字")
        case .project(.directory(let path)): String(localized: "\((path as NSString).lastPathComponent) 的会话", comment: "会话总览的标题；参数是项目名")
        case .project(.unresolved): String(localized: "这个项目的会话", comment: "会话总览的标题：不知道项目叫什么")
        }
    }

    static func empty(_ scope: AgentOverviewScope) -> String {
        scope.isBot ? String(localized: "它派出的任务、子代理、工作流和后台命令会列在这里", comment: "会话总览空着：bot 还没有派活")
            : String(localized: "这个项目的会话，和它们的子代理、后台命令会列在这里", comment: "会话总览空着")
    }

    static func group(_ kind: AgentOverviewGroup.Kind) -> String {
        switch kind {
        case .waiting: String(localized: "等你处理", comment: "会话总览的分组：等批准、等回答、出错")
        case .running: String(localized: "运行中")
        case .recent: String(localized: "最近结束", comment: "会话总览的分组：做完、失败、停止、中断的任务、子代理和后台命令")
        case .idle: String(localized: "空闲")
        case .resolved: String(localized: "已解决", comment: "会话总览的分组：用户标过的")
        }
    }

    static func kind(_ run: AgentRun) -> String {
        switch run.kind {
        case .subagent: String(localized: "子代理")
        case .command: String(localized: "后台命令", comment: "会话总览：一行的类型")
        // 只知道断了、不知道原来是什么的也归这里（`agentd` 重启后从编码工具那里听说的）。
        case .workflow: run.startedAt == nil ? String(localized: "后台任务") : String(localized: "工作流", comment: "会话总览：一行的类型，编码工具自己跑的一串步骤")
        case .task: String(localized: "任务", comment: "会话总览：一行的类型，派给别的会话的")
        }
    }

    static func symbol(_ kind: AgentRun.Kind) -> String {
        switch kind { case .subagent: "person.2"; case .command: "terminal"; case .workflow: "point.3.connected.trianglepath.dotted"; case .task: "arrow.triangle.branch" }
    }

    /// 在跑的：当前步骤；停下的：结果。
    static func detail(_ run: AgentRun) -> String {
        guard !run.status.isActive else { return headline(run.step) }
        let reason = headline(run.step.isEmpty ? run.summary : run.step)
        return switch run.status {
        case .failed: failed(reason)
        case .interrupted: reason.isEmpty ? run.status.label : reason
        default: reason.isEmpty || reason == run.name ? run.status.label : reason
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
