import Foundation

/// 一台主机上 Claude Code 的历史会话（`~/.claude/projects`），经任意 `SFTPProviding` 只读地访问：
/// SSH 主机是 `SFTPSession`，本机是经辅助程序的那个（沙盒里的 App 读不到 `~/.claude`）。
actor ClaudeHistorySource: AgentHistorySource {
    nonisolated var tool: AgentHistoryTool { .claude }

    let provider: any SFTPProviding
    /// 列表一行先读末尾这么多。实测本机 1600 多份记录，64 KB 里有 `entrypoint` 的占 99%、有标题的也是 99%。
    static let tailBytes = 64 * 1024
    /// 末尾没定下来源时从开头往后找，最多读这么多（只在少数大文件开头全是快照行时用得到）。
    static let headScanLimit = 1024 * 1024
    static let headChunkBytes = 256 * 1024
    /// 「全部项目」时同时列几个目录。
    static let listConcurrency = 6

    /// 子代理的信息文件很小（实测几百字节），读这么多足够。
    static let subagentInfoBytes = 64 * 1024

    /// 末尾那一块里没有标题行时，往前最多再找这么多（真实的记录里两行标题之间隔过 1 MB 多，中间还有近 1 MB 的一行）。
    static let titleSearchLimit = 4 * 1024 * 1024
    static let titleSearchChunk = 256 * 1024

    private var home: String?
    private var cache: [AgentHistorySessionFile.CacheKey: AgentHistorySessionMetadata] = [:]
    /// 每份记录上一次读到的标题行与工作目录（按路径）。记录只往后长：下次末尾那一块里没有，就只往前找新写的那一段，
    /// 再没有就用这里记的。没有它，跑着的会话每次重读（文件变长了）标题都跟着末尾那一块跳。
    private var names: [String: ClaudeSessionNames] = [:]
    /// 子代理的信息文件读过就不再读（按路径；它在子代理派出时写好，之后基本不变）。
    private var infoCache: [String: AgentSubagentInfo] = [:]

    // MARK: 读索引（`readsIndex`）

    /// 每个项目目录上一次列出来的记录，连同列它时目录的修改时间（新建、删除记录会改它；往记录后面追加不改）。
    private var projectListings: [String: (modifiedAt: Date?, files: [AgentHistorySessionFile])] = [:]
    /// `~/.claude/history.jsonl` 读到哪了。
    private var historyLog = ClaudeHistoryLog()
    /// 每份记录读到哪了（按路径）：变长了只读新长出来的那一段。
    private var transcripts: [String: ClaudeTranscriptState] = [:]
    /// 最近这么久里改过的项目目录、记录，每次重列都重新列（正在写的会话；同一秒里又新建的，修改时间看不出来）。
    static let recentWindow: TimeInterval = 30 * 60

    /// `home`：主目录。不给就问 `provider`（`realPath(".")`：SFTP 与远控文件服务都把它解析成登录用户的主目录）；
    /// 测试给一个临时目录。
    /// 搜索时一批交多少份（测试换成小的，好看出分批）。
    let searchBatching: ClaudeSearchBatching
    /// 读索引（`history.jsonl`、按偏移增量读标题）；false = 原来的读法（每次都列全部目录、读末尾），对照测试用。
    let readsIndex: Bool

    init(provider: any SFTPProviding, home: String? = nil, searchBatching: ClaudeSearchBatching = .standard,
         readsIndex: Bool = true) {
        self.provider = provider
        self.readsIndex = readsIndex
        self.home = home
        self.searchBatching = searchBatching
    }

    func projectsRoot() async throws -> String {
        if let home { return ClaudeProjectPath.projectsRoot(home: home) }
        let resolved = try await provider.realPath(".")
        home = resolved
        return ClaudeProjectPath.projectsRoot(home: resolved)
    }

    func projects() async throws -> [AgentHistoryProject] {
        let root = try await projectsRoot()
        let entries: [RemoteEntry]
        do {
            entries = try await provider.list(path: root)
        } catch {
            // 目录不存在 = 这台主机上没用过 Claude Code。只认明确的「不存在」：辅助程序一时连不上、断线时
            // 列和 stat 都会失败，当成「没用过」会让后台重列把整个侧栏清空（见 `AgentHistoryMissingPath`）。
            if await AgentHistoryMissingPath.confirmsAbsent(root, after: error, provider: provider) { return [] }
            throw error
        }
        return entries
            .filter { ($0.isDirectory || $0.isSymlink) && !$0.name.hasPrefix(".") }
            .map { AgentHistoryProject(id: $0.name, path: root + "/" + $0.name, modifiedAt: $0.modifiedAt) }
            .sorted(by: AgentHistoryProject.newestFirst)
    }

    func project(containing directory: String, among projects: [AgentHistoryProject]) -> AgentHistoryProject? {
        let byName = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard let hit = ClaudeProjectPath.project(containing: directory, among: Set(byName.keys)),
              var project = byName[hit.name] else { return nil }
        project.directory = hit.path
        return project
    }

    func sessions(in project: AgentHistoryProject) async throws -> [AgentHistorySessionFile] {
        let files = try await listSessions(in: project)
        if readsIndex { projectListings[project.id] = (project.modifiedAt, files) }
        return files
    }

    private func listSessions(in project: AgentHistoryProject) async throws -> [AgentHistorySessionFile] {
        let entries = try await provider.list(path: project.path)
        if entries.isEmpty {
            AppLogger.debug("历史会话：Claude Code 有一个项目目录列出来是空的", category: AgentHistoryLog.category)
        }
        var files: [AgentHistorySessionFile] = []
        // `agent-<ID>.jsonl` 是子代理的记录：老版本直接放在项目目录里，不是会话。
        for entry in entries where !entry.isDirectory && entry.name.hasSuffix(".jsonl")
            && Self.subagentID(fromFileName: entry.name) == nil {
            let path = project.path + "/" + entry.name
            var size = entry.size
            var modified = entry.modifiedAt
            if size == nil || modified == nil, let stat = try? await provider.stat(path) {
                size = UInt64(max(0, stat.size))
                modified = stat.mtime
            }
            files.append(AgentHistorySessionFile(
                sessionID: String(entry.name.dropLast(".jsonl".count)), project: project, path: path,
                size: size ?? 0, modifiedAt: modified ?? .distantPast))
        }
        return files.sorted(by: AgentHistorySessionFile.newestFirst)
    }

    /// 全部项目的会话合在一起，新的在前。列不了的项目跳过。
    func allSessions(in projects: [AgentHistoryProject]) async -> [AgentHistorySessionFile] {
        await listAllSessions(in: projects).files
    }

    /// 同上，另报出列不了的项目。
    ///
    /// 读索引时没变的项目目录不再列：目录的修改时间和上次列的时候一样、最近半小时没动过、`history.jsonl` 里这期间
    /// 也没有它的会话的新提问，就用上次列到的。`history.jsonl` 读不了（没有基线）的这一趟全部重列。
    func listAllSessions(in projects: [AgentHistoryProject]) async -> AgentHistorySessionListing {
        guard readsIndex else { return await listSessions(in: projects, kept: []) }
        let touches = await readHistoryLog()
        let present = Set(projects.map(\.id))
        for id in projectListings.keys where !present.contains(id) { projectListings[id] = nil }
        guard let touches else { return await listSessions(in: projects, kept: []) }
        let newest = projects.compactMap(\.modifiedAt).max() ?? .distantPast
        let recent = newest.addingTimeInterval(-Self.recentWindow)
        var kept: [AgentHistorySessionFile] = []
        var stale: [AgentHistoryProject] = []
        for project in projects {
            if let cached = projectListings[project.id], let modified = project.modifiedAt, cached.modifiedAt == modified,
               modified < recent, !touches.projects.contains(project.id),
               !cached.files.contains(where: {
                   $0.modifiedAt >= recent || touches.sessionIDs.contains($0.sessionID)
                       || touches.sessionIDs.contains($0.sessionID.lowercased())
               }) {
                kept += cached.files
            } else {
                stale.append(project)
            }
        }
        return await listSessions(in: stale, kept: kept)
    }

    /// 读 `history.jsonl` 新长出来的那一段。没有基线（第一次、文件换了、读不了）返回 nil。
    private func readHistoryLog() async -> ClaudeHistoryLog.Touches? {
        guard let home = try? await homeDirectory() else { return nil }
        let path = ClaudeProjectPath.historyLog(home: home)
        guard let stat = try? await provider.stat(path) else {
            historyLog.reset()
            return nil
        }
        let size = UInt64(max(0, stat.size))
        switch historyLog.plan(size: size) {
        case .unchanged:
            return ClaudeHistoryLog.Touches()
        case .rebase(let offset, let length):
            if let data = try? await provider.readRange(path, offset: offset, length: length), data.count == length {
                historyLog.rebase(data, from: offset)
            } else {
                historyLog.reset()
            }
            return nil
        case .read(let offset, let length):
            guard let data = try? await provider.readRange(path, offset: offset, length: length), data.count == length else {
                historyLog.reset()
                return nil
            }
            return historyLog.consume(data, from: offset)
        }
    }

    /// 列这些项目，加上 `kept`（没变、用上次列的）。
    private func listSessions(in projects: [AgentHistoryProject], kept: [AgentHistorySessionFile]) async -> AgentHistorySessionListing {
        var result: [AgentHistorySessionFile] = kept
        var failed: Set<AgentHistoryProjectKey> = []
        var firstError: String?
        var emptyProjects = 0
        var next = 0
        await withTaskGroup(of: (AgentHistoryProject, Result<[AgentHistorySessionFile], any Error>).self) { group in
            func launch() {
                let project = projects[next]
                next += 1
                group.addTask {
                    do { return (project, .success(try await self.sessions(in: project))) } catch { return (project, .failure(error)) }
                }
            }
            while next < min(Self.listConcurrency, projects.count) { launch() }
            while let (project, outcome) = await group.next() {
                switch outcome {
                case .success(let files):
                    result.append(contentsOf: files)
                    if files.isEmpty { emptyProjects += 1 }
                case .failure(let error):
                    failed.insert(AgentHistoryProjectKey(project))
                    if firstError == nil { firstError = AgentHistoryLog.kind(of: error) }
                }
                if next < projects.count { launch() }
            }
        }
        // 诊断（只有条数与错误种类）：侧栏在 Mac 上新开会话后整个空掉时，看是哪一步列出了空。
        let message = "历史会话：Claude Code 列 \(projects.count) 个项目（另有 \(kept.count) 份没变的用上次的），\(result.count) 份记录，"
            + "空项目 \(emptyProjects)，失败 \(failed.count)\(firstError.map { "（\($0)）" } ?? "")"
        AppLogger.notice(message, category: AgentHistoryLog.category)
        return AgentHistorySessionListing(files: result.sorted(by: AgentHistorySessionFile.newestFirst), failedProjects: failed)
    }

    func metadata(for file: AgentHistorySessionFile) async throws -> AgentHistorySessionMetadata {
        if let cached = cache[file.cacheKey] { return cached }
        if readsIndex, let metadata = try await grownMetadata(for: file) {
            cache[file.cacheKey] = metadata
            return metadata
        }
        let parts = try await Self.scanParts(file: file, provider: provider)
        var scan = parts.tail
        // 记下的只在文件只长不缩时可用（同一路径换成了别的文件就作废）。
        let known = names[file.path].flatMap { $0.size <= file.size ? $0 : nil }
        // 不列的（桌面版等，实测这类记录末尾常常没有标题行）不往前找：列表里不显示它们的标题。
        let origin = (parts.head.map { scan.merged(withEarlier: $0) } ?? scan).origin
        if !scan.hasNameLine, origin.isListed, let boundary = parts.searchEnd {
            let floor = max(known?.size ?? 0, boundary > UInt64(Self.titleSearchLimit) ? boundary - UInt64(Self.titleSearchLimit) : 0)
            if boundary > floor {
                let found = try await Self.searchNames(file.path, before: boundary, downTo: floor, provider: provider)
                scan.fillNames(from: found)
            }
        }
        if let known { scan.fillNames(from: known) }
        if scan.directories.isEmpty, let directory = known?.lastDirectory { scan.directories = [directory] }
        if let head = parts.head { scan = scan.merged(withEarlier: head) }
        if readsIndex { transcripts[file.path] = ClaudeTranscriptState(size: file.size, position: parts.position, scan: scan.bounded()) }
        let metadata = try await makeMetadata(for: file, scan: scan)
        cache[file.cacheKey] = metadata
        return metadata
    }

    /// 读过、后来变长了的：只读新长出来的那一段并进来（`ClaudeTranscriptState`）。不能这样读的（没读过、变短了、
    /// 长了太多、文件换过了）返回 nil，整份重读。
    private func grownMetadata(for file: AgentHistorySessionFile) async throws -> AgentHistorySessionMetadata? {
        guard let state = transcripts[file.path], let range = state.growth(to: file.size) else { return nil }
        let data = try await provider.readRange(file.path, offset: range.offset, length: range.length)
        guard data.count == range.length, let grown = state.appending(data, from: range.offset, size: file.size) else {
            // 对不上：同一个路径换成了别的文件，记下的标题行与目录也是那份旧文件的，一起作废。
            transcripts[file.path] = nil
            names[file.path] = nil
            return nil
        }
        transcripts[file.path] = grown
        return try await makeMetadata(for: file, scan: grown.scan)
    }

    /// 读到的会话信息 → 列表一行（顺带记下标题行与目录，见 `names`）。
    private func makeMetadata(for file: AgentHistorySessionFile, scan: ClaudeSessionScan) async throws -> AgentHistorySessionMetadata {
        names[file.path] = ClaudeSessionNames(size: file.size, customTitle: scan.customTitle, aiTitle: scan.aiTitle,
                                              lastPrompt: scan.lastPrompt, lastDirectory: scan.directories.last)
        let candidates = Array(scan.directories.reversed())
        // 整份都读过了却没有一句对话（只敲过 `/exit` 之类）的不列：点开也什么都没有。
        let isEmpty = file.size <= UInt64(Self.tailBytes) && !scan.hasConversation
        var isListed = scan.origin.isListed && !isEmpty
        if isListed { isListed = try await !isLaunchedByAgent(file, scan: scan) }
        return AgentHistorySessionMetadata(
            title: scan.title,
            isListed: isListed,
            lastDirectory: candidates.first,
            resumeDirectory: ClaudeProjectPath.resumeDirectory(projectName: file.project.id, candidates: candidates)
                ?? file.project.directory,
            gitBranch: scan.gitBranch,
            // 最后一条消息的时间；读到的那几块里一条消息都没有才退回最后一个带时间的行。
            lastActivity: scan.lastMessageTimestamp ?? scan.lastTimestamp,
            continuedIn: scan.continuedIn)
    }

    /// Agent 自己起的会话（见 `ClaudeAgentLaunch`）。最后那句提问里有 Claude 的临时目录才再读一次开头，别的不多读。
    /// 开头那一块里没找到开场那句的当作人开的：错藏一份比多列一份更糟。
    private func isLaunchedByAgent(_ file: AgentHistorySessionFile, scan: ClaudeSessionScan) async throws -> Bool {
        guard let last = scan.lastPrompt ?? scan.lastUserText, ClaudeAgentLaunch.mentionsScratchpad(last) else { return false }
        let length = Int(min(file.size, UInt64(Self.tailBytes)))
        let head = try await provider.readRange(file.path, offset: 0, length: length)
        let opening = ClaudeSessionScan.scan(head, dropsLeadingPartial: false, dropsTrailingPartial: UInt64(length) < file.size).firstUserText
        return opening.map { ClaudeAgentLaunch.isOnlyPrompt($0, lastPrompt: last) } ?? false
    }

    /// 读末尾一块；来源没定下来再从开头往后读几块。
    static func scan(file: AgentHistorySessionFile, provider: any SFTPProviding) async throws -> ClaudeSessionScan {
        let parts = try await scanParts(file: file, provider: provider)
        guard let head = parts.head else { return parts.tail }
        return parts.tail.merged(withEarlier: head)
    }

    /// `scan` 拆开交：末尾那一块读到的、（来源没定下来时）开头几块读到的，以及末尾那一块之前的部分到哪为止
    ///（末尾那一块第一行是半截时是那一行的结尾，往前找标题行从这里起；整份都在末尾那一块里为 nil）。
    /// `position`：末尾那一块里最后一个整行的末尾（下次只读这之后长出来的）；那一块里一个换行都没有为 nil。
    static func scanParts(file: AgentHistorySessionFile, provider: any SFTPProviding) async throws
        -> (tail: ClaudeSessionScan, head: ClaudeSessionScan?, searchEnd: UInt64?, position: ClaudeReadPosition?) {
        let size = file.size
        let tailLength = Int(min(size, UInt64(tailBytes)))
        let tailOffset = size - UInt64(tailLength)
        let tail = try await provider.readRange(file.path, offset: tailOffset, length: tailLength)
        let scan = ClaudeSessionScan.scan(tail, dropsLeadingPartial: tailOffset > 0, dropsTrailingPartial: false)
        let searchEnd: UInt64? = tailOffset > 0 ? tail.firstIndex(of: 0x0A).map { tailOffset + UInt64($0 - tail.startIndex) } ?? size : nil
        // 读回来的比列目录时短（读的时候被截了）：不知道整行到哪，下次整份重读。
        let position = tail.count == tailLength ? ClaudeReadPosition(lastLineEndIn: tail, from: tailOffset) : nil
        guard !scan.isOriginDecided, tailOffset > 0 else { return (scan, nil, searchEnd, position) }

        var offset: UInt64 = 0
        var head = ClaudeSessionScan()
        while offset < tailOffset, offset < UInt64(headScanLimit) {
            let length = Int(min(UInt64(offset == 0 ? tailBytes : headChunkBytes), tailOffset - offset))
            let chunk = try await provider.readRange(file.path, offset: offset, length: length)
            guard !chunk.isEmpty else { break }
            let part = ClaudeSessionScan.scan(chunk, dropsLeadingPartial: offset > 0, dropsTrailingPartial: true)
            head = part.merged(withEarlier: head)
            offset += UInt64(chunk.count)
            if part.isOriginDecided { break }
        }
        // 开头读到的 entrypoint 比末尾更早；末尾什么都没有，用开头的。
        return (scan, head, searchEnd, position)
    }

    /// 从 `end` 往前倒着读，找 `[floor, end)` 里最近的标题行：找到 Claude Code 起的名字（用户改的或 AI 起的）就停，
    /// 顺带记下这一段里最近的 `last-prompt`。只认整行（跨块的行拼好再认），超长的行跳过。
    static func searchNames(_ path: String, before end: UInt64, downTo floor: UInt64,
                            provider: any SFTPProviding) async throws -> ClaudeSessionNames {
        var scanner = ClaudeReverseLineScanner(fileSize: end, maxLineBytes: ClaudeSessionScan.maxTitleLineBytes,
                                               headBytes: ClaudeTranscriptParser.headBytes)
        var found = ClaudeSessionNames(size: end)
        while scanner.cursor > floor, let range = scanner.nextRange(chunkSize: titleSearchChunk) {
            let chunk = try await provider.readRange(path, offset: range.offset, length: range.length)
            guard chunk.count == range.length else { break }
            var lines = scanner.feed(chunk)
            if scanner.cursor == 0, let first = scanner.finish() { lines.append(first) }
            for line in lines where !line.isTruncated && line.offset >= floor {
                let head = line.bytes.prefix(ClaudeTranscriptParser.headBytes)
                switch ClaudeSessionScan.titleLine(line.bytes, head: head) {
                case .customTitle(let value): if found.customTitle == nil { found.customTitle = value }
                case .aiTitle(let value): if found.aiTitle == nil { found.aiTitle = value }
                case .lastPrompt(let value): if found.lastPrompt == nil { found.lastPrompt = value }
                case nil: break
                }
            }
            if found.customTitle != nil || found.aiTitle != nil { break }
        }
        return found
    }

    nonisolated func transcript(for file: AgentHistorySessionFile) -> any AgentTranscriptPaging {
        ClaudeTranscriptPager(provider: provider, path: file.path)
    }

    nonisolated func transcript(for file: AgentHistorySessionFile, around anchor: AgentTranscriptAnchor) -> any AgentTranscriptPaging {
        ClaudeTranscriptPager(provider: provider, path: file.path, anchor: anchor)
    }

    // MARK: 子代理

    /// 子代理的记录：`<项目目录>/<会话 ID>/subagents/agent-<代理 ID>.jsonl`，格式同主对话，只是每行都是
    /// `isSidechain`。旁边常有（不是每个都有）`agent-<代理 ID>.meta.json`，写着派它的那次调用（`toolUseId`）。
    /// 子代理再派的子代理也在同一个目录里。目录里别的东西（`*.prefix.json`、`workflows/`……）不管。
    nonisolated static func subagentsDirectory(of target: AgentTranscriptTarget) -> String? {
        switch target {
        case .session(let file):
            guard file.path.hasSuffix(".jsonl") else { return nil }
            return String(file.path.dropLast(".jsonl".count)) + "/subagents"
        case .subagent(let subagent):
            return (subagent.path as NSString).deletingLastPathComponent
        }
    }

    /// `agent-<ID>.jsonl` → ID；别的名字为 nil。
    nonisolated static func subagentID(fromFileName name: String) -> String? {
        guard name.hasPrefix("agent-"), name.hasSuffix(".jsonl") else { return nil }
        let id = name.dropFirst("agent-".count).dropLast(".jsonl".count)
        guard !id.isEmpty, !id.contains(".") else { return nil }
        return String(id)
    }

    func subagents(of target: AgentTranscriptTarget) async throws -> [AgentSubagentFile] {
        guard let directory = Self.subagentsDirectory(of: target) else { return [] }
        let entries: [RemoteEntry]
        do {
            entries = try await provider.list(path: directory)
        } catch {
            // 没有这个目录 = 没派过子代理，或者记录被清了。
            if (try? await provider.stat(directory)) == nil { return [] }
            throw error
        }
        let names = Set(entries.map(\.name))
        return entries.compactMap { entry -> AgentSubagentFile? in
            guard !entry.isDirectory, let id = Self.subagentID(fromFileName: entry.name) else { return nil }
            return AgentSubagentFile(agentID: id, path: directory + "/" + entry.name, size: entry.size,
                                     modifiedAt: entry.modifiedAt, hasInfo: names.contains("agent-\(id).meta.json"))
        }
        .sorted(by: AgentSubagentFile.newestFirst)
    }

    func info(of subagent: AgentSubagentFile) async -> AgentSubagentInfo? {
        guard subagent.hasInfo else { return nil }
        if let cached = infoCache[subagent.path] { return cached }
        let path = String(subagent.path.dropLast(".jsonl".count)) + ".meta.json"
        guard let data = try? await provider.readRange(path, offset: 0, length: Self.subagentInfoBytes),
              let info = Self.parseSubagentInfo(data) else { return nil }
        infoCache[subagent.path] = info
        return info
    }

    nonisolated static func parseSubagentInfo(_ data: Data) -> AgentSubagentInfo? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func string(_ key: String) -> String? {
            guard let value = object[key] as? String else { return nil }
            let line = ClaudeSessionScan.singleLine(value, limit: AgentTranscriptLimits.summaryCharacters)
            return line.isEmpty ? nil : line
        }
        return AgentSubagentInfo(toolUseID: string("toolUseId"), agentType: string("agentType"),
                                 description: string("description"))
    }

    nonisolated func subagentTranscript(for subagent: AgentSubagentFile) -> any AgentTranscriptPaging {
        ClaudeTranscriptPager(provider: provider, path: subagent.path, includesSidechain: true)
    }

    nonisolated func resumeCommand(sessionID: String, directory: String) -> String? {
        ClaudeResumeCommand.make(sessionID: sessionID, directory: directory, settings: statusLine.settingsPath)
    }

    nonisolated func newSessionCommand(directory: String) -> String? {
        ClaudeResumeCommand.makeNew(directory: directory, settings: statusLine.settingsPath)
    }

    nonisolated func newSessionCommand(directory: String, sessionID: String) -> String? {
        ClaudeResumeCommand.makeNew(directory: directory, settings: statusLine.settingsPath, sessionID: sessionID)
    }

    // MARK: - 状态栏转接（账号额度、上下文窗口）

    nonisolated let statusLine = AgentStatusLineState()

    func wantsStatusLine() async -> Bool { true }

    func removeStatusLine() async {
        statusLine.installed(at: nil)
        guard let home = try? await homeDirectory() else { return }
        await AgentStatusLineBridge.uninstall(.claude, extraDirectory: ClaudeUsageProbe.directory(home: home),
                                              provider: provider, home: home)
    }

    func prepareStatusLine() async {
        statusLine.allowWrites()
        guard let home = try? await homeDirectory() else { return }
        let path = try? await AgentStatusLineBridge.install(.claude, provider: provider, home: home)
        statusLine.installed(at: path)
    }

    /// 账号额度以 Claude Code 自己缓存的 `/usage` 为底（`ClaudeUsageCache`，时间窗全、有 Fable 这类只管某个模型的），
    /// 和状态栏转接存下的按时间窗取更新的（`merging`）；上下文窗口只有状态栏有。
    /// 状态栏的文件很小、每次都读；`~/.claude.json` 有几百 KB、Claude Code 自己也不常更新它，隔 `usageCacheMaxAge` 才重读。
    ///
    /// 缓存旧过 `usageProbeAfter` 时在后台现读一次（`ClaudeUsageProbe`：让 Claude Code 自己去取、写回缓存），这一次先照旧
    /// 返回，读到了下一次刷新就有。侧栏底部露着才会来问，所以只在有人看的时候跑。取额度的接口限得很紧，隔得久。
    func statusLineSnapshot() async -> AgentStatusLineSnapshot? {
        guard let home = try? await homeDirectory() else { return nil }
        let statusLine = await AgentStatusLineBridge.readSnapshot(.claude, provider: provider, home: home,
                                                                  cache: self.statusLine)
        let cache: (limits: AgentRateLimits, at: Date?)?
        if let usageCacheRead, Date().timeIntervalSince(usageCacheRead.at) < Self.usageCacheMaxAge {
            cache = usageCacheRead.value
        } else {
            cache = await ClaudeUsageCache.read(provider: provider, home: home)
            // 读不到（断线）不记，下一次接着读。
            if cache != nil { usageCacheRead = (cache, Date()) }
        }
        // 两处都没有额度 = 这台主机上没用订阅登录过 Claude Code（没用过、用的是 API Key）：不去现读。
        if cache != nil || statusLine?.rateLimits != nil { startUsageProbeIfStale(cachedAt: cache?.at, home: home) }
        guard statusLine != nil || cache != nil else { return nil }
        return (statusLine ?? AgentStatusLineSnapshot()).merging(usageCache: cache)
    }

    static let usageCacheMaxAge: TimeInterval = 60
    private var usageCacheRead: (value: (limits: AgentRateLimits, at: Date?)?, at: Date)?

    // MARK: 现读额度

    /// 缓存的额度旧过这么久就现读一次。取额度的接口一小时里问到第 4 次就拒绝、之后近一小时都不给（连你自己敲的
    /// `/usage` 也读不出，见 `ClaudeUsageProbe`），所以一小时最多一次；5 小时与每周的额度平时靠各会话的状态栏是新的。
    nonisolated static let usageProbeAfter: TimeInterval = 60 * 60
    /// 现读没跑完（断线、超时）、主机上刚有别的设备读过之后隔这么久再看。
    nonisolated static let usageProbeRetry: TimeInterval = 15 * 60
    /// 现读不了（找不到 `claude`、版本太旧），或者跑完了缓存却没更新（没用订阅登录、接口这会儿拒绝）之后隔这么久再试。
    /// 不是从此不试：Claude Code 自己更新的那一分钟里它的文件不在（实测正好撞上过），之后也可能装上、登录上。
    nonisolated static let usageProbeUnavailableRetry: TimeInterval = 60 * 60

    private var usageProbe: Task<Void, Never>?
    /// 上一次现读是什么时候开始的、之后多久内不再试。
    private var usageProbeHold: (since: Date, interval: TimeInterval)?

    private func startUsageProbeIfStale(cachedAt: Date?, home: String, now: Date = Date()) {
        // 探针要往主机上放一份配置：用户同意过才跑（`prepareStatusLine`）。
        guard usageProbe == nil, statusLine.allowsWrites else { return }
        if let cachedAt, now.timeIntervalSince(cachedAt) < Self.usageProbeAfter { return }
        if let hold = usageProbeHold, now.timeIntervalSince(hold.since) < hold.interval { return }
        usageProbeHold = (now, Self.usageProbeAfter)
        usageProbe = Task { await self.runUsageProbe(home: home, cachedAt: cachedAt) }
    }

    private func runUsageProbe(home: String, cachedAt: Date?) async {
        defer { usageProbe = nil }
        switch try? await ClaudeUsageProbe.run(provider: provider, home: home) {
        case .ran?:
            // 马上读一遍缓存：下一次刷新就用新的；也看它到底更新了没有。和跑之前那份的时间比（都是主机的钟），
            // 不和这边的钟比。没更新 = 这个账号现读不出额度，短时间内再跑也一样。
            let cache = await ClaudeUsageCache.read(provider: provider, home: home)
            if cache != nil { usageCacheRead = (cache, Date()) }
            if let readAt = cache?.at, cachedAt.map({ readAt > $0 }) ?? true { return }
            usageProbeHold = (Date(), Self.usageProbeUnavailableRetry)
        case .unavailable?:
            usageProbeHold = (Date(), Self.usageProbeUnavailableRetry)
        case .failed?, .tooSoon?, nil:
            usageProbeHold = (Date(), Self.usageProbeRetry)
        }
    }

    /// 等正在进行的现读结束（测试用）。
    func waitForUsageProbe() async {
        await usageProbe?.value
    }

    /// 上一次现读之后要隔多久才再试（测试用）；没读过为 nil。
    var usageProbeRetryInterval: TimeInterval? { usageProbeHold?.interval }

    // MARK: - 主机上正在运行的会话

    /// 读 `~/.claude/sessions`（见 `ClaudeLiveSessions`）：一次 exec。
    func liveSessions() async throws -> [AgentLiveSession] {
        let directory = ClaudeLiveSessions.directory(home: try await homeDirectory())
        return try ClaudeLiveSessions.parse(try await provider.exec(ClaudeLiveSessions.command(sessionsDirectory: directory)))
    }

    private func homeDirectory() async throws -> String {
        if let home { return home }
        let resolved = try await provider.realPath(".")
        home = resolved
        return resolved
    }

    // MARK: - 删除

    nonisolated var supportsDelete: Bool { true }

    /// 删一个会话：`<会话 ID>.jsonl`，再删它旁边同名的目录（子代理的记录、大的工具输出，`claude` 只在派过子代理、
    /// 输出很长时才建）。主记录先删：删掉它会话就从列表上没了；旁边的目录删不干净（断线）只是留下没人看的文件。
    func delete(_ file: AgentHistorySessionFile) async throws {
        guard let directory = Self.companionDirectory(of: file.path) else { throw AgentHistoryDeleteError.unsupported }
        try await provider.removeFile(file.path)
        cache[file.cacheKey] = nil
        names[file.path] = nil
        transcripts[file.path] = nil
        projectListings[file.project.id]?.files.removeAll { $0.path == file.path }
        guard (try? await provider.list(path: directory)) != nil else { return }
        try? await RemoteFileOperations.removeTree(at: directory, provider: provider)
    }

    nonisolated var supportsRename: Bool { true }

    /// 同 Claude Code 的 `/rename`：往记录末尾追加一行 `custom-title`（它自己 `/resume` 时也认这一行，列表标题以它为准）。
    /// 会话可能正开着、Claude Code 还在往里写：用 shell 的 `>>`（O_APPEND，一行一次写完）追加，不按大小定位写，
    /// 免得盖掉它刚写进去的字节。
    func rename(_ file: AgentHistorySessionFile, to title: String) async throws {
        _ = try await provider.exec(Self.renameCommand(path: file.path, sessionID: file.sessionID, title: title))
        cache[file.cacheKey] = nil
        names[file.path] = nil
    }

    /// 追加 `custom-title` 那一行的命令。文件末尾不是换行（最后一行正写到一半）时先补一个换行。
    /// 路径和那一行都作为参数交给 `RemotePath.shScript`（名字不进命令文字；登录 shell 是 csh / fish 也照样跑）。
    nonisolated static func renameCommand(path: String, sessionID: String, title: String) -> String {
        let line = #"{"type":"custom-title","customTitle":"# + jsonString(title) + #","sessionId":"# + jsonString(sessionID) + "}"
        return RemotePath.shScript(
            "tail -c 1 \(argument: 0) | od -c | grep -q '\\\\n' || printf '\\n' >> \(argument: 0); printf '%s\\n' \(argument: 1) >> \(argument: 0)",
            arguments: [path, line], escapedNames: false)
    }

    private nonisolated static func jsonString(_ value: String) -> String {
        let data = (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// 一份记录旁边属于它的目录：`…/<会话 ID>.jsonl` → `…/<会话 ID>`。不是 `.jsonl` 为 nil。
    nonisolated static func companionDirectory(of path: String) -> String? {
        guard path.hasSuffix(".jsonl"), path.count > ".jsonl".count else { return nil }
        return String(path.dropLast(".jsonl".count))
    }
}

/// 从文件末尾往前一页一页读对话。文件在看的时候可能还在长（会话正开着）：往前翻只翻第一次打开时那么长，
/// 之后新长出来的由 `loadNewer` 从末尾往后接着读（`ClaudeForwardLineScanner`）。
///
/// 往后读从哪开始：第一次读到的那块文件末尾是换行就从文件末尾；不是（最后一行正写到一半）就从那一行的开头，
/// 写完之后整行再读一遍——倒着读时它要么解析不出来，要么解析出同样 ID 的条目（模型按 ID 去重）。
///
/// 从某一行打开（`anchor`，搜索命中处）：往前翻从那一行的末尾（含换行）开始，第一页里就有它；往后从同一个位置起，
/// 由 `loadNext` 一页一页读，读到文件末尾之后 `loadNewer` 才接着跟——不会为了定位把几十 MB 的记录整份读进来。
/// 行首偏移都是文件里的绝对位置，所以条目 ID 和从末尾读的一样。
actor ClaudeTranscriptPager: AgentTranscriptPaging {
    private let provider: any SFTPProviding
    private let path: String
    private let chunkBytes: Int
    private let pageItems: Int
    private let pageBytes: Int
    /// 子代理自己的记录每行都是 `isSidechain`，要照常显示。
    private let includesSidechain: Bool
    private var scanner: ClaudeReverseLineScanner?
    /// 往后读到哪了；读过文件末尾那一块之后才有。
    private var forward: ClaudeForwardLineScanner?
    /// 文件变短、整份重来时 +1：在途的读拿到的是旧文件的东西，丢掉。
    private var epoch = 0
    private let followBytes: Int
    /// 从末尾打开时和文件大小一起读回来的最后一块（`readTail`）：第一页的第一块用它，不再读一次。
    private var tailChunk: (offset: UInt64, data: Data)?

    /// 从哪一行打开；nil = 从末尾。文件被换掉、整份重来之后也变回从末尾。
    private var anchor: AgentTranscriptAnchor?
    /// 往后读已经到过文件末尾（从末尾打开的一开始就是）：这之后 `loadNewer` 才干活。
    private var caughtUp: Bool

    init(provider: any SFTPProviding, path: String, includesSidechain: Bool = false,
         anchor: AgentTranscriptAnchor? = nil,
         chunkBytes: Int = AgentTranscriptLimits.chunkBytes,
         pageItems: Int = AgentTranscriptLimits.pageItems,
         pageBytes: Int = AgentTranscriptLimits.pageBytes,
         maxLineBytes: Int = AgentTranscriptLimits.maxLineBytes,
         followBytes: Int = AgentTranscriptFollowLimits.bytesPerPoll,
         lineParser: (@Sendable (ClaudeReverseLineScanner.Line) -> [AgentTranscriptItem])? = nil) {
        self.lineParser = lineParser
        self.anchor = anchor
        caughtUp = anchor == nil
        self.followBytes = max(1, followBytes)
        self.provider = provider
        self.path = path
        self.chunkBytes = chunkBytes
        self.pageItems = pageItems
        self.pageBytes = pageBytes
        self.includesSidechain = includesSidechain
        self.maxLineBytes = maxLineBytes
    }

    private let maxLineBytes: Int
    /// 一行 → 条目。不给就按 Claude Code 的记录解。别的工具的记录也是按行写的 JSONL 时（Antigravity）传它自己的解析，
    /// 分页、跟随、从命中处打开都照用这一份。
    private let lineParser: (@Sendable (ClaudeReverseLineScanner.Line) -> [AgentTranscriptItem])?

    private func items(from line: ClaudeReverseLineScanner.Line) -> [AgentTranscriptItem] {
        if let lineParser { return lineParser(line) }
        return ClaudeTranscriptParser.items(from: line, includesSidechain: includesSidechain)
    }

    func loadPrevious() async throws -> (items: [AgentTranscriptItem], reachedStart: Bool) {
        if scanner == nil {
            if let anchor {
                let size = UInt64(max(0, try await provider.stat(path).size))
                // 那一行连同换行；文件比它短（被截过）就到文件末尾为止。
                let end = min(size, anchor.lineOffset + UInt64(anchor.lineLength) + 1)
                scanner = ClaudeReverseLineScanner(fileSize: end, maxLineBytes: maxLineBytes)
                forward = ClaudeForwardLineScanner(position: end, maxLineBytes: maxLineBytes)
            } else {
                // 大小和最后一块一起要：SSH 上少两次往返（`SFTPSession.readTail`）。
                let tail = try await provider.readTail(path, maxLength: chunkBytes)
                // 等的时候别的调用已经把读的位置定下了：照它的来。
                if scanner == nil {
                    scanner = ClaudeReverseLineScanner(fileSize: tail.size, maxLineBytes: maxLineBytes)
                    tailChunk = tail.data.isEmpty ? nil : (tail.size - UInt64(tail.data.count), tail.data)
                    if tail.size == 0, forward == nil {
                        forward = ClaudeForwardLineScanner(position: 0, maxLineBytes: maxLineBytes)
                    }
                }
            }
        }
        // 在副本上读，整页读完才写回：中途出错（断线）下次从同一个位置重读，不会漏行。
        guard var scanner else { return ([], true) }
        let epoch = self.epoch
        let fileEnd = scanner.cursor
        // 新的在前攒，最后整体翻过来。
        var newestFirst: [[AgentTranscriptItem]] = []
        var count = 0
        var bytesRead = 0
        while count < pageItems, bytesRead < pageBytes, let range = scanner.nextRange(chunkSize: chunkBytes) {
            let chunk: Data
            if let tailChunk, tailChunk.offset == range.offset, tailChunk.data.count == range.length {
                chunk = tailChunk.data
            } else {
                chunk = try await provider.readRange(path, offset: range.offset, length: range.length)
            }
            guard chunk.count == range.length else {
                throw RemoteFileError(.failed, String(localized: "读取会话记录时文件变短了"))
            }
            bytesRead += chunk.count
            if forward == nil, range.offset + UInt64(range.length) == fileEnd, epoch == self.epoch {
                forward = Self.followStart(lastChunk: chunk, at: range.offset, fileEnd: fileEnd, maxLineBytes: maxLineBytes)
            }
            for line in scanner.feed(chunk) {
                let items = self.items(from: line)
                if !items.isEmpty {
                    newestFirst.append(items)
                    count += items.filter(\.isDisplayed).count
                }
            }
            if scanner.nextRange(chunkSize: chunkBytes) == nil, let first = scanner.finish() {
                let items = self.items(from: first)
                if !items.isEmpty { newestFirst.append(items) }
            }
        }
        if scanner.nextRange(chunkSize: chunkBytes) == nil, !scanner.isAtStart {
            _ = scanner.finish()   // 空文件
        }
        // 读的时候发现文件变短、整份重来了：这一页是旧文件的。
        guard epoch == self.epoch else { return ([], false) }
        self.scanner = scanner
        tailChunk = nil
        return (newestFirst.reversed().flatMap { $0 }, scanner.isAtStart)
    }

    /// 文件末尾那一块 `[offset, fileEnd)` 读回来之后，定下往后读从哪开始。
    nonisolated static func followStart(lastChunk: Data, at offset: UInt64, fileEnd: UInt64,
                                        maxLineBytes: Int) -> ClaudeForwardLineScanner {
        if lastChunk.last == 0x0A {
            return ClaudeForwardLineScanner(position: fileEnd, maxLineBytes: maxLineBytes)
        }
        if let newline = lastChunk.lastIndex(of: 0x0A) {
            let lineStart = offset + UInt64(newline - lastChunk.startIndex + 1)
            return ClaudeForwardLineScanner(position: lineStart, maxLineBytes: maxLineBytes)
        }
        // 整份只有写到一半的一行：从头读。
        if offset == 0 { return ClaudeForwardLineScanner(position: 0, maxLineBytes: maxLineBytes) }
        // 写到一半的那一行比一块还长（极少见）：它的开头不在这块里，只能从末尾接着读、丢掉这一行剩下的部分。
        return ClaudeForwardLineScanner(position: fileEnd, startsMidLine: true, maxLineBytes: maxLineBytes)
    }

    func loadNext() async throws -> AgentTranscriptGrowth {
        guard !caughtUp, forward != nil else { return .unchanged }
        let epoch = self.epoch
        let size = UInt64(max(0, try await provider.stat(path).size))
        guard epoch == self.epoch, var forward else { return .unchanged }
        if size < forward.position {
            restartFromEnd()
            return .replaced
        }
        var items: [AgentTranscriptItem] = []
        var bytesRead = 0
        while forward.position < size, items.filter(\.isDisplayed).count < pageItems, bytesRead < pageBytes {
            let length = Int(min(UInt64(chunkBytes), size - forward.position))
            let chunk = try await provider.readRange(path, offset: forward.position, length: length)
            guard epoch == self.epoch else { return .unchanged }
            guard !chunk.isEmpty else { break }
            bytesRead += chunk.count
            for line in forward.feed(chunk) {
                items.append(contentsOf: self.items(from: line))
            }
        }
        self.forward = forward
        if forward.position >= size { caughtUp = true }
        return .appended(items, hasMore: !caughtUp)
    }

    /// 变短了：被截断或换掉了。往前翻与往后读都从头来（从末尾），由模型清空后重读。
    private func restartFromEnd() {
        epoch += 1
        scanner = nil
        tailChunk = nil
        forward = nil
        anchor = nil
        caughtUp = true
    }

    func loadNewer() async throws -> AgentTranscriptGrowth {
        guard caughtUp, forward != nil else { return .unchanged }
        let epoch = self.epoch
        let size = UInt64(max(0, try await provider.stat(path).size))
        guard epoch == self.epoch, var forward else { return .unchanged }
        if size < forward.position {
            restartFromEnd()
            return .replaced
        }
        guard size > forward.position else { return .unchanged }
        let end = min(size, forward.position + UInt64(followBytes))
        var items: [AgentTranscriptItem] = []
        while forward.position < end {
            let length = Int(min(UInt64(chunkBytes), end - forward.position))
            let chunk = try await provider.readRange(path, offset: forward.position, length: length)
            guard epoch == self.epoch else { return .unchanged }
            // 读的时候又变短了：先把读到的交出去，下一次 stat 会发现。
            guard !chunk.isEmpty else { break }
            for line in forward.feed(chunk) {
                items.append(contentsOf: self.items(from: line))
            }
        }
        self.forward = forward
        return .appended(items, hasMore: forward.position < size)
    }
}

/// 「继续这个会话」在终端里敲的命令：`cd -- '<目录>' && claude --resume <会话 ID>`。
///
/// 会话 ID 只收 UUID 的形状，目录按 POSIX shell 的单引号规则引起来；任何一样不合规矩就不给命令，
/// 不会拼出能注入别的命令的东西。
nonisolated enum ClaudeResumeCommand {
    /// `settings`：状态栏转接装好了时传给 `--settings` 的文件（`AgentStatusLineBridge`）。
    static func make(sessionID: String, directory: String, settings: String? = nil) -> String? {
        guard isSessionID(sessionID), let quoted = quotedDirectory(directory) else { return nil }
        return "cd -- \(quoted) && claude\(settingsArgument(settings)) --resume \(sessionID.lowercased())"
    }

    /// 在这个目录里新开一个会话：`cd -- '<目录>' && claude`。目录的规矩同上。给了 `sessionID` 就带上
    /// `--session-id <ID>`：记录文件就叫这个名字，起的时候就知道是哪一份（同一个目录同时开好几个也分得清）。
    static func makeNew(directory: String, settings: String? = nil, sessionID: String? = nil) -> String? {
        guard let quoted = quotedDirectory(directory) else { return nil }
        var preset = ""
        if let sessionID {
            guard isSessionID(sessionID) else { return nil }
            preset = " --session-id \(sessionID.lowercased())"
        }
        return "cd -- \(quoted) && claude\(settingsArgument(settings))\(preset)"
    }

    /// ` --settings '<文件>'`；没装上为空。
    static func settingsArgument(_ settings: String?) -> String {
        guard let settings, let quoted = quotedDirectory(settings) else { return "" }
        return " --settings \(quoted)"
    }

    /// 8-4-4-4-12 的十六进制。
    static func isSessionID(_ value: String) -> Bool {
        let groups = value.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { $0.unicodeScalars.allSatisfy { $0.properties.isASCIIHexDigit } }
    }

    /// 绝对路径，没有控制字符（换行打进 shell 就是两条命令）。单引号里只有 `'` 本身要处理：`'\''`。
    static func quotedDirectory(_ directory: String) -> String? {
        guard directory.hasPrefix("/"),
              !directory.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        return "'" + directory.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
