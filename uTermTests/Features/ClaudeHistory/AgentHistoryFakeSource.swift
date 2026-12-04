import Foundation
@testable import uTerm

/// 内存里的假数据源，`tool` 可指定：在测试和界面画廊里看几种工具混排。内容全是手写的。
///
/// 项目放在 `/fake/<工具>/<记录目录名>`，会话文件是 `<项目>/<会话 ID>.jsonl`（只是个路径，不读文件）。
actor AgentHistoryFakeSource: AgentHistorySource {
    struct Session {
        var id: String
        /// 记录目录的名字（Claude Code 是工作目录换出来的那个）。
        var projectID: String
        /// 数据源放在项目上的真实工作目录（Codex 这类直接有；Claude Code 没有，为 nil）。
        var projectDirectory: String?
        /// 会话信息里「该在哪个目录继续」。
        var resumeDirectory: String?
        var title: String?
        var modifiedAt: Date
        var size: UInt64 = 18 * 1024
        var branch: String? = "main"
        var isListed = true
        var items: [AgentTranscriptItem] = []
        /// 搜索时报的命中。
        var hits: [AgentHistorySearchHit] = []
        /// 后来接着在哪一份里往下聊（会话 ID，见 `AgentHistorySessionMetadata.continuedIn`）。
        var continuedIn: String?
        /// 最后一条消息的时间（信息里的 `lastActivity`）；nil = 同修改时间。
        var lastMessageAt: Date?
    }

    nonisolated let tool: AgentHistoryTool
    nonisolated let supportsSearch: Bool
    /// 能不能在终端里继续 / 新开（不能的工具数据源返回 nil）。
    nonisolated let resumable: Bool
    nonisolated let startsSessions: Bool
    /// 继续 / 新开时 `cd` 之后跑的命令；nil = 工具名（`claude resume a` 这种，只是字符串）。起真 shell 的用例换成一条
    /// 不需要装任何编码工具的命令。
    nonisolated let command: String?
    nonisolated let supportsDelete: Bool
    /// 删掉的会话（按先后）。
    private(set) var deleted: [String] = []
    private var deleteError: (any Error)?
    func setDeleteError(_ error: (any Error)?) { deleteError = error }
    nonisolated let supportsRename: Bool
    /// 改过的名字（会话 ID、新名字，按先后）。
    private(set) var renames: [String] = []
    private var renameError: (any Error)?
    func setRenameError(_ error: (any Error)?) { renameError = error }

    private var sessionList: [Session]
    private var projectsError: (any Error)?
    private var searchError: (any Error)?
    /// 搜索时交给它的会话（按调用的先后）。
    private(set) var searchedPaths: [[String]] = []
    private(set) var metadataReads = 0

    init(tool: AgentHistoryTool, sessions: [Session], supportsSearch: Bool = true, resumable: Bool = true,
         startsSessions: Bool = true, projectsError: (any Error)? = nil, searchError: (any Error)? = nil,
         command: String? = nil, supportsDelete: Bool = true, supportsRename: Bool = true) {
        self.command = command
        self.supportsRename = supportsRename
        self.supportsDelete = supportsDelete
        self.tool = tool
        sessionList = sessions
        self.supportsSearch = supportsSearch
        self.resumable = resumable
        self.startsSessions = startsSessions
        self.projectsError = projectsError
        self.searchError = searchError
    }

    nonisolated func projectPath(_ id: String) -> String { "/fake/\(tool.rawValue)/\(id)" }
    nonisolated func sessionPath(_ session: Session) -> String { projectPath(session.projectID) + "/\(session.id).jsonl" }

    func setProjectsError(_ error: (any Error)?) { projectsError = error }

    /// 状态栏转接存下的数据（账号额度）；nil = 没有。
    private var statusLine: AgentStatusLineSnapshot?
    func setStatusLine(_ snapshot: AgentStatusLineSnapshot?) { statusLine = snapshot }
    func statusLineSnapshot() async -> AgentStatusLineSnapshot? { statusLine }

    /// 列项目前先等这么久（几种工具列完的先后跟注册的顺序不一样）。
    private var projectsDelay: Duration?
    func setProjectsDelay(_ delay: Duration?) { projectsDelay = delay }

    /// 列这些项目（记录目录名）时失败（断线、辅助程序重启）：`allSessions` 跳过它们，`listAllSessions` 报出来。
    private var failingProjects: Set<String> = []
    func setFailingProjects(_ ids: Set<String>) { failingProjects = ids }

    /// 读这些会话的信息时一直等着（读得很慢的记录），直到 `releaseMetadata`。
    private var heldMetadata: Set<String> = []
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    func holdMetadata(_ ids: Set<String>) { heldMetadata = ids }
    func releaseMetadata() {
        heldMetadata = []
        for waiter in heldWaiters { waiter.resume() }
        heldWaiters = []
    }

    /// 改一份记录（会话还开着、又写了几行）：大小、修改时间跟着变。
    func update(_ id: String, _ change: @Sendable (inout Session) -> Void) {
        guard let index = sessionList.firstIndex(where: { $0.id == id }) else { return }
        change(&sessionList[index])
    }

    /// 后来才出现的记录（Code 标签页里新开的会话写出了记录文件）。
    func add(_ session: Session) { sessionList.append(session) }
    /// 别的设备删掉了这份记录（主机上的文件没了，这一端的列表不知道）。
    func removeElsewhere(_ id: String) { sessionList.removeAll { $0.id == id } }
    /// 把会话倒过来存：同一时刻的几份会话，列出来的先后跟着变（像真的数据源那样取决于各项目列完的先后）。
    func reverseStorageOrder() { sessionList.reverse() }

    private func makeProject(_ id: String) -> AgentHistoryProject {
        let members = sessionList.filter { $0.projectID == id }
        return AgentHistoryProject(id: id, path: projectPath(id), modifiedAt: members.map(\.modifiedAt).max(),
                                   directory: members.first?.projectDirectory, tool: tool)
    }

    /// 列过几次项目。
    private(set) var projectsCalls = 0

    func projects() async throws -> [AgentHistoryProject] {
        projectsCalls += 1
        if let projectsDelay { try? await Task.sleep(for: projectsDelay) }
        if let projectsError { throw projectsError }
        var seen: Set<String> = []
        return sessionList.map(\.projectID).filter { seen.insert($0).inserted }.map(makeProject)
            .sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
    }

    func project(containing directory: String, among projects: [AgentHistoryProject]) -> AgentHistoryProject? {
        for candidate in ClaudeProjectPath.lineage(of: directory) {
            if let hit = projects.first(where: { $0.directory == candidate }) { return hit }
        }
        return nil
    }

    private func file(_ session: Session) -> AgentHistorySessionFile {
        AgentHistorySessionFile(sessionID: session.id, project: makeProject(session.projectID), path: sessionPath(session),
                                size: session.size, modifiedAt: session.modifiedAt)
    }

    func sessions(in project: AgentHistoryProject) async throws -> [AgentHistorySessionFile] {
        sessionList.filter { $0.projectID == project.id }.map(file).sorted { $0.modifiedAt > $1.modifiedAt }
    }

    func allSessions(in projects: [AgentHistoryProject]) async -> [AgentHistorySessionFile] {
        await listAllSessions(in: projects).files
    }

    func listAllSessions(in projects: [AgentHistoryProject]) async -> AgentHistorySessionListing {
        let ids = Set(projects.map(\.id)).subtracting(failingProjects)
        let files = sessionList.filter { ids.contains($0.projectID) }.map(file).sorted { $0.modifiedAt > $1.modifiedAt }
        let failed = projects.filter { failingProjects.contains($0.id) }.map(AgentHistoryProjectKey.init)
        return AgentHistorySessionListing(files: files, failedProjects: Set(failed))
    }

    private func session(at path: String) -> Session? {
        sessionList.first { sessionPath($0) == path }
    }

    func metadata(for file: AgentHistorySessionFile) async throws -> AgentHistorySessionMetadata {
        metadataReads += 1
        if let held = session(at: file.path), heldMetadata.contains(held.id) {
            await withCheckedContinuation { heldWaiters.append($0) }
        }
        guard let session = session(at: file.path) else { throw AgentHistoryFakeError.missing }
        return AgentHistorySessionMetadata(title: session.title, isListed: session.isListed,
                                           lastDirectory: session.resumeDirectory, resumeDirectory: session.resumeDirectory,
                                           gitBranch: session.branch, lastActivity: session.lastMessageAt ?? session.modifiedAt,
                                           continuedIn: session.continuedIn)
    }

    nonisolated func transcript(for file: AgentHistorySessionFile) -> any AgentTranscriptPaging {
        AgentHistoryFakePager(source: self, path: file.path)
    }

    nonisolated func transcript(for file: AgentHistorySessionFile, around anchor: AgentTranscriptAnchor) -> any AgentTranscriptPaging {
        AgentHistoryFakePager(source: self, path: file.path)
    }

    func items(at path: String) -> [AgentTranscriptItem] { session(at: path)?.items ?? [] }

    func delete(_ file: AgentHistorySessionFile) async throws {
        guard supportsDelete else { throw AgentHistoryDeleteError.unsupported }
        if let deleteError { throw deleteError }
        sessionList.removeAll { sessionPath($0) == file.path }
        deleted.append(file.sessionID)
    }

    func rename(_ file: AgentHistorySessionFile, to title: String) async throws {
        guard supportsRename else { throw AgentHistoryDeleteError.renameUnsupported }
        if let renameError { throw renameError }
        guard let index = sessionList.firstIndex(where: { sessionPath($0) == file.path }) else {
            throw AgentHistoryFakeError.missing
        }
        sessionList[index].title = title
        renames.append("\(file.sessionID)=\(title)")
    }

    func search(_ query: AgentHistorySearchQuery, in files: [AgentHistorySessionFile], limits: AgentHistorySearchLimits,
                // 测试 target 没开 Approachable Concurrency，协议里的类型（App 里默认 nonsending）要写明。
                onEvent: nonisolated(nonsending) @escaping @Sendable (AgentHistorySearchEvent) async -> Void) async throws {
        searchedPaths.append(files.map(\.path))
        if let searchError { throw searchError }
        var total = 0
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            await onEvent(.progress(searched: index + 1, total: files.count))
            guard let session = session(at: file.path), !session.hits.isEmpty else { continue }
            let shown = Array(session.hits.prefix(limits.hitsPerSession))
            let metadata = try await metadata(for: file)
            await onEvent(.session(AgentHistorySearchSession(file: file, metadata: metadata, hits: shown,
                                                             hasMoreHits: session.hits.count > shown.count)))
            total += shown.count
            if total >= limits.totalHits {
                await onEvent(.finished(truncated: true))
                return
            }
        }
        await onEvent(.finished(truncated: false))
    }

    nonisolated func subagentTranscript(for subagent: AgentSubagentFile) -> any AgentTranscriptPaging {
        AgentHistoryFakePager(source: self, path: subagent.path)
    }

    func subagents(of target: AgentTranscriptTarget) async throws -> [AgentSubagentFile] { [] }

    // MARK: 主机上正在运行的会话

    /// 主机上此刻在跑的会话（`liveSessions` 照它回）；`liveError` 不为 nil 时抛它（断线）。
    private var live: [AgentLiveSession] = []
    private var liveError: (any Error)?
    /// 读过几次。
    private(set) var liveReads = 0
    func setLiveSessions(_ sessions: [AgentLiveSession]) { live = sessions }
    func setLiveError(_ error: (any Error)?) { liveError = error }

    /// 一个在跑的会话（这种工具的，进程号随便给）。
    nonisolated func liveSession(_ id: String, _ state: AgentLiveSession.State) -> AgentLiveSession {
        AgentLiveSession(tool: tool, sessionID: id, pid: 100, directory: nil, state: state)
    }

    func liveSessions() async throws -> [AgentLiveSession] {
        liveReads += 1
        if let liveError { throw liveError }
        return live
    }

    func info(of subagent: AgentSubagentFile) async -> AgentSubagentInfo? { nil }

    nonisolated func resumeCommand(sessionID: String, directory: String) -> String? {
        guard resumable, let quoted = ClaudeResumeCommand.quotedDirectory(directory) else { return nil }
        return "cd -- \(quoted) && " + (command ?? "\(tool.rawValue) resume \(sessionID)")
    }

    nonisolated func newSessionCommand(directory: String) -> String? {
        guard startsSessions, let quoted = ClaudeResumeCommand.quotedDirectory(directory) else { return nil }
        // 引号同真的数据源：起真 shell 的用例用带单引号的目录名。
        return "cd -- \(quoted) && " + (command ?? tool.rawValue)
    }

    /// 同真的数据源：只有 Claude 收 `--session-id`；换了命令的（起真 shell 的用例）不带，照旧事后对记录。
    nonisolated func newSessionCommand(directory: String, sessionID: String) -> String? {
        guard tool == .claude, command == nil, let plain = newSessionCommand(directory: directory) else { return nil }
        return plain + " --session-id \(sessionID)"
    }

    // MARK: 手写的条目

    static func turn(_ id: String, ask: String, answer: String, at date: Date) -> [AgentTranscriptItem] {
        [AgentTranscriptItem(id: "\(id).u", kind: .userText(ask), timestamp: date.addingTimeInterval(-60)),
         AgentTranscriptItem(id: "\(id).a", kind: .assistantText(answer), timestamp: date)]
    }

    static func hit(_ id: String, before: String, match: String, after: String, role: AgentTranscriptItem.Role = .user) -> AgentHistorySearchHit {
        AgentHistorySearchHit(itemID: id, role: role, snippet: AgentHistorySnippet(before: before, match: match, after: after),
                              timestamp: nil, anchor: AgentTranscriptAnchor(lineOffset: 0, lineLength: 1))
    }
}

nonisolated enum AgentHistoryFakeError: Error, LocalizedError {
    case missing
    case offline

    var errorDescription: String? {
        switch self {
        case .missing: return "没有这份记录"
        case .offline: return "连接已断开"
        }
    }
}

/// 一页就读完的假对话。读过之后记录又长了（`AgentHistoryFakeSource.update` 往后加了条目），`loadNewer` 读到新加的。
actor AgentHistoryFakePager: AgentTranscriptPaging {
    let source: AgentHistoryFakeSource
    let path: String
    /// 已经交出去几条；第一页还没读过为 nil。
    private var delivered: Int?

    init(source: AgentHistoryFakeSource, path: String) {
        self.source = source
        self.path = path
    }

    func loadPrevious() async throws -> (items: [AgentTranscriptItem], reachedStart: Bool) {
        guard delivered == nil else { return ([], true) }
        let items = await source.items(at: path)
        delivered = items.count
        return (items, true)
    }

    func loadNewer() async throws -> AgentTranscriptGrowth {
        guard let delivered else { return .unchanged }
        let items = await source.items(at: path)
        guard items.count > delivered else { return .unchanged }
        self.delivered = items.count
        return .appended(Array(items[delivered...]), hasMore: false)
    }
}
