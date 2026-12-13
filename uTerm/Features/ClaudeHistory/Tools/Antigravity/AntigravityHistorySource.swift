import Foundation
import Synchronization

/// 一台主机上 Antigravity 的历史会话，经任意 `SFTPProviding` 只读地访问。
///
/// 两个数据目录，记录格式相同：
/// - `~/.gemini/antigravity`：桌面版。会话没法在终端里继续（`agentapi` 只是给 Agent 用的接口，要桌面版开着）。
/// - `~/.gemini/antigravity-cli`：命令行 `agy`。能 `agy --conversation <会话 ID>` 接着用（公开文档的写法）。
///
/// 每个会话一个目录 `brain/<会话 ID>/`，对话在 `.system_generated/logs/transcript_full.jsonl`（一行一步、只往后追加；
/// 旁边的 `chunks/` 是同一份按 100 KB 切开的副本，不用读）。会话属于哪个工作区、标题，`brain/` 里都没有，
/// 要问 `AntigravityConversationIndex`（数据目录里的 SQLite）；问不到时标题取第一句你说的话（或 `annotations/` 里的），
/// 会话都归到「没有工作区」那一组（`noWorkspaceProjectID`）。
///
/// 项目 = 工作区目录：几个数据目录里同一个工作区的会话并在一组。
actor AntigravityHistorySource: AgentHistorySource {
    nonisolated var tool: AgentHistoryTool { .antigravity }

    /// 数据目录是哪个入口写的。
    nonisolated enum Origin: Sendable, Equatable {
        case app, cli
    }

    nonisolated struct DataRoot: Sendable, Equatable {
        /// 相对主目录。
        let relativePath: String
        let origin: Origin
    }

    nonisolated static let dataRoots = [DataRoot(relativePath: ".gemini/antigravity", origin: .app),
                            DataRoot(relativePath: ".gemini/antigravity-cli", origin: .cli)]

    /// 没有打开文件夹的会话归在这一组（`directory` 为 nil）。界面显示它的名字时别用这个 ID。
    nonisolated static let noWorkspaceProjectID = "antigravity:no-workspace"

    /// 会话目录下记录的相对位置。先找完整的那份，没有再用删节版。
    nonisolated static let logsDirectory = ".system_generated/logs"
    nonisolated static let fullTranscriptName = "transcript_full.jsonl"
    nonisolated static let shortTranscriptName = "transcript.jsonl"

    /// 列表一行读末尾这么多（最后的时间、有没有对话），开头再读这么多（第一句你说的话当标题）。本机实测一行最长 50 KB。
    nonisolated static let tailBytes = 64 * 1024
    nonisolated static let headBytes = 64 * 1024
    /// 标题文件只有一两百字节。
    nonisolated static let annotationBytes = 4 * 1024
    /// 同时列几个会话目录。
    nonisolated static let listConcurrency = 6

    let provider: any SFTPProviding
    let index: any AntigravityConversationIndex
    let roots: [DataRoot]
    /// 搜索时一批交多少份（测试换成小的，好看出分批）。
    let searchBatching: ClaudeSearchBatching

    private var home: String?
    /// 上一次 `projects()` 列到的会话。
    private var conversations: [Conversation]?
    private var cache: [AgentHistorySessionFile.CacheKey: AgentHistorySessionMetadata] = [:]
    /// 命令行写的会话 ID、有没有命令行的数据目录：`resumeCommand` / `newSessionCommand` 是 nonisolated 的，放锁里。
    private let cliState = Mutex(CLIState())

    private nonisolated struct CLIState: Sendable {
        var sessionIDs: Set<String> = []
        var isInstalled = false
    }

    /// 一个会话：在哪个数据目录、`brain/` 下的目录、Antigravity 记着的信息。
    nonisolated struct Conversation: Sendable, Equatable {
        let id: String
        let root: String
        let origin: Origin
        let modifiedAt: Date?
        let info: AntigravityConversationInfo?

        var directory: String { root + "/brain/" + id }
        var logs: String { directory + "/" + AntigravityHistorySource.logsDirectory }
        var projectID: String { info?.workspace ?? AntigravityHistorySource.noWorkspaceProjectID }
    }

    /// `home`：主目录。不给就问 `provider`（`realPath(".")`）；测试给一个临时目录。
    /// `index`：数据目录里 SQLite 的读取（工作区、标题）；不给就只靠 `brain/` 下的记录。
    init(provider: any SFTPProviding, home: String? = nil,
         index: any AntigravityConversationIndex = AntigravityNoConversationIndex(),
         roots: [DataRoot] = AntigravityHistorySource.dataRoots,
         searchBatching: ClaudeSearchBatching = .standard) {
        self.provider = provider
        self.home = home
        self.index = index
        self.roots = roots
        self.searchBatching = searchBatching
    }

    func homeDirectory() async throws -> String {
        if let home { return home }
        let resolved = try await provider.realPath(".")
        home = resolved
        return resolved
    }

    // MARK: 项目与会话

    func projects() async throws -> [AgentHistoryProject] {
        let found = try await listConversations()
        conversations = found
        var projects: [String: AgentHistoryProject] = [:]
        for conversation in found {
            let id = conversation.projectID
            if let existing = projects[id] {
                if (conversation.modifiedAt ?? .distantPast) > (existing.modifiedAt ?? .distantPast) {
                    projects[id] = AgentHistoryProject(id: id, path: existing.path, modifiedAt: conversation.modifiedAt,
                                                       directory: existing.directory, tool: .antigravity)
                }
            } else {
                projects[id] = AgentHistoryProject(id: id, path: conversation.root + "/brain", modifiedAt: conversation.modifiedAt,
                                                   directory: conversation.info?.workspace, tool: .antigravity)
            }
        }
        return projects.values.sorted(by: AgentHistoryProject.newestFirst)
    }

    /// 列每个数据目录的 `brain/`，问一次 SQLite。目录不存在 = 没用过那个入口；别的错误（没权限、断线）照常报。
    private func listConversations() async throws -> [Conversation] {
        let home = try await homeDirectory()
        var found: [Conversation] = []
        var cliIDs: Set<String> = []
        for root in roots {
            let rootPath = home + "/" + root.relativePath
            let brain = rootPath + "/brain"
            let entries: [RemoteEntry]
            do {
                entries = try await provider.list(path: brain)
            } catch {
                // 只认明确的「不存在」：断线、辅助程序一时连不上时照常报（见 `AgentHistoryMissingPath`）。
                if await AgentHistoryMissingPath.confirmsAbsent(brain, after: error, provider: provider) { continue }
                throw error
            }
            let infos = (try? await index.conversations(root: rootPath, provider: provider)) ?? [:]
            for entry in entries where (entry.isDirectory || entry.isSymlink) && Self.isConversationName(entry.name) {
                let info = infos[entry.name]
                guard Self.listsAtTopLevel(info, origin: root.origin) else { continue }
                found.append(Conversation(id: entry.name, root: rootPath, origin: root.origin,
                                          modifiedAt: info?.lastModified ?? entry.modifiedAt, info: info))
                if root.origin == .cli { cliIDs.insert(entry.name.lowercased()) }
            }
        }
        // 「用过命令行」= 它的 `brain/` 里有会话（有的 SFTP 实现列不存在的目录不报错，只回空）。
        let hasCLI = !cliIDs.isEmpty
        cliState.withLock {
            $0.sessionIDs = cliIDs
            $0.isInstalled = hasCLI
        }
        return found
    }

    /// 会话列不列进侧栏。同 Claude Code / Codex，只列人开的会话：
    /// - 派生的子代理（`isSubagent`：browser / research、`run_workflow` 派出的 `self` 等）不列；
    /// - 命令行数据目录里没有标题的不列：那是 `agy -p`（print 模式，别的工具拿它跑审查之类）起的，摘要库里和顶层会话
    ///   一样（没有 `agent_name`、父会话，深度 0），但 Antigravity 只给交互的会话起标题。交互会话在标题生成前的几秒里也不列，
    ///   标题写进摘要库后下一次重列就出现。桌面版没有 print 模式，没标题的照列（老会话）。
    /// 摘要库里没有这个会话（读不到、还没写进去）时不知道它怎么起的，照列。
    nonisolated static func listsAtTopLevel(_ info: AntigravityConversationInfo?, origin: Origin) -> Bool {
        guard let info else { return true }
        if info.isSubagent { return false }
        return origin != .cli || info.title != nil
    }

    /// 目录名能当会话 ID 用：不是隐藏目录，没有控制字符（搜索时它要进命令）。
    nonisolated static func isConversationName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
            && !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
    }

    func project(containing directory: String, among projects: [AgentHistoryProject]) -> AgentHistoryProject? {
        let target = Self.normalized(directory)
        var best: AgentHistoryProject?
        for project in projects where project.tool == .antigravity {
            guard let candidate = project.directory.map(Self.normalized) else { continue }
            let inside = target == candidate || candidate == "/" || target.hasPrefix(candidate + "/")
            if inside, candidate.count > (best?.directory.map(Self.normalized)?.count ?? -1) { best = project }
        }
        return best
    }

    nonisolated static func normalized(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    func sessions(in project: AgentHistoryProject) async throws -> [AgentHistorySessionFile] {
        // 局部刷新项目时（例如 Code 标签页每 10 秒 `refreshRunRecords`）不走 `projects()`，
        // 这里重读一次 `conversation_summaries.db`，让刚生成的标题与最新修改时间立刻可见。
        let all = try await listConversations()
        conversations = all
        let listing = await files(for: all.filter { $0.projectID == project.id }.map { ($0, project) })
        if let error = listing.error { throw error }
        return listing.files
    }

    func allSessions(in projects: [AgentHistoryProject]) async -> [AgentHistorySessionFile] {
        await listAllSessions(in: projects).files
    }

    /// 有会话列不出来（断线、辅助程序一时连不上）的项目报成列不出来：后台重列留着它们上一次列到的会话。
    func listAllSessions(in projects: [AgentHistoryProject]) async -> AgentHistorySessionListing {
        guard let all = try? await currentConversations() else {
            return AgentHistorySessionListing(files: [], failedProjects: Set(projects.map(AgentHistoryProjectKey.init)))
        }
        let byID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let listing = await files(for: all.compactMap { conversation in byID[conversation.projectID].map { (conversation, $0) } })
        return AgentHistorySessionListing(files: listing.files, failedProjects: listing.failedProjects)
    }

    private func currentConversations() async throws -> [Conversation] {
        if let conversations { return conversations }
        let found = try await listConversations()
        conversations = found
        return found
    }

    /// 每个会话列一次 `logs/`（一趟拿到大小和修改时间），没有记录的跳过。新的在前。`logs/` 列不出来（不是「不存在」）
    /// 的会话所在的项目记进 `failedProjects`，`error` 是其中一个错误。
    private func files(for members: [(Conversation, AgentHistoryProject)]) async
        -> (files: [AgentHistorySessionFile], failedProjects: Set<AgentHistoryProjectKey>, error: (any Error)?) {
        var result: [AgentHistorySessionFile] = []
        var failed: Set<AgentHistoryProjectKey> = []
        var firstError: (any Error)?
        var next = 0
        let provider = provider
        await withTaskGroup(of: (AgentHistoryProject, Result<AgentHistorySessionFile?, any Error>).self) { group in
            func launch() {
                let (conversation, project) = members[next]
                next += 1
                group.addTask {
                    do {
                        return (project, .success(try await Self.file(of: conversation, in: project, provider: provider)))
                    } catch {
                        return (project, .failure(error))
                    }
                }
            }
            while next < min(Self.listConcurrency, members.count) { launch() }
            while let (project, outcome) = await group.next() {
                switch outcome {
                case .success(let file):
                    if let file { result.append(file) }
                case .failure(let error):
                    failed.insert(AgentHistoryProjectKey(project))
                    if firstError == nil { firstError = error }
                }
                if next < members.count { launch() }
            }
        }
        return (result.sorted(by: AgentHistorySessionFile.newestFirst), failed, firstError)
    }

    /// 一个会话的记录文件；没有记录（`logs/` 不存在、读不了、里面没有记录文件）为 nil。别的失败（断线）照常抛。
    private nonisolated static func file(of conversation: Conversation, in project: AgentHistoryProject,
                                         provider: any SFTPProviding) async throws -> AgentHistorySessionFile? {
        let entries: [RemoteEntry]
        do {
            entries = try await provider.list(path: conversation.logs)
        } catch where AgentHistoryMissingPath.isNotFound(error) || AgentHistoryMissingPath.isPermissionDenied(error) {
            return nil
        }
        let byName = Dictionary(entries.filter { !$0.isDirectory }.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        guard let entry = byName[fullTranscriptName] ?? byName[shortTranscriptName] else { return nil }
        let path = conversation.logs + "/" + entry.name
        var size = entry.size
        var modified = entry.modifiedAt
        if size == nil || modified == nil, let stat = try? await provider.stat(path) {
            size = UInt64(max(0, stat.size))
            modified = stat.mtime
        }
        // 摘要库里写入新标题时会推进 `last_modified_time`（即使 `transcript_full.jsonl` 没再追加）：
        // 取两者中较新的时刻放进 `modifiedAt`（进而进入 `cacheKey`），让侧栏能立刻察觉并刷新标题。
        let effectiveModified = [modified, conversation.info?.lastModified].compactMap { $0 }.max() ?? .distantPast
        return AgentHistorySessionFile(sessionID: conversation.id, project: project, path: path,
                                       size: size ?? 0, modifiedAt: effectiveModified)
    }

    /// 记录文件 → 它的会话目录（`…/brain/<ID>`）。
    nonisolated static func conversationDirectory(ofTranscript path: String) -> String? {
        let suffix = "/" + logsDirectory + "/"
        guard let range = path.range(of: suffix, options: .backwards) else { return nil }
        return String(path[..<range.lowerBound])
    }

    // MARK: 列表一行

    func metadata(for file: AgentHistorySessionFile) async throws -> AgentHistorySessionMetadata {
        let conversation = Self.conversationDirectory(ofTranscript: file.path).flatMap { directory in
            conversations?.first { $0.directory == directory }
        }
        let summaryTitle = conversation?.info?.title.flatMap { $0.isEmpty ? nil : $0 }
        let workspace = conversation?.info?.workspace ?? file.project.directory
        if var cached = cache[file.cacheKey] {
            var updated = false
            if let summaryTitle, cached.title != summaryTitle {
                cached.title = summaryTitle
                updated = true
            } else if cached.title == nil, let conversation, let annotated = await annotationTitle(of: conversation) {
                cached.title = annotated
                updated = true
            }
            if let workspace, cached.resumeDirectory != workspace {
                cached.lastDirectory = workspace
                cached.resumeDirectory = workspace
                updated = true
            }
            if updated { cache[file.cacheKey] = cached }
            return cached
        }
        let scan = try await Self.scan(file: file, provider: provider)
        var title = summaryTitle
        if title == nil, let conversation {
            title = await annotationTitle(of: conversation)
        }
        title = title ?? scan.firstUserText.map { ClaudeSessionScan.singleLine($0) }
        let metadata = AgentHistorySessionMetadata(
            title: title.flatMap { $0.isEmpty ? nil : $0 },
            // 整份都读过了却没有一句对话的不列：点开也什么都没有。
            isListed: scan.hasConversation || !scan.coversWholeFile,
            lastDirectory: workspace,
            resumeDirectory: workspace,
            gitBranch: nil,
            lastActivity: scan.lastTimestamp ?? conversation?.info?.lastModified)
        cache[file.cacheKey] = metadata
        return metadata
    }

    /// 桌面版给会话起的标题：`<数据目录>/annotations/<会话 ID>.pbtxt`。没有这个文件很正常。
    private func annotationTitle(of conversation: Conversation) async -> String? {
        let path = conversation.root + "/annotations/" + conversation.id + ".pbtxt"
        guard let data = try? await provider.readRange(path, offset: 0, length: Self.annotationBytes) else { return nil }
        return AntigravityAnnotation.title(in: data)
    }

    /// 读末尾一块和开头一块（文件小就只读一次）。
    nonisolated static func scan(file: AgentHistorySessionFile, provider: any SFTPProviding) async throws -> AntigravitySessionScan {
        let size = file.size
        let tailLength = Int(min(size, UInt64(tailBytes)))
        let tailOffset = size - UInt64(tailLength)
        let tail = try await provider.readRange(file.path, offset: tailOffset, length: tailLength)
        var scan = AntigravitySessionScan.scan(tail, dropsLeadingPartial: tailOffset > 0, dropsTrailingPartial: false)
        scan.coversWholeFile = tailOffset == 0
        guard tailOffset > 0 else { return scan }
        let headLength = Int(min(tailOffset, UInt64(headBytes)))
        let head = try await provider.readRange(file.path, offset: 0, length: headLength)
        let early = AntigravitySessionScan.scan(head, dropsLeadingPartial: false, dropsTrailingPartial: true)
        scan.firstUserText = early.firstUserText ?? scan.firstUserText
        scan.hasConversation = scan.hasConversation || early.hasConversation
        scan.coversWholeFile = UInt64(headLength) >= tailOffset
        return scan
    }

    // MARK: 对话

    nonisolated func transcript(for file: AgentHistorySessionFile) -> any AgentTranscriptPaging {
        Self.pager(provider: provider, path: file.path, anchor: nil)
    }

    nonisolated func transcript(for file: AgentHistorySessionFile, around anchor: AgentTranscriptAnchor) -> any AgentTranscriptPaging {
        Self.pager(provider: provider, path: file.path, anchor: anchor)
    }

    nonisolated static func pager(provider: any SFTPProviding, path: String, anchor: AgentTranscriptAnchor?) -> ClaudeTranscriptPager {
        let encodedArgs = path.hasSuffix("/" + shortTranscriptName)
        return ClaudeTranscriptPager(provider: provider, path: path, anchor: anchor, lineParser: { line in
            AntigravityTranscriptParser.items(from: line, encodedArgs: encodedArgs)
        })
    }

    // MARK: 子会话

    // 派生的子代理会话（`isSubagent`，如 browser / research / `run_workflow` 的 `self`）在 `listConversations()` 中已从顶层列表过滤掉（`listsAtTopLevel`）；
    // 这里暂不把它们反挂回父会话的某次调用，直接返回空。

    func subagents(of target: AgentTranscriptTarget) async throws -> [AgentSubagentFile] { [] }

    func info(of subagent: AgentSubagentFile) async -> AgentSubagentInfo? { nil }

    nonisolated func subagentTranscript(for subagent: AgentSubagentFile) -> any AgentTranscriptPaging {
        Self.pager(provider: provider, path: subagent.path, anchor: nil)
    }

    // MARK: 继续 / 新开

    /// 只有命令行（`~/.gemini/antigravity-cli`）写的会话能继续；桌面版的要先在 `agy` 里导入（会复制成新会话），没法直接接上。
    nonisolated func resumeCommand(sessionID: String, directory: String) -> String? {
        guard cliState.withLock({ $0.sessionIDs.contains(sessionID.lowercased()) }) else { return nil }
        return AntigravityResumeCommand.resume(sessionID: sessionID, directory: directory, settings: statusLine.settingsPath)
    }

    /// 这台主机上用过命令行才给。
    nonisolated func newSessionCommand(directory: String) -> String? {
        guard cliState.withLock({ $0.isInstalled }) else { return nil }
        return AntigravityResumeCommand.newSession(directory: directory, settings: statusLine.settingsPath)
    }

    // MARK: - 状态栏转接（账号额度、上下文窗口）

    nonisolated let statusLine = AgentStatusLineState()

    /// 只有命令行 `agy` 能起会话，才装（桌面版的会话在终端里继续不了）。
    func wantsStatusLine() async -> Bool { cliState.withLock { $0.isInstalled } }

    func removeStatusLine() async {
        statusLine.installed(at: nil)
        guard let home = try? await homeDirectory() else { return }
        await AgentStatusLineBridge.uninstall(.antigravity, extraDirectory: AntigravityQuotaProbe.directory(home: home),
                                              provider: provider, home: home)
    }

    func prepareStatusLine() async {
        guard cliState.withLock({ $0.isInstalled }) else { return }
        statusLine.allowWrites()
        guard let home = try? await homeDirectory() else { return }
        let path = try? await AgentStatusLineBridge.install(.antigravity, provider: provider, home: home)
        statusLine.installed(at: path)
    }

    /// 状态栏转接存下的（uTerm 起的 `agy` 跑着时一直在写）与现读的（`AntigravityQuotaProbe`）按时间窗取更新的
    /// （`merging`，同 Claude 的 `/usage` 缓存）。两份都旧过 `quotaProbeAfter` 时在后台现读一次，这一次先照旧返回，
    /// 读到了下一次刷新就有。侧栏底部露着才会来问，所以只在有人看的时候起 `agy`。
    func statusLineSnapshot() async -> AgentStatusLineSnapshot? {
        guard let home = try? await homeDirectory() else { return nil }
        let statusLine = await AgentStatusLineBridge.readSnapshot(.antigravity, provider: provider, home: home,
                                                                  cache: self.statusLine)
        let probed = await AntigravityQuotaProbe.read(provider: provider, home: home)
        let newest = [statusLine?.rateLimits == nil ? nil : statusLine?.at, probed?.at].compactMap { $0 }.max()
        startQuotaProbeIfStale(newest: newest, home: home)
        guard statusLine != nil || probed != nil else { return nil }
        return (statusLine ?? AgentStatusLineSnapshot()).merging(usageCache: probed)
    }

    /// 额度读数旧过这么久就现读一次。
    nonisolated static let quotaProbeAfter: TimeInterval = 5 * 60
    /// 现读没读到（没登录、断线、超时）之后隔这么久再试。
    nonisolated static let quotaProbeRetry: TimeInterval = 15 * 60

    private var quotaProbe: Task<Void, Never>?
    /// 上一次现读是什么时候开始的、之后多久内不再试。
    private var quotaProbeHold: (since: Date, interval: TimeInterval)?
    /// 这台主机上起不了 `agy`（没装、给不了伪终端）：不再试。
    private var quotaProbeUnavailable = false

    private func startQuotaProbeIfStale(newest: Date?, home: String, now: Date = Date()) {
        // 探针要往主机上放脚本：用户同意过才跑（`prepareStatusLine`）。
        guard quotaProbe == nil, !quotaProbeUnavailable, statusLine.allowsWrites,
              cliState.withLock({ $0.isInstalled }) else { return }
        if let newest, now.timeIntervalSince(newest) < Self.quotaProbeAfter { return }
        if let hold = quotaProbeHold, now.timeIntervalSince(hold.since) < hold.interval { return }
        quotaProbeHold = (now, Self.quotaProbeAfter)
        quotaProbe = Task { await self.runQuotaProbe(home: home) }
    }

    private func runQuotaProbe(home: String) async {
        defer { quotaProbe = nil }
        switch try? await AntigravityQuotaProbe.run(provider: provider, home: home) {
        case .read?:
            break
        case .unavailable?:
            quotaProbeUnavailable = true
        case .noQuota?, nil:
            quotaProbeHold = (Date(), Self.quotaProbeRetry)
        }
    }

    /// 等正在进行的现读结束（测试用）。
    func waitForQuotaProbe() async {
        await quotaProbe?.value
    }
}

/// 在终端里接着用 / 新开 `agy`。会话 ID 只收 UUID 的形状，目录按 POSIX shell 的单引号规则引起来（同 `ClaudeResumeCommand`）。
nonisolated enum AntigravityResumeCommand {
    /// `settings`：状态栏转接装好了时传给 `--settings` 的文件（`AgentStatusLineBridge`）。
    static func resume(sessionID: String, directory: String, settings: String? = nil) -> String? {
        guard ClaudeResumeCommand.isSessionID(sessionID),
              let quoted = ClaudeResumeCommand.quotedDirectory(directory) else { return nil }
        return "cd -- \(quoted) && agy\(ClaudeResumeCommand.settingsArgument(settings)) --conversation \(sessionID.lowercased())"
    }

    static func newSession(directory: String, settings: String? = nil) -> String? {
        guard let quoted = ClaudeResumeCommand.quotedDirectory(directory) else { return nil }
        return "cd -- \(quoted) && agy\(ClaudeResumeCommand.settingsArgument(settings))"
    }
}

/// 一块记录字节里捞到的会话信息：列表一行只读文件末尾和开头各一块，不完整解析。
nonisolated struct AntigravitySessionScan: Equatable, Sendable {
    /// 有没有真正的对话（你说的话、回答、工具调用）。
    var hasConversation = false
    /// 块里第一句你说的话（去掉系统附上的部分之后）。
    var firstUserText: String?
    var lastTimestamp: Date?
    /// 整份文件都在读过的块里。
    var coversWholeFile = false

    /// 你说的话最多多大才解析（本机实测四千字以内）。
    static let maxUserLineBytes = 256 * 1024

    static func scan(_ data: Data, dropsLeadingPartial: Bool, dropsTrailingPartial: Bool) -> AntigravitySessionScan {
        var scan = AntigravitySessionScan()
        scan.lastTimestamp = ClaudeJSONLScan.stringValues(forKey: "created_at", in: data)
            .reversed().lazy.compactMap(ClaudeTimestamp.parse).first
        for line in ClaudeJSONLScan.lines(in: data, dropsLeadingPartial: dropsLeadingPartial,
                                          dropsTrailingPartial: dropsTrailingPartial) {
            switch AntigravityTranscriptParser.type(ofHead: line) {
            case "PLANNER_RESPONSE", "GENERIC":
                scan.hasConversation = true
            case "USER_INPUT":
                guard scan.firstUserText == nil, line.count <= maxUserLineBytes else {
                    scan.hasConversation = true
                    continue
                }
                for item in AntigravityTranscriptParser.items(fromJSON: line, idPrefix: "") {
                    if case .userText(let text) = item.kind {
                        scan.firstUserText = text
                        scan.hasConversation = true
                        break
                    }
                }
            default:
                break
            }
        }
        return scan
    }
}
