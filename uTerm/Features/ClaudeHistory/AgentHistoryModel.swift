import Foundation
import Observation

/// 历史会话窗口的状态：会话列表（当前项目或全部项目）、选中的会话、它的对话。两端共用，平台只画。
///
/// 列表里每一行的标题与来源要读文件末尾一小块，**读到了才知道这一行要不要列**（桌面版起的不列）。所以列表只显示
/// 从头数起已经读过的那一段，一批一批往后读（`loadMore`，列表滚到底时由界面调）：行只会往后加，不会先占位再消失——
/// 慢的主机上、藏起来的比列出来的多时，占位行一批批消失很难看。读过的按（路径、大小、修改时间）缓存在数据源里。
///
/// 对话内容只在内存里，关窗口就没了：不落盘、不进 iCloud、不进偏好设置。
@MainActor
@Observable
final class AgentHistoryModel {
    enum Phase: Equatable {
        case loading
        /// 这台主机上没有记录目录。
        case empty
        case failed(String)
        case ready
    }

    enum Scope: Equatable {
        case project(AgentHistoryProject)
        case all

        /// 同一个范围（同一个项目按工具 + ID 认，重列后修改时间变了也算同一个）：后台重列时已经显示着的行留着。
        func isSameRange(as other: Scope) -> Bool {
            switch (self, other) {
            case (.all, .all): return true
            case (.project(let a), .project(let b)): return a.id == b.id && a.tool == b.tool
            default: return false
            }
        }
    }

    let source: any AgentHistorySource
    /// 打开时终端所在的目录；拿不到为 nil（退到全部项目）。
    let preferredDirectory: String?
    /// 一开始落在终端当前目录对上的项目里（iOS 的历史标签）；false 一直列全部项目（Mac 的列表按项目分组，用不着先挑一个）。
    let followsCurrentProject: Bool
    /// 列表缓存的键（`AgentHistoryListCache`）：同一台主机、同一组工具的列表再开一次（新开 Code 标签页、关了又开）时，
    /// 先把上一次列到的显示出来，再在后台重列。nil = 不用缓存。
    let cacheKey: String?

    private(set) var phase: Phase = .loading
    private(set) var projects: [AgentHistoryProject] = []
    /// 终端当前目录对上的项目。
    private(set) var currentProject: AgentHistoryProject?
    private(set) var scope: Scope = .all
    private(set) var isListing = false
    /// 范围里的记录文件，新的在前（还没读过信息的也在里面），已经按「只看哪几种工具」筛过。
    private(set) var files: [AgentHistorySessionFile] = []
    /// 范围里的全部记录文件（没筛过）。
    @ObservationIgnored private var listedFiles: [AgentHistorySessionFile] = []
    /// 这台主机上有记录的工具，按 `AgentHistoryTool.allCases` 的先后。只有一种时界面不出工具标记、「工具」分组和「显示」。
    private(set) var availableTools: [AgentHistoryTool] = []
    /// 「显示」里勾的工具；nil = 全部。实际生效的见 `effectiveTools`。
    private(set) var shownTools: Set<AgentHistoryTool>?
    /// 上一次列项目时读不出来的工具 → 原因（几种工具合在一起时，一种失败不拖累别的）。
    private(set) var toolFailures: [AgentHistoryTool: String] = [:]
    /// 折起来的组（`AgentHistoryGroup.id`）。只在内存里。
    var collapsedGroups: Set<String> = []
    private(set) var metadata: [String: AgentHistorySessionMetadata] = [:]
    /// 预计算的侧栏列表不可变快照：排序、续聊过滤、主机运行状态都在数据提交时算好一次，视图 `body` 直接消费。
    private(set) var listSnapshot: AgentHistoryListSnapshot = .empty
    /// `files` 从头数起，信息已经连续读到的有几份（兼容诊断读取）。
    var resolvedCount: Int { listSnapshot.resolvedPrefixCount }
    private(set) var selectedFile: AgentHistorySessionFile?
    /// 选中会话的主对话。
    private(set) var transcript: AgentTranscriptModel?
    /// 从主对话一层层点进去的子代理记录，最里面的在最后。
    private(set) var subagentStack: [AgentTranscriptModel] = []
    /// 最近看过又切走的几份主对话（从末尾打开、第一页已经读到的），最近切走的在最后。切回来接着用：不重读、右边不出
    /// 「读取中」（实测本机切一次 50–75 ms，其中读第一页 15–30 ms；SSH 上是至少四次往返）。切走期间文件里新写的由
    /// 实时跟随接上，文件被换掉的它会整份重读。只在内存里，子代理那几层不留。
    @ObservationIgnored private var recentTranscripts: [RecentTranscript] = []

    /// 鼠标在这一行上按下了、还没松手时先读着的那一份（`prefetch`）；一次只有一份。
    @ObservationIgnored private var prefetched: AgentTranscriptModel?

    private struct RecentTranscript {
        let model: AgentTranscriptModel
        /// 切走那一刻列表里记的文件大小：切回来时大出一页以上（切走期间写了很多）就不接着用，从末尾重读。
        let size: UInt64
    }
    /// 这台主机上置顶的会话；nil = 这个列表不能置顶（没有主机标识）。换了就把置顶的记录先读出来。
    var pins: AgentHistoryPins? {
        didSet { readPinnedMetadata() }
    }

    /// 同时读几份记录的末尾。
    @ObservationIgnored private let metadataConcurrency = 4
    /// 排在已读那一段后面、提前读的份数。
    @ObservationIgnored private let lookahead = 12
    /// 一批要让列表多出几行（窗口再高一屏也放不下这么多）。
    @ObservationIgnored private let pageRows = 24
    /// 当前列表展示窗口上限（按有效活跃时间排好序后的前 `displayLimit` 行）。
    @ObservationIgnored private var displayLimit = 24
    /// 批次提交元数据：一次攒够这么多条或等一个极短窗口统一提交，避免每读完一条就重排整棵列表。
    @ObservationIgnored private let metadataBatchSize = 8
    @ObservationIgnored private let metadataBatchDelay: Duration = .milliseconds(50)
    @ObservationIgnored private var pendingMetadata: [String: (metadata: AgentHistorySessionMetadata, key: AgentHistorySessionFile.CacheKey?)] = [:]
    @ObservationIgnored private var metadataCommitTask: Task<Void, Never>?
    /// 每份信息是照哪个（路径、大小、修改时间）读的：刷新后文件变了就重读。
    @ObservationIgnored private var metadataKeys: [String: AgentHistorySessionFile.CacheKey] = [:]
    /// `files` 的 $O(1)$ 路径查找表（每次 `files` 更新时同步重建）。
    @ObservationIgnored private var fileByPath: [String: AgentHistorySessionFile] = [:]
    @ObservationIgnored private var queued: [AgentHistorySessionFile] = []
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var failed: Set<String> = []
    /// 上一趟重列时还没列完的工具（合成的数据源先交出了列完的那几种，见 `AgentHistoryCompositeSource.patience`）：
    /// 它们上一次列到的会话留着，列完了再列一次。
    @ObservationIgnored private var pendingTools: Set<AgentHistoryTool> = []
    @ObservationIgnored private var followsPendingTools = false
    @ObservationIgnored private var listGeneration = 0
    /// 单调递增的实时活跃时间（按路径）：看过对话的最新消息时刻、主机上看到它在干活的最后那一刻。
    /// 持久化到 SQLite 索引库，后台重列不清空（仅在记录元数据追上时裁剪）；刻意标为 `@ObservationIgnored`，
    /// 只有导致排序或主机状态真正变化时才更新 `listSnapshot`，避免每 4 秒轮询重绘整条侧栏。
    @ObservationIgnored private var liveActivityRecorded: [String: Date] = [:]
    /// 分组结果记忆化缓存（视图 `body` 里复用，避免每次重绘重跑 `projectGroups` / `disambiguatedTitles`）。
    @ObservationIgnored private var snapshotRevision = 0
    @ObservationIgnored private var metadataRevision = 0
    @ObservationIgnored private var cachedGroups: CachedGroups?
    /// 打开着的对话多久看一次文件末尾（测试换成不真睡的）。
    @ObservationIgnored let followTiming: AgentTranscriptFollowTiming
    /// 平台说对话现在看不看得见（`setTranscriptVisible`）。
    @ObservationIgnored private var transcriptVisible = false

    /// 搜索的上限（测试换成小的）。
    @ObservationIgnored let searchLimits: AgentHistorySearchLimits
    /// 这台主机能不能跑命令（标成只许 SFTP 的主机不能）：不能就不搜，直接说明。
    let allowsSearch: Bool

    isolated deinit {
        metadataCommitTask?.cancel()
        searchTask?.cancel()
        livePolling?.cancel()
        relistPolling?.cancel()
    }

    init(source: any AgentHistorySource, preferredDirectory: String?,
         followTiming: AgentTranscriptFollowTiming = .standard,
         searchLimits: AgentHistorySearchLimits = .standard, allowsSearch: Bool = true,
         followsCurrentProject: Bool = true, cacheKey: String? = nil) {
        self.source = source
        self.preferredDirectory = preferredDirectory
        self.followsCurrentProject = followsCurrentProject
        self.cacheKey = cacheKey
        self.followTiming = followTiming
        self.searchLimits = searchLimits
        self.allowsSearch = allowsSearch
    }

    private struct CachedGroups {
        let snapshotRevision: Int
        let metadataRevision: Int
        let grouping: AgentHistoryGrouping
        let pinKeys: [AgentHistoryPinKey]
        let hiddenSessionIDs: Set<String>
        let dayStart: Date
        let groups: [AgentHistoryGroup]
    }

    /// 列表里显示的：预计算快照里已按有效活跃时间降序排好、截断到 `displayLimit` 的行。
    /// 不再受 `files[0]` 未读完的队头阻塞；后来接着在另一份记录里往下聊了的不出（见 `AgentHistoryContinuation`）。
    var visibleFiles: [AgentHistorySessionFile] { listSnapshot.visibleFiles }

    /// 不在列表里出的会话（按会话 ID）：Mac 的 Code 标签页把控制台自己的会话藏起来（控制台在侧栏顶上单独一组）。
    var hiddenSessionIDs: Set<String> = [] {
        didSet {
            guard hiddenSessionIDs != oldValue else { return }
            rebuildListSnapshot()
            fill()
        }
    }

    /// Code 标签页里跑着（含已结束留着画面）且已对上记录文件的路径：即使因活跃时间较早排在当前分页窗口（`displayLimit`）之后，
    /// 也先于翻页读出元数据并在 `visibleFiles` 里按真实活跃时间保底保留，不让它掉进 `AgentHistoryRunPlacement.leading`
    /// 强行排到分组第一行。
    var activeRunPaths: Set<String> = [] {
        didSet {
            guard activeRunPaths != oldValue else { return }
            rebuildListSnapshot()
            readActiveRunMetadata()
            fill()
        }
    }

    /// 列表最上面「置顶」一组的行（按用户排的顺序；$O(P)$ 查索引，已随续聊链换到最新一份、滤掉隐藏会话）。
    var pinnedFiles: [AgentHistorySessionFile] {
        guard let pins else { return [] }
        return listSnapshot.pinnedFiles(for: pins.keys, metadata: metadata, hiddenSessionIDs: hiddenSessionIDs)
    }

    /// 按指定分组方式返回列表分组（已带「置顶」组且已按有效活跃时间排好序），结果按快照与元数据版本记忆化缓存。
    func groups(by grouping: AgentHistoryGrouping, now: Date = Date(),
                calendar: Calendar = .current) -> [AgentHistoryGroup] {
        let snapshot = listSnapshot
        let pinKeys = pins?.keys ?? []
        let hidden = hiddenSessionIDs
        let dayStart = grouping == .date ? calendar.startOfDay(for: now) : .distantPast
        if let cached = cachedGroups,
           cached.snapshotRevision == snapshotRevision,
           cached.metadataRevision == metadataRevision,
           cached.grouping == grouping,
           cached.pinKeys == pinKeys,
           cached.hiddenSessionIDs == hidden,
           cached.dayStart == dayStart {
            return cached.groups
        }
        let pinned = snapshot.pinnedFiles(for: pinKeys, metadata: metadata, hiddenSessionIDs: hidden)
        let groups = AgentHistoryListing.groups(
            snapshot.visibleFiles, by: grouping, metadata: metadata, pinned: pinned,
            date: lastActivity(of:), now: now, calendar: calendar)
        cachedGroups = CachedGroups(
            snapshotRevision: snapshotRevision, metadataRevision: metadataRevision,
            grouping: grouping, pinKeys: pinKeys, hiddenSessionIDs: hidden,
            dayStart: dayStart, groups: groups)
        return groups
    }

    /// 这份记录后来接着在哪一份里往下聊（顺着走到最新那一份）；没有为 nil（$O(1)$）。
    func latestPart(of file: AgentHistorySessionFile) -> AgentHistorySessionFile? {
        listSnapshot.continuation.latest(of: file)
    }

    /// 记录顶上「看之前的 / 后来的那段」的入口（$O(1)$）。
    func continuationLink(of file: AgentHistorySessionFile) -> AgentHistoryContinuation.Link? {
        listSnapshot.continuation.link(of: file)
    }

    /// 置顶的会话可能排在很后面（很久没动过）：不等列表翻到它，先把它们的信息读出来，「置顶」一组一打开就是齐的。
    /// 范围换了、筛选换了、置顶变了（别的窗口改的）时调。
    func readPinnedMetadata() {
        guard let pins, !pins.keys.isEmpty, !files.isEmpty else { return }
        let index = listSnapshot.continuation
        let pinned = pins.keys.compactMap { index.file(for: $0) }.filter(needsRead)
        guard !pinned.isEmpty else { return }
        for file in pinned.reversed() where !inFlight.contains(file.path) && !failed.contains(file.path) {
            queued.removeAll { $0.path == file.path }
            queued.insert(file, at: 0)
        }
        pump()
    }

    /// 跑着的会话可能因很久没新消息排在分页窗口后面：不等翻到它，先把它的元数据读出来，按真实活跃时间留在列表里。
    /// 范围换了、筛选换了、跑着的会话变了时调（同 `readPinnedMetadata`）。
    private func readActiveRunMetadata() {
        guard !activeRunPaths.isEmpty, !files.isEmpty else { return }
        let targets = activeRunPaths.compactMap { fileByPath[$0] }.filter(needsRead)
        guard !targets.isEmpty else { return }
        for file in targets.reversed() where !inFlight.contains(file.path) && !failed.contains(file.path) {
            queued.removeAll { $0.path == file.path }
            queued.insert(file, at: 0)
        }
        pump()
    }

    /// 读过信息、不列出来的（桌面版等）有几个（$O(1)$）。
    var hiddenCount: Int { listSnapshot.hiddenCount }

    // MARK: - 几种工具

    // MARK: - 账号额度

    /// 各种工具最近一次状态栏的数据（Claude Code、Antigravity，经状态栏转接，`AgentStatusLineBridge`）。
    private(set) var statusLines: [AgentHistoryTool: AgentStatusLineSnapshot] = [:]
    /// 装转接的那一趟（每个列表只装一次；同时来的几次都等它装完，之后拼的命令才确定带 `--settings`）。
    @ObservationIgnored private var statusLineInstall: Task<Void, Never>?
    /// 能不能往这台主机上放状态栏转接（问用户，`RemoteInstallConsentCenter`）：true 放；false 用户拒绝了，主机上已有的删掉；
    /// nil 这次没问到，什么都不动。闭包本身为 nil = 不放也不问。由 `AgentHistoryConnection` 按主机给：这台 Mac 自己不用问。
    @ObservationIgnored var statusLineInstallApproval: (@Sendable () async -> Bool?)?

    /// 侧栏底部的账号额度：每种工具一行，取最新的一份；正在看的会话那种工具排第一（`currentSessionTool`），其余按工具顺序。Codex 取列表读到的记录里最后一次记下的（`metadata.rateLimits`），
    /// Claude Code、Antigravity 取状态栏转接存下的。取的是这种工具最后一次记下的，之后没再用过：过了重置时间的时间窗
    /// 按用了 0 算（`didReset`），不藏起来。时间窗最紧的在前（`AgentRateLimits.tightestFirst`）。
    func accountLimits(now: Date = Date()) -> [AgentAccountLimits] {
        var latest: [AgentHistoryTool: (limits: AgentRateLimits, at: Date?)] = [:]
        let withLimits = metadata.filter { $0.value.rateLimits != nil }
        let toolByPath = withLimits.isEmpty ? [:]
            : Dictionary(listedFiles.map { ($0.path, $0.tool) }, uniquingKeysWith: { first, _ in first })
        for (path, metadata) in withLimits {
            guard let limits = metadata.rateLimits, let tool = toolByPath[path] else { continue }
            if latest[tool] == nil || (metadata.rateLimitsAt ?? .distantPast) > (latest[tool]?.at ?? .distantPast) {
                latest[tool] = (limits, metadata.rateLimitsAt)
            }
        }
        // 正在看的会话最后一轮带的额度（Codex 每轮都写）：列表的元数据要等重列才更新，它跟着记录（开着的 2 秒跟一次、
        // 没开的隔 10 秒读一次末尾），比元数据新就用它。
        if let focused = focusedTurnUsage, let limits = focused.usage.rateLimits, !limits.windows.isEmpty,
           latest[focused.tool] == nil || (focused.at ?? .distantPast) > (latest[focused.tool]?.at ?? .distantPast) {
            latest[focused.tool] = (limits, focused.at)
        }
        for (tool, snapshot) in statusLines {
            guard let limits = snapshot.rateLimits else { continue }
            latest[tool] = (limits, snapshot.at)
        }
        let current = currentSessionTool
        let tools = AgentHistoryTool.allCases.filter { $0 == current } + AgentHistoryTool.allCases.filter { $0 != current }
        return tools.compactMap { tool in
            guard let entry = latest[tool], !entry.limits.windows.isEmpty else { return nil }
            let windows = entry.limits.windows.map { window -> AgentRateLimits.Window in
                guard let resets = window.resetsAt, resets <= now else { return window }
                var reset = window
                reset.usedPercent = 0
                reset.resetsAt = nil
                reset.didReset = true
                return reset
            }
            // 「截至」只算还没重置的时间窗，取其中最新那份读数的时间：重置了的那一行说的是「到点了」，不是哪一次读到的数
            // （实机：三个时间窗都已重置，下面却写着十七小时前的时间）。比它旧不少的那几行各写各的（`staleReadingTime`）。
            let live = windows.filter { !$0.didReset }
            let at = live.isEmpty ? nil : (live.compactMap(\.observedAt).max() ?? entry.at)
            let activeModels = currentSessionModels(for: tool)
            return AgentAccountLimits(tool: tool, limits: entry.limits,
                                      windows: AgentRateLimits.tightestFirst(windows, activeModels: activeModels),
                                      at: at)
        }
    }

    /// 装好状态栏转接（每个列表一次，之后起的会话才带 `--settings`），再读一遍状态栏的数据。列完会话后调。
    ///
    /// 往主机上放东西之前先问用户（`statusLineInstallApproval`）：只有这台主机上有记录、而且要装的工具才算，
    /// 一样都不要装就不问。不同意就不装、并删掉主机上已有的；没问到就什么都不动。两种情况读额度的探针都不跑，
    /// 额度只从不用写文件的地方读。
    func prepareStatusLines() async {
        if statusLineInstall == nil {
            let available = Set(availableTools)
            let candidates = parts.filter { available.contains($0.tool) }
            let approval = statusLineInstallApproval
            statusLineInstall = Task {
                var wanted: [any AgentHistorySource] = []
                for part in candidates where await part.wantsStatusLine() { wanted.append(part) }
                guard !wanted.isEmpty, let approval else { return }
                switch await approval() {
                case true?:
                    for part in wanted { await part.prepareStatusLine() }
                case false?:
                    // 拒绝了：加确认之前装过的也删掉，起会话的命令不带 --settings。
                    for part in wanted { await part.removeStatusLine() }
                case nil:
                    return
                }
            }
        }
        await statusLineInstall?.value
        await refreshStatusLines()
    }

    /// 重读状态栏的数据（侧栏底部露着时隔一会儿调一次：跑着的会话一直在写）。这一次读不到的（断线、读到半截）留着上次的，
    /// 不清掉：清掉了额度就空在那儿、直到下一次读成（实机反馈「有时获取不到、卡住」）。
    func refreshStatusLines() async {
        var found: [AgentHistoryTool: AgentStatusLineSnapshot] = [:]
        for part in parts {
            if let snapshot = await part.statusLineSnapshot() {
                found[part.tool] = snapshot
            } else if let previous = statusLines[part.tool] {
                found[part.tool] = previous
            }
        }
        if found != statusLines { statusLines = found }
        applyStatusLineWindow()
    }

    // MARK: - 正在看的会话的上下文

    /// 平台告诉它此刻看的那个会话是哪种工具的（控制台是 Claude Code，跑着的会话是它起的那种）。记录还找不到时
    /// （新会话还没发过话、记录没写出来）`currentSessionTool` 靠它：底部的额度照样放这种工具的。找到记录就以记录为准。
    var contextSessionTool: AgentHistoryTool?

    /// 平台告诉它此刻看的是哪个会话（iOS 的 Code 标签页里正露着一个跑着的会话的终端）。它的记录不一定开着：镜像 Mac 上
    /// 正跑着的会话就不选它的记录（实机：Duo 那一列只有额度、没有上下文）。nil = 看的就是开着的那份记录（或者什么都没看）。
    var contextSessionPath: String? {
        didSet {
            guard contextSessionPath != oldValue else { return }
            contextUsage = nil
            Task { await refreshContextUsage() }
        }
    }
    /// `contextSessionPath` 那个会话最后一次的用量和它的时间（记录没开着时自己读末尾一页得到）。
    private var contextUsage: (path: String, usage: AgentTurnUsage, at: Date?)?

    /// 正在看的会话（开着的记录，或 `contextSessionPath`）最后一轮的用量、它是哪种工具的、什么时候的。
    private var focusedTurnUsage: (tool: AgentHistoryTool, usage: AgentTurnUsage, at: Date?)? {
        if let transcript, contextSessionPath == nil || transcript.file.path == contextSessionPath {
            return transcript.latestUsage.map { (transcript.file.tool, $0.usage, $0.at) }
        }
        guard let contextUsage, contextUsage.path == contextSessionPath, let file = file(at: contextUsage.path) else {
            return nil
        }
        return (file.tool, contextUsage.usage, contextUsage.at)
    }

    /// 正在看的会话的文件（开着的记录，或 `contextSessionPath`）；没在看时为 nil。
    private var currentSessionFile: AgentHistorySessionFile? {
        if let transcript, contextSessionPath == nil || transcript.file.path == contextSessionPath {
            return transcript.file
        }
        return contextSessionPath.flatMap { file(at: $0) }
    }

    /// 正在看的会话是哪种工具的（开着的记录，或 `contextSessionPath`；记录还找不到时用平台给的 `contextSessionTool`）；
    /// 没在看时为 nil。额度优先放这种工具的。
    var currentSessionTool: AgentHistoryTool? { currentSessionFile?.tool ?? contextSessionTool }

    /// 正在看的会话（属于 `tool` 时）此刻在用的模型名，用于决定细分模型额度（如 Fable）是否参与「最紧」排序。
    /// 同时参考这个会话的状态栏（`/model` 切换立刻更新）与记录里最后一轮的模型（非 uTerm 启动或在别处续聊的会话），
    /// 取较新的一份；没在看这种工具的会话、或不知道模型时返回空。
    func currentSessionModels(for tool: AgentHistoryTool) -> [String] {
        guard let file = currentSessionFile, file.tool == tool else { return [] }
        let statusModel = statusLines[tool]?.model(forSession: file.sessionID)
        let turn = focusedTurnUsage.flatMap { $0.tool == tool ? $0 : nil }
        let turnModel = turn?.usage.model
        if let statusModel, !statusModel.names.isEmpty {
            // SFTP 文件修改时间只精确到秒，给 1 秒余量避免同一轮里被记录的毫秒时间戳反超。
            if let turnModel, let turnAt = turn?.at, let statusAt = statusModel.at,
               turnAt.timeIntervalSince(statusAt) > 1 {
                return [turnModel]
            }
            return statusModel.names
        }
        return turnModel.map { [$0] } ?? []
    }

    /// 侧栏底部、Duo 那一列显示的上下文：看着的会话的记录开着就用它的，否则用单独读到的。
    var currentContextUsage: AgentTurnUsage? {
        if let transcript, contextSessionPath == nil || transcript.file.path == contextSessionPath {
            return transcript.latestUsage?.usage
        }
        guard let contextUsage, contextUsage.path == contextSessionPath else { return nil }
        return contextUsage.usage
    }

    /// 这个会话 ID 的记录在哪（控制台此刻那个 Claude 会话 → 它的记录，交给 `contextSessionPath`）；列表里还没有为 nil。
    func path(forSessionID sessionID: String) -> String? {
        files.first { $0.sessionID == sessionID }?.path
    }

    /// 额度和上下文一起重读（露着它们的视图隔一会儿调一次，见 `agentUsageRefresh`）。
    func refreshUsage() async {
        await refreshStatusLines()
        await refreshContextUsage()
    }

    /// 正看着一个会话、它的记录没开着、上下文还没读到（读失败了、会话刚开还没有回应、列表还没列到它）：要尽快再读。
    var contextUsageMissing: Bool {
        guard let path = contextSessionPath, transcript?.file.path != path else { return false }
        return currentContextUsage == nil
    }

    /// 读 `contextSessionPath` 那个会话记录末尾的一页，取最后一次用量（窗口按状态栏记下的补上）。
    /// 读不到不重试，由露着它的视图按 `AgentUsageRefresh.delay` 隔一会儿再调（会话在跑，一直在长）。
    ///
    /// 它的记录开着时用量取记录里的（`currentContextUsage`），不另读一份。但记录只在看得见时才跟着文件末尾走：Mac 右边是
    /// 这个会话的终端、点进了子代理那一层时它不跟，数就停在打开记录那一刻，和单独读末尾的那一端对不上（实机「手机上和
    /// 电脑上显示的上下文数值不一致」）。所以没在跟时这里替它读一次末尾。
    func refreshContextUsage() async {
        if let transcript, contextSessionPath == nil || transcript.file.path == contextSessionPath {
            if !transcript.isFollowing { await transcript.catchUp() }
            return
        }
        guard let path = contextSessionPath, let file = file(at: path) else { return }
        guard let page = try? await source.transcript(for: file).loadPrevious(), contextSessionPath == path else { return }
        for item in page.items.reversed() {
            guard case .usage(var usage) = item.kind else { continue }
            if usage.contextWindow == nil {
                let snapshot = statusLines[file.tool]
                usage.contextWindow = snapshot?.contextWindow(forSession: file.sessionID)
                    ?? usage.model.flatMap { snapshot?.modelWindows[AgentStatusLineBridge.modelKey($0)] }
            }
            if contextUsage?.path != path || contextUsage?.usage != usage || contextUsage?.at != item.timestamp {
                contextUsage = (path, usage, item.timestamp)
            }
            return
        }
    }

    /// 状态栏知道窗口多大（Claude 的）而记录里不写：正在看的就是那个会话时，标题旁的上下文按它算百分比。
    private func applyStatusLineWindow() {
        guard let transcript else { return }
        let snapshot = statusLines[transcript.file.tool]
        let window = snapshot?.contextWindow(forSession: transcript.file.sessionID)
        if transcript.knownContextWindow != window { transcript.knownContextWindow = window }
        let models = snapshot?.modelWindows ?? [:]
        if transcript.knownModelWindows != models { transcript.knownModelWindows = models }
    }

    /// 合在一起的数据源拆开（不是合成的就是它自己）。
    var parts: [any AgentHistorySource] {
        (source as? AgentHistoryCompositeSource)?.sources ?? [source]
    }

    /// 建了数据源的工具（不管这台主机上有没有记录）。
    var configuredTools: [AgentHistoryTool] { parts.map(\.tool) }

    /// 某种工具的数据源；没有为 nil。
    func source(for tool: AgentHistoryTool) -> (any AgentHistorySource)? {
        parts.first { $0.tool == tool }
    }

    var isMultiTool: Bool { availableTools.count > 1 }

    /// 实际生效的「只看哪几种」（见 `AgentHistoryListing.effectiveTools`）。
    var effectiveTools: Set<AgentHistoryTool> {
        AgentHistoryListing.effectiveTools(shown: shownTools, available: availableTools)
    }

    /// 改「显示」里勾的工具：列表就地重筛（读过的信息都在，不重读），选中的会话被筛掉了就取消选中，有搜索就重搜。
    func setShownTools(_ tools: Set<AgentHistoryTool>?) {
        guard tools != shownTools else { return }
        shownTools = tools
        applyToolFilter()
        if let selectedFile, file(at: selectedFile.path) == nil { select(nil) }
        if let query = search?.query, !isListing, phase == .ready { startSearch(query) }
    }

    private func passesToolFilter(_ file: AgentHistorySessionFile) -> Bool {
        !isMultiTool || effectiveTools.contains(file.tool)
    }

    private func applyToolFilter() {
        let filtered = listedFiles.filter(passesToolFilter)
        guard filtered.map(\.path) != files.map(\.path) else { return }
        if !files.isEmpty, filtered.isEmpty {
            let message = "历史会话：按「显示」筛完一份都不剩（列到 \(listedFiles.count) 份，工具 "
                + "\(availableTools.map(\.rawValue).joined(separator: ","))，只看 "
                + "\(effectiveTools.map(\.rawValue).sorted().joined(separator: ","))）"
            AppLogger.notice(message, category: AgentHistoryLog.category)
        }
        setFiles(filtered)
        queued.removeAll()
        displayLimit = max(displayLimit, pageRows)
        rebuildListSnapshot()
        readPinnedMetadata()
        readActiveRunMetadata()
        fill()
    }

    private func setFiles(_ next: [AgentHistorySessionFile]) {
        files = next
        var index: [String: AgentHistorySessionFile] = [:]
        index.reserveCapacity(next.count)
        for file in next where index[file.path] == nil {
            index[file.path] = file
        }
        fileByPath = index
    }

    /// 搜索时不参与的工具：范围里有它的会话，但它的记录没法在主机上搜。
    var searchExcludedTools: [AgentHistoryTool] {
        let present = Set(files.map(\.tool))
        return AgentHistoryTool.allCases.filter { tool in
            present.contains(tool) && !(source(for: tool)?.supportsSearch ?? false)
        }
    }

    /// 终端当前目录落在哪个项目里：几种工具各问各的数据源（Claude Code 要按目录名换算），取离得最近的那个。
    private func findProject(containing directory: String, among found: [AgentHistoryProject]) async -> AgentHistoryProject? {
        var best: AgentHistoryProject?
        for part in parts {
            let mine = found.filter { $0.tool == part.tool }
            guard !mine.isEmpty, let hit = await part.project(containing: directory, among: mine) else { continue }
            if (hit.directory?.count ?? 0) > (best?.directory?.count ?? -1) { best = hit }
        }
        return best
    }

    /// 内存里有这份列表的缓存就当场换上（同步，在交给界面之前调：第一帧就是上次的完整列表，不先出「正在读取」）。
    /// 换上了之后 `start()` 只在后台重列。
    @discardableResult
    func applyCachedListing() -> Bool {
        guard phase == .loading, projects.isEmpty, let cacheKey,
              let cached = AgentHistoryListCache.shared.entry(cacheKey) else { return false }
        apply(cached)
        startsFromCache = true
        return true
    }
    @ObservationIgnored private var startsFromCache = false

    func start() async {
        if startsFromCache {
            startsFromCache = false
            await reload(showsLoading: false)
            return
        }
        guard phase == .loading, projects.isEmpty else { return }
        // 内存里没有就读盘上的（App 重开之后第一次打开）。
        if let cacheKey, let cached = await AgentHistoryListCache.shared.persistedEntry(cacheKey),
           phase == .loading, projects.isEmpty {
            // 上一次列到的先显示出来（行、标题都是上次读的），再在后台重列：重列不会让已经显示的行消失（`setScope`）。
            apply(cached)
            await reload(showsLoading: false)
        } else {
            await reload()
        }
    }

    private func apply(_ cached: AgentHistoryListCache.Entry) {
        projects = cached.projects
        availableTools = cached.availableTools
        metadata = cached.metadata
        metadataKeys = cached.metadataKeys
        metadataRevision += 1
        liveActivityRecorded = cached.liveActivity
        scope = .all
        listedFiles = cached.listedFiles
        setFiles(cached.listedFiles.filter(passesToolFilter))
        displayLimit = max(pageRows, cached.shownRows)
        phase = .ready
        rebuildListSnapshot()
        readPinnedMetadata()
        readActiveRunMetadata()
    }

    /// 把这一份列表记进缓存（只记「全部项目」的）。列完、列表多出行、关掉时调。
    /// 列表尚在加载元数据而可见行数为 0 时不覆盖旧缓存，避免重启落空。
    func storeInCache() {
        guard let cacheKey, scope == .all, phase == .ready else { return }
        let shown = min(displayLimit, listSnapshot.visibleFiles.count)
        if shown == 0, !listedFiles.isEmpty, (!inFlight.isEmpty || !queued.isEmpty || !pendingMetadata.isEmpty) {
            return
        }
        AgentHistoryListCache.shared.store(cacheKey, AgentHistoryListCache.Entry(
            projects: projects, availableTools: availableTools, listedFiles: listedFiles, metadata: metadata,
            metadataKeys: metadataKeys, shownRows: shown, liveActivity: liveActivityRecorded))
    }

    /// 重新列项目与会话。读过的信息按缓存键复用（文件没变就不再读）。
    /// `showsLoading: false`：列表照旧显示着、列完再换（Mac 的 Code 标签页在后台对新会话的记录时用，不让列表闪一下「正在读取」）。
    func reload(showsLoading: Bool = true) async {
        // 落盘的诊断（只有条数、耗时，没有路径与标题）：侧栏一下子空掉时，事后查是哪一趟重列、列到了什么。
        let started = ContinuousClock.now
        lastListingStarted = started
        reloadsInFlight += 1
        defer { reloadsInFlight -= 1 }
        let shownBefore = visibleFiles.count
        let filesBefore = files.count
        AppLogger.notice("历史会话：重列开始（\(showsLoading ? "前台" : "后台")，显示着 \(shownBefore) 行 / \(filesBefore) 份）",
                         category: AgentHistoryLog.category)
        defer {
            let message = "历史会话：重列结束（\(Self.elapsed(since: started))，\(phase.logName)，项目 \(projects.count)，"
                + "记录 \(filesBefore) → \(files.count)，显示 \(shownBefore) → \(visibleFiles.count)）"
            AppLogger.notice(message, category: AgentHistoryLog.category)
        }
        let hasVisibleContent = !listSnapshot.visibleFiles.isEmpty
        if showsLoading || phase != .ready { phase = .loading }
        do {
            let composite = source as? AgentHistoryCompositeSource
            // 侧栏已有缓存行可看、在后台静默重列时，跳过 patience 提前截断，等全部工具一次合入，消除两波跳动；
            // 冷启动无缓存时照旧优先交出快的工具。
            let found: [AgentHistoryProject]
            if let composite, !showsLoading, hasVisibleContent {
                found = try await composite.projects(waitsForAll: true)
            } else {
                found = try await source.projects()
            }
            projects = found
            toolFailures = await composite?.failures ?? [:]
            pendingTools = await composite?.pendingTools ?? []
            let present = Set(found.map(\.tool))
            // 这一趟列不出来的工具、还没列完的工具，上一次列到的会话留着（`setScope`）：它也照旧算这台主机上有记录的工具。
            // 不然几种工具都有记录时，按「显示」筛的那一步（`passesToolFilter`）又把留着的会话筛掉了，侧栏照样一下子空掉。
            let retained = Set(listedFiles.map(\.tool)).intersection(Set(toolFailures.keys).union(pendingTools))
            availableTools = AgentHistoryTool.allCases.filter { present.contains($0) || retained.contains($0) }
            if !toolFailures.isEmpty {
                // 落盘，事后查「侧栏怎么一下子空了」用。只写工具名，原因里可能有路径，不写。
                let tools = toolFailures.keys.map(\.rawValue).sorted().joined(separator: ",")
                AppLogger.notice("历史会话：重列时 \(tools) 列不出来，留着上一次列到的", category: AgentHistoryLog.category)
            }
            if !pendingTools.isEmpty { followPendingTools() }
            guard !found.isEmpty else {
                // 列完的几种一个项目都没有，还有没列完的：接着显示「正在读取」，等它列完。
                if !pendingTools.isEmpty { return }
                phase = .empty
                listedFiles = []
                setFiles([])
                queued.removeAll()
                pendingMetadata.removeAll()
                metadataCommitTask?.cancel()
                metadataCommitTask = nil
                rebuildListSnapshot()
                if let query = search?.query { startSearch(query) }
                return
            }
            if let preferredDirectory {
                currentProject = await findProject(containing: preferredDirectory, among: found)
            }
            let nextScope: Scope
            switch scope {
            case .project(let old):
                nextScope = found.first(where: { $0.id == old.id && $0.tool == old.tool }).map { project in
                    var project = project
                    project.directory = old.directory
                    return .project(project)
                } ?? currentProject.map(Scope.project) ?? .all
            case .all:
                nextScope = (files.isEmpty && followsCurrentProject ? currentProject.map(Scope.project) : nil) ?? .all
            }
            phase = .ready
            await setScope(nextScope)
            Task { await self.prepareStatusLines() }
        } catch {
            AppLogger.notice("历史会话：重列失败（\(AgentHistoryLog.kind(of: error))）", category: AgentHistoryLog.category)
            // 后台重列失败（断线、辅助程序重启）：列表照旧显示上一次列到的，下次再列。
            guard showsLoading || phase != .ready else { return }
            phase = .failed(error.localizedDescription)
            failWaitingSearch()
        }
    }

    /// 还没列完的工具列完了：再列一次（不闪「正在读取」），把它的会话并进来。同时只等一回。
    private func followPendingTools() {
        guard !followsPendingTools, let composite = source as? AgentHistoryCompositeSource else { return }
        followsPendingTools = true
        Task { [weak self] in
            await composite.waitForPending()
            guard let self else { return }
            self.followsPendingTools = false
            await self.reload(showsLoading: false)
        }
    }

    /// 日志里的耗时（毫秒）。
    nonisolated private static func elapsed(since start: ContinuousClock.Instant) -> String {
        let duration = ContinuousClock.now - start
        let ms = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        return String(format: "%.0f ms", ms)
    }

    /// 等着列表列完的搜索：列不出来就跟着失败。
    private func failWaitingSearch() {
        if search?.phase == .waiting { search?.phase = .failed(AgentHistoryText.searchListFailed) }
    }

    /// 切到某个项目或全部项目。
    func setScope(_ newScope: Scope) async {
        // 先记下原来的范围再换（以前换完才记，「换了范围」永远判不出来）。
        let previousScope = scope
        scope = newScope
        listGeneration += 1
        let generation = listGeneration
        queued.removeAll()
        isListing = true
        defer { if generation == listGeneration { isListing = false } }
        var listed: [AgentHistorySessionFile]
        switch newScope {
        case .project(let project):
            do {
                listed = try await source.sessions(in: project)
            } catch {
                guard generation == listGeneration else { return }
                phase = .failed(error.localizedDescription)
                failWaitingSearch()
                return
            }
        case .all:
            let asked = projects.count
            let tags = Dictionary(grouping: projects, by: \.tool).map { "\($0.key.rawValue) \($0.value.count)" }.sorted()
            let tagMessage = "历史会话：列会话前项目的工具分布 " + tags.joined(separator: "，")
            AppLogger.notice(tagMessage, category: AgentHistoryLog.category)
            let listing = await source.listAllSessions(in: projects)
            listed = listing.files
            let message = "历史会话：列全部项目（\(asked) 个）→ \(listing.files.count) 份，失败的项目 \(listing.failedProjects.count)，"
                + "列不出的工具 \(toolFailures.count)，原来的范围\(previousScope == .all ? "是" : "不是")全部"
            AppLogger.notice(message, category: AgentHistoryLog.category)
            // 这一趟有项目没列出来（断线、辅助程序重启）：它们上一次列到的会话留着，不能一下子从侧栏上消失。
            // 一种工具这一趟连项目都没列出来（`toolFailures`）也一样：它的会话留着上一次列到的。
            let failedTools = Set(toolFailures.keys).union(pendingTools)
            if !listing.failedProjects.isEmpty || !failedTools.isEmpty, previousScope == .all {
                let kept = listedFiles.filter {
                    listing.failedProjects.contains(AgentHistoryProjectKey($0.project)) || failedTools.contains($0.tool)
                }
                let present = Set(listed.map(\.path))
                listed += kept.filter { !present.contains($0.path) }
            }
        }
        guard generation == listGeneration else {
            AppLogger.notice("历史会话：这一趟列表作废（又有一趟重列或换了范围），列到 \(listed.count) 份",
                             category: AgentHistoryLog.category)
            return
        }
        let shownBefore = visibleFiles.count
        adopt(listed, sameRange: previousScope.isSameRange(as: newScope))
        if shownBefore > 0, visibleFiles.isEmpty {
            let message = "历史会话：换上新列表后一行都不显示了（\(newScope == .all ? "全部" : "一个项目")，"
                + "列到 \(listed.count) 份，筛完 \(files.count) 份，已读 \(resolvedCount)，"
                + "工具 \(availableTools.map(\.rawValue).joined(separator: ","))）"
            AppLogger.notice(message, category: AgentHistoryLog.category)
        }
        // 范围跟着项目选择器走：有搜索就在新的范围里重搜（列完了，不用等上面的 `defer`）。
        isListing = false
        if let query = search?.query { startSearch(query) }
    }

    /// 只重列这几份记录所在的项目，别的项目照旧（Code 标签页里跑着的会话：记录一直在写，侧栏那一行与终端顶上的标题
    /// 跟着 Claude Code 后来起的名字走）。已经显示着的行一行都不收（同后台重列）。正在列的时候不插一脚，下次再来。
    ///
    /// 其中有的已经不在列表里了（之前的一趟重列漏了它，比如辅助程序一时连不上、那种工具一份项目都没列出来）：
    /// 从列表里找不到它在哪个项目，只重列项目就永远补不回来，改成整个重列一次（不闪「正在读取」）。只在列全部项目时这样：
    /// 只列一个项目时，别的项目里的记录本来就不在列表里。
    func refreshProjects(containing paths: Set<String>) async {
        guard phase == .ready, !isListing, !paths.isEmpty else { return }
        let listed = Set(listedFiles.map(\.path))
        if scope == .all, !paths.isSubset(of: listed) {
            await reload(showsLoading: false)
            return
        }
        var projects: [AgentHistoryProjectKey: AgentHistoryProject] = [:]
        for file in listedFiles where paths.contains(file.path) { projects[AgentHistoryProjectKey(file.project)] = file.project }
        guard !projects.isEmpty else { return }
        let generation = listGeneration
        var fresh: [AgentHistorySessionFile] = []
        var refreshed: Set<AgentHistoryProjectKey> = []
        for (key, project) in projects {
            guard let listed = try? await source.sessions(in: project) else { continue }
            fresh += listed
            refreshed.insert(key)
        }
        // 这期间整个重列过（或换了范围）：那一趟的结果更新，这一份作废。
        guard generation == listGeneration, !isListing, !refreshed.isEmpty else { return }
        let kept = listedFiles.filter { !refreshed.contains(AgentHistoryProjectKey($0.project)) }
        let shownBefore = visibleFiles.count
        adopt(kept + fresh, sameRange: true, refreshed: Set(fresh.map(\.path)))
        if shownBefore > 0, visibleFiles.isEmpty {
            let message = "历史会话：重读 \(refreshed.count) 个项目后一行都不显示了（留着 \(kept.count) 份、新列 \(fresh.count) 份，"
                + "筛完 \(files.count) 份，已读 \(resolvedCount)）"
            AppLogger.notice(message, category: AgentHistoryLog.category)
        }
    }

    /// 针对指定工作目录与工具定向刷新项目（不截断为前 4 个最新项目），返回刚列出的会话并合并进当前列表。
    /// 供 Code 标签页等待新会话认领记录时调用：即使目标目录不是最近 4 个项目、或是首次使用的新目录也能立刻发现。
    @discardableResult
    func refreshProjects(forDirectories directories: Set<String>,
                         tools: Set<AgentHistoryTool>) async -> [AgentHistorySessionFile] {
        guard !tools.isEmpty else { return [] }
        let generation = listGeneration
        let normalizedDirs = Set(directories.map { ClaudeProjectPath.normalized($0) ?? $0 })
        var claudeEncoded: Set<String> = []
        for dir in normalizedDirs {
            claudeEncoded.insert(ClaudeProjectPath.encode(dir))
            if dir.hasPrefix("/private/") {
                claudeEncoded.insert(ClaudeProjectPath.encode(String(dir.dropFirst("/private".count))))
            } else if dir.hasPrefix("/var/") || dir.hasPrefix("/tmp/") || dir.hasPrefix("/etc/") {
                claudeEncoded.insert(ClaudeProjectPath.encode("/private" + dir))
            }
        }

        func matchingProjects(for tool: AgentHistoryTool, in pool: [AgentHistoryProject]) async -> [AgentHistoryProject] {
            let mine = pool.filter { $0.tool == tool }
            guard !mine.isEmpty else { return [] }
            var matched: [AgentHistoryProjectKey: AgentHistoryProject] = [:]
            for project in mine {
                if let dir = project.directory.flatMap(ClaudeProjectPath.normalized), normalizedDirs.contains(dir) {
                    matched[AgentHistoryProjectKey(project)] = project
                } else if tool == .claude, claudeEncoded.contains(project.id) {
                    matched[AgentHistoryProjectKey(project)] = project
                }
            }
            if let part = source(for: tool) {
                for dir in normalizedDirs {
                    if let hit = await part.project(containing: dir, among: mine) {
                        matched[AgentHistoryProjectKey(hit)] = hit
                    }
                }
            }
            return Array(matched.values)
        }

        var targets: [AgentHistoryProjectKey: AgentHistoryProject] = [:]
        var discoveredProjects: [AgentHistoryProject] = []
        for tool in tools {
            var pool = projects.filter { $0.tool == tool }
            if let part = source(for: tool), let latest = try? await part.projects() {
                discoveredProjects += latest
                pool = latest
            }
            var hits = await matchingProjects(for: tool, in: pool)
            // 如按目录对不上（例如 Codex 某些旧项目目录未知、或符号链目录换算不同），退回该工具最近改过的几个项目。
            if hits.isEmpty {
                hits = Array(pool.sorted(by: AgentHistoryProject.newestFirst).prefix(4))
            }
            for project in hits {
                targets[AgentHistoryProjectKey(project)] = project
            }
        }

        if !discoveredProjects.isEmpty, generation == listGeneration {
            var merged = Dictionary(projects.map { (AgentHistoryProjectKey($0), $0) }, uniquingKeysWith: { first, _ in first })
            for project in discoveredProjects { merged[AgentHistoryProjectKey(project)] = project }
            projects = merged.values.sorted(by: AgentHistoryProject.newestFirst)
        }

        var fresh: [AgentHistorySessionFile] = []
        var refreshed: Set<AgentHistoryProjectKey> = []
        for (key, project) in targets {
            guard let listed = try? await source.sessions(in: project) else { continue }
            fresh += listed
            refreshed.insert(key)
        }
        if generation == listGeneration, !isListing, !refreshed.isEmpty, phase == .ready, scope == .all {
            let kept = listedFiles.filter { !refreshed.contains(AgentHistoryProjectKey($0.project)) }
            adopt(kept + fresh, sameRange: true, refreshed: Set(fresh.map(\.path)))
        }
        return fresh
    }

    /// 将刚刚发现或认领到的单份会话记录立即写入列表与索引，无需等待整轮重列。
    func upsertSession(_ file: AgentHistorySessionFile, metadata info: AgentHistorySessionMetadata? = nil) {
        listedFiles.removeAll { $0.path == file.path }
        listedFiles.append(file)
        if !availableTools.contains(file.tool) {
            let present = Set(availableTools).union([file.tool])
            availableTools = AgentHistoryTool.allCases.filter { present.contains($0) }
        }
        if let info {
            metadata[file.path] = info
            metadataKeys[file.path] = file.cacheKey
            pendingMetadata[file.path] = nil
            failed.remove(file.path)
            metadataRevision += 1
        }
        listedFiles.sort(by: effectiveNewestFirst)
        setFiles(listedFiles.filter(passesToolFilter))
        if phase == .empty { phase = .ready }
        if info == nil, needsRead(file), !inFlight.contains(file.path) {
            queued.removeAll { $0.path == file.path }
            queued.insert(file, at: 0)
            pump()
        }
        rebuildListSnapshot()
        storeInCache()
    }

    /// 换上新列出来的记录。`sameRange`：是不是同一个范围的后台刷新（保留现有展示窗口行数）。
    /// `refreshed`：只重列了一部分时，刚列过的那些；nil = 全部重列过。
    private func adopt(_ listed: [AgentHistorySessionFile], sameRange: Bool, refreshed: Set<String>? = nil) {
        // 清理已过时的在途待提交元数据；未过时的留着一起生效。
        let incomingByPath = Dictionary(listed.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        for (path, pending) in pendingMetadata {
            if let nextFile = incomingByPath[path], let key = pending.key, key == nextFile.cacheKey {
                metadata[path] = pending.metadata
                metadataKeys[path] = key
                metadataRevision += 1
            }
        }
        pendingMetadata.removeAll()
        metadataCommitTask?.cancel()
        metadataCommitTask = nil

        if let refreshed {
            failed.subtract(refreshed)
            // Antigravity 的标题存在外部 SQLite 摘要库而非 transcript 文件里：局部刷新项目时放开它们的
            // `metadataKeys`，让 `AntigravityHistorySource.metadata(for:)` 直接叠上最新摘要标题（未改 transcript 时不重读文件）。
            for path in refreshed where incomingByPath[path]?.tool == .antigravity {
                metadataKeys[path] = nil
            }
        } else {
            failed.removeAll()
        }
        // 不再清空 `liveActivityRecorded`：只在文件已消失或记录元数据时间戳追上时裁剪，避免后台重列把刚跑完的会话掉下去。
        pruneLiveActivity(validPaths: Set(incomingByPath.keys))

        listedFiles = listed.sorted(by: effectiveNewestFirst)
        setFiles(listedFiles.filter(passesToolFilter))

        // 同一个范围里重列（后台）：保留原来展示窗口上限，滚到底读下一批途中赶上重列不压回。
        displayLimit = sameRange ? max(pageRows, displayLimit) : pageRows
        rebuildListSnapshot()

        // 展示窗口里没读过的、文件变了的优先排在队头读。
        let prioritySlice = files.prefix(min(files.count, displayLimit))
        for file in prioritySlice.reversed() where needsRead(file) {
            guard !inFlight.contains(file.path) else { continue }
            queued.removeAll { $0.path == file.path }
            queued.insert(file, at: 0)
        }
        readPinnedMetadata()
        readActiveRunMetadata()
        pump()
        fill()
        storeInCache()
        if let selectedFile, file(at: selectedFile.path) == nil { select(nil) }
    }

    /// 排序比较：优先用已知最后一条消息时间与实时活跃时间（大者），未知时退回文件修改时间；打平按 `newestFirst`。
    private func effectiveSortActivity(of file: AgentHistorySessionFile) -> Date {
        let base = metadata[file.path]?.lastActivity ?? pendingMetadata[file.path]?.metadata.lastActivity ?? file.modifiedAt
        if let live = liveActivityRecorded[file.path], live > base { return live }
        return base
    }

    private func effectiveNewestFirst(_ a: AgentHistorySessionFile, _ b: AgentHistorySessionFile) -> Bool {
        let left = effectiveSortActivity(of: a)
        let right = effectiveSortActivity(of: b)
        if left != right { return left > right }
        return AgentHistorySessionFile.newestFirst(a, b)
    }

    private func pruneLiveActivity(validPaths: Set<String>? = nil) {
        for (path, recorded) in liveActivityRecorded {
            if let validPaths, !validPaths.contains(path) {
                liveActivityRecorded[path] = nil
                continue
            }
            if let messageAt = metadata[path]?.lastActivity, messageAt >= recorded {
                liveActivityRecorded[path] = nil
            }
        }
    }

    /// 后面还有没展示的已读记录，或者还有未读/待提交元数据的记录（由 `listSnapshot` 预计算并参与 `@Observable` 通知）。
    var hasMore: Bool { listSnapshot.hasMore }

    /// 再往后展开一批：若本地已索引行充足则 0ms 立即展开，不足则触发增量读取。列表滚到底时调。
    ///
    /// 不再用 `shown >= targetRows` 阻断（`hiddenSessionIDs` / `continuedIn` 会把行数缩少导致死锁），
    /// 改为只在当前页确实仍在拉取元数据时节流。
    func loadMore() {
        guard hasMore else { return }
        if listSnapshot.allEligibleOrdered.count < displayLimit {
            if inFlight.isEmpty && queued.isEmpty && pendingMetadata.isEmpty {
                fill()
            }
            return
        }
        displayLimit += pageRows
        rebuildListSnapshot()
        fill()
        storeInCache()
    }

    /// 尚未提交的批次里，预计会新增多少条符合列出条件的行（防止 `fill` 过度排队）。
    private func pendingEligibleCount() -> Int {
        var count = 0
        for (path, pending) in pendingMetadata where metadata[path] == nil && pending.metadata.isListed {
            if let file = fileByPath[path], !hiddenSessionIDs.contains(file.sessionID) {
                count += 1
            }
        }
        return count
    }

    /// 窗口内有未读/变更记录，或有效行数还没够 `displayLimit` 就接着排队读。
    private func fill() {
        guard !files.isEmpty else { return }
        let haveEligible = listSnapshot.allEligibleOrdered.count + pendingEligibleCount()
        let deficit = max(0, displayLimit - haveEligible)
        let budget = deficit > 0
            ? max(metadataConcurrency, min(lookahead, deficit + metadataConcurrency))
            : lookahead

        var active = queued.count + inFlight.count
        let topWindow = min(files.count, displayLimit)
        for file in files.prefix(topWindow) where needsRead(file) {
            if active >= budget { break }
            if enqueue(file) { active += 1 }
        }
        if deficit > 0, active < budget, topWindow < files.count {
            for file in files[topWindow...] where needsRead(file) {
                if active >= budget { break }
                if enqueue(file) { active += 1 }
            }
        }
        pump()
    }

    @discardableResult
    private func enqueue(_ file: AgentHistorySessionFile) -> Bool {
        guard needsRead(file), !inFlight.contains(file.path),
              !queued.contains(where: { $0.path == file.path }) else { return false }
        queued.append(file)
        return true
    }

    /// 这一份的信息还没读过，或者读的是文件变之前的样子（大小、修改时间不一样了）。读失败过的这一趟不再读。
    private func needsRead(_ file: AgentHistorySessionFile) -> Bool {
        if let pending = pendingMetadata[file.path], pending.key == file.cacheKey { return false }
        return metadataKeys[file.path] != file.cacheKey && !failed.contains(file.path)
    }

    private func pump() {
        while inFlight.count < metadataConcurrency, !queued.isEmpty {
            let file = queued.removeFirst()
            inFlight.insert(file.path)
            Task { [source] in
                let result = try? await source.metadata(for: file)
                self.finished(file, result)
            }
        }
    }

    private func finished(_ file: AgentHistorySessionFile, _ result: AgentHistorySessionMetadata?) {
        inFlight.remove(file.path)
        // 读的时候文件又变了（例如活跃会话持续追加）：如果完全没有旧元数据，先用刚读到的作临时展示（不更新 metadataKeys），
        // 再重排入队，避免活跃文件一直变化导致列表长期空白。
        if let current = self.file(at: file.path), current.cacheKey != file.cacheKey {
            if let result, metadata[file.path] == nil, pendingMetadata[file.path] == nil {
                pendingMetadata[file.path] = (result, nil)
                scheduleMetadataCommit()
            }
            enqueue(current)
            pump()
            fill()
            return
        }
        if let result {
            failed.remove(file.path)
            pendingMetadata[file.path] = (result, file.cacheKey)
        } else if metadata[file.path] != nil || pendingMetadata[file.path] != nil {
            // 读过、这次重读失败（辅助程序一时连不上、断线）：留着上次读到的（标题不退回「（无标题）」），
            // 这一趟不再读，下次重列时再读（`failed` 在重列时清掉，`metadataKeys` 没跟上文件，还会再读）。
            failed.insert(file.path)
        } else {
            // 读不了的（文件刚被删、没权限）照样列着，标题显示文件名。不反复重试。
            failed.insert(file.path)
            let fallback = AgentHistorySessionMetadata(title: nil, isListed: true, lastDirectory: nil,
                                                       resumeDirectory: file.project.directory,
                                                       gitBranch: nil, lastActivity: nil)
            pendingMetadata[file.path] = (fallback, file.cacheKey)
        }
        pump()
        if pendingMetadata.count >= metadataBatchSize || (queued.isEmpty && inFlight.isEmpty) {
            commitPendingMetadata()
        } else {
            scheduleMetadataCommit()
            fill()
        }
    }

    private func scheduleMetadataCommit() {
        guard metadataCommitTask == nil, !pendingMetadata.isEmpty else { return }
        let delay = metadataBatchDelay
        metadataCommitTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.commitPendingMetadata()
        }
    }

    private func commitPendingMetadata() {
        metadataCommitTask?.cancel()
        metadataCommitTask = nil
        guard !pendingMetadata.isEmpty else {
            rebuildListSnapshot()
            fill()
            return
        }
        let batch = pendingMetadata
        pendingMetadata = [:]
        var changed = false
        for (path, entry) in batch {
            if metadata[path] != entry.metadata {
                metadata[path] = entry.metadata
                changed = true
            }
            if let key = entry.key {
                metadataKeys[path] = key
            }
        }
        pruneLiveActivity()
        if changed { metadataRevision += 1 }
        rebuildListSnapshot()
        fill()
        if !listSnapshot.visibleFiles.isEmpty || (queued.isEmpty && inFlight.isEmpty) {
            storeInCache()
        }
    }

    private func rebuildListSnapshot() {
        let next = AgentHistoryListSnapshot(
            files: files,
            metadata: metadata,
            hiddenSessionIDs: hiddenSessionIDs,
            activeRunPaths: activeRunPaths,
            liveSessions: liveSessions,
            displayLimit: displayLimit,
            hasPendingMetadata: !pendingMetadata.isEmpty,
            failedPaths: failed,
            activity: lastActivity(of:))
        if next != listSnapshot {
            listSnapshot = next
            snapshotRevision += 1
        } else if cachedGroups?.metadataRevision != metadataRevision {
            cachedGroups = nil
        }
    }

    // MARK: - 删除

    /// 这一份能不能删（它那种工具的数据源能删）。
    func canDelete(_ file: AgentHistorySessionFile) -> Bool {
        source(for: file.tool)?.supportsDelete ?? false
    }

    /// 删掉一个会话在主机上的记录（用户确认过），删掉了就从列表、置顶、搜索结果里拿掉；正开着的关掉。
    /// 列表上的一行可能是「接着往下聊」串起来的几份（`AgentHistoryContinuation`）：前面那几份一起删，不然删了这一行，
    /// 之前那段又冒出来。删不掉照常抛，列表不动（前面那几份删到一半失败的，删掉了的照样拿掉）。
    func delete(_ file: AgentHistorySessionFile) async throws {
        guard let part = source(for: file.tool), part.supportsDelete else { throw AgentHistoryDeleteError.unsupported }
        var parts: [AgentHistorySessionFile] = []
        var current = file
        while let previous = listSnapshot.continuation.previous(of: current),
              !parts.contains(where: { $0.path == previous.path }) {
            parts.append(previous)
            current = previous
        }
        try await part.delete(file)
        forget(file)
        for previous in parts {
            try await part.delete(previous)
            forget(previous)
        }
    }

    func canRename(_ file: AgentHistorySessionFile) -> Bool {
        source(for: file.tool)?.supportsRename ?? false
    }

    /// 改会话的名字（写回记录）。列表那一行、对话顶上的标题马上换，不等重读；空的名字不改。改不了照常抛，标题不动。
    func rename(_ file: AgentHistorySessionFile, to title: String) async throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let part = source(for: file.tool), part.supportsRename else { throw AgentHistoryDeleteError.renameUnsupported }
        try await part.rename(file, to: trimmed)
        metadata[file.path]?.title = trimmed
        metadataRevision += 1
        rebuildListSnapshot()
        storeInCache()
    }

    /// 一份记录已经从主机上删掉了：内存里关于它的都拿掉，不等下一次重列。
    private func forget(_ file: AgentHistorySessionFile) {
        let path = file.path
        if selectedFile?.path == path { select(nil) }
        listedFiles.removeAll { $0.path == path }
        setFiles(files.filter { $0.path != path })
        metadata[path] = nil
        metadataKeys[path] = nil
        pendingMetadata[path] = nil
        liveActivityRecorded[path] = nil
        recentTranscripts.removeAll { $0.model.file.path == path }
        if prefetched?.file.path == path { prefetched = nil }
        queued.removeAll { $0.path == path }
        failed.remove(path)
        search?.sessions.removeAll { $0.file.path == path }
        metadataRevision += 1
        rebuildListSnapshot()
        // 同一个会话（工具 + ID）别处还有一份记录（回退过的 Codex 线程）就还留着置顶。
        let key = AgentHistoryPinKey(file)
        if let pins, pins.isPinned(key), self.file(for: key) == nil { pins.unpin(key) }
        fill()
        storeInCache()
    }

    /// 列表（`files`）里这一份记录；没列到（还没重列、被「显示」筛掉）或 `path` 为 nil 时为 nil（$O(1)$）。
    /// 选中的会话必须在 `files` 里：重列、改「显示」时不在里面的选中会被取消（`setShownTools`、`adopt`）。
    func file(at path: String?) -> AgentHistorySessionFile? {
        guard let path else { return nil }
        return fileByPath[path]
    }

    /// 列表里对上这个键（工具 + 会话 ID）的记录；同一个键有好几份时取第一份（$O(1)$）。
    func file(for key: AgentHistoryPinKey?) -> AgentHistorySessionFile? {
        guard let key else { return nil }
        return listSnapshot.continuation.file(for: key)
    }

    /// 按工具 + 会话 ID（不分大小写）$O(1)$ 查列表里的记录。
    func file(tool: AgentHistoryTool, sessionID: String) -> AgentHistorySessionFile? {
        listSnapshot.continuation.file(tool: tool, sessionID: sessionID)
    }

    func select(_ file: AgentHistorySessionFile?) {
        guard file?.path != selectedFile?.path else { return }
        open(file, at: nil)
    }

    /// 列表里这个会话那一行该用的更新的时间：正开着的取对话已加载内容里最新那条的（实时跟随时跟着变），看过又切走的
    /// 或主机上看到它在干活的取记下的。不比列表里记的（`recordedActivity`）新就是 nil。
    ///
    /// 「正开着的」按 `transcript` 自己是哪份记录认，不按 `selectedFile`：`open` 里先换 `selectedFile`、后换 `transcript`，
    /// 中间重排列表的那一下按 `selectedFile` 认，会把上一份对话读到的时间算到刚选中的这一行上——它和上一次选中的那行
    /// 成了同一刻，跳到那行的正下方（用户报的：点一行它就往上挪）。
    func liveActivity(of file: AgentHistorySessionFile) -> Date? {
        var latest = liveActivityRecorded[file.path]
        if let transcript, transcript.file.path == file.path, let open = transcript.lastActivity,
           latest.map({ open > $0 }) ?? true {
            latest = open
        }
        guard let latest, latest > recordedActivity(of: file) else { return nil }
        return latest
    }

    /// 列表里记的最后活跃：读到的最后一条消息的时间；还没读到（信息没读过）才用文件修改时间。不直接用修改时间：
    /// Claude Code 会往结束了的会话末尾补写簿记行，修改时间一刷新，几天前的会话就跳到最上面，和行上写的时间对不上
    /// （行上写的一直是最后一条消息的时间，实机「排序很乱」）。
    func recordedActivity(of file: AgentHistorySessionFile) -> Date {
        metadata[file.path]?.lastActivity ?? file.modifiedAt
    }

    /// 侧栏排序、按日期分组、行上写的时间都用它：最后一条消息的时间（`recordedActivity`）与 `liveActivity` 取新的。
    func lastActivity(of file: AgentHistorySessionFile) -> Date {
        liveActivity(of: file) ?? recordedActivity(of: file)
    }

    /// 记录一次实时活跃时间（只增不减），仅当确实影响列表排序或可见集合时更新快照。
    private func recordLiveActivity(_ date: Date, for path: String) {
        if liveActivityRecorded[path].map({ date > $0 }) ?? true {
            liveActivityRecorded[path] = date
            rebuildListSnapshot()
        }
    }

    /// 要换掉正开着的对话了：记下在它里面读到的最新时间。
    private func rememberActivity() {
        guard let transcript, let seen = transcript.lastActivity else { return }
        let path = transcript.file.path
        if liveActivityRecorded[path].map({ seen > $0 }) ?? true {
            liveActivityRecorded[path] = seen
            rebuildListSnapshot()
        }
    }

    /// 打开一份对话：`hit` 为 nil 从末尾打开，否则从命中那一行打开并高亮它。
    private func open(_ file: AgentHistorySessionFile?, at hit: AgentHistorySearchHit?) {
        rememberActivity()
        selectedFile = file
        stopFollowingAll()
        keepCurrentTranscript(replacedBy: file)
        subagentStack = []
        // 按下时先读着的那份：选的就是它（从末尾打开）才用，选了别的就不要了。
        let pressed = hit == nil && prefetched?.file.path == file?.path ? prefetched : nil
        prefetched = nil
        guard let file else {
            transcript = nil
            return
        }
        if hit == nil, let kept = takeRecentTranscript(for: file) {
            kept.prepareForReopen()
            transcript = kept
            applyStatusLineWindow()
            updateFollowing()
            return
        }
        let model = pressed ?? AgentTranscriptModel(
            file: file,
            pager: hit.map { source.transcript(for: file, around: $0.anchor) } ?? source.transcript(for: file),
            source: source, target: .session(file), followTiming: followTiming, opensAt: hit?.itemID)
        model.onActivity = { [weak self] date in
            self?.recordLiveActivity(date, for: file.path)
        }
        transcript = model
        // 先读着的那份第一页可能已经回来了：它读到的时间这时才记（没选它就不动列表）。记在换上 `transcript` 之后：
        // 记的时候会重排列表，那一下选中的和开着的要是同一份。
        if let seen = model.lastActivity { recordLiveActivity(seen, for: file.path) }
        applyStatusLineWindow()
        updateFollowing()
        if pressed == nil { Task { await model.loadEarlier() } }
    }

    /// 鼠标在这一行上按下了、还没松手（Mac 的侧栏，点按在松手时才算数）：先把它的第一页读着。松手选中它时接着用
    /// 这一份，按下到松手那一百来毫秒不白等；没选它（拖去置顶、松在别处、选了别的）就丢掉。已经开着、留着的不读。
    func prefetch(_ file: AgentHistorySessionFile) {
        let path = file.path
        guard path != selectedFile?.path, prefetched?.file.path != path,
              !recentTranscripts.contains(where: { $0.model.file.path == path }) else { return }
        let model = AgentTranscriptModel(file: file, pager: source.transcript(for: file), source: source,
                                         target: .session(file), followTiming: followTiming)
        prefetched = model
        Task { await model.loadEarlier() }
    }

    /// 按下时先读着的是哪一份（测试看）。
    var prefetchedPath: String? { prefetched?.file.path }

    /// 按下时先读着的那份第一页回来了没有（测试看：等它回来再松手）。
    var prefetchedHasFirstPage: Bool { prefetched?.hasFirstPage ?? false }

    /// 要换掉正开着的主对话了：值得留的留下（`recentTranscripts`）。换成同一份记录的另一种开法（从命中处打开、
    /// 「跳到最新」）时不留：那是要重读。
    private func keepCurrentTranscript(replacedBy next: AgentHistorySessionFile?) {
        guard let transcript, transcript.canBeKept, transcript.file.path != next?.path else { return }
        let path = transcript.file.path
        recentTranscripts.removeAll { $0.model.file.path == path }
        recentTranscripts.append(RecentTranscript(model: transcript, size: file(at: path)?.size ?? transcript.file.size))
        if recentTranscripts.count > AgentTranscriptLimits.keptTranscripts {
            recentTranscripts.removeFirst(recentTranscripts.count - AgentTranscriptLimits.keptTranscripts)
        }
    }

    /// 留着的这一份对话，拿出来接着用；没留过、或者切走之后文件长了一页以上的为 nil（后者连同留着的一起丢掉）。
    private func takeRecentTranscript(for file: AgentHistorySessionFile) -> AgentTranscriptModel? {
        guard let index = recentTranscripts.firstIndex(where: { $0.model.file.path == file.path }) else { return nil }
        let kept = recentTranscripts.remove(at: index)
        guard file.size <= kept.size + UInt64(AgentTranscriptLimits.pageBytes) else { return nil }
        return kept.model
    }

    /// 留着几份看过的对话（测试看）。
    var recentTranscriptCount: Int { recentTranscripts.count }

    /// 点了一条命中：打开那份对话并停在那一条上。已经开着、那一条也已经读进来了就只是滚过去。
    func openHit(_ hit: AgentHistorySearchHit, in session: AgentHistorySearchSession) {
        if metadata[session.file.path] == nil {
            metadata[session.file.path] = session.metadata
            metadataKeys[session.file.path] = session.file.cacheKey
            metadataRevision += 1
            rebuildListSnapshot()
        }
        if selectedFile?.path == session.file.path, let transcript, transcript.items.contains(where: { $0.id == hit.itemID }) {
            if !subagentStack.isEmpty {
                for level in subagentStack { level.setFollowing(false) }
                subagentStack = []
                updateFollowing()
            }
            transcript.focus(on: hit.itemID)
            return
        }
        open(session.file, at: hit)
    }

    /// 从命中处打开的对话换回普通的从末尾打开（「跳到最新」）。
    func jumpToLatest() {
        guard let file = selectedFile else { return }
        reopen(file)
    }

    /// 这一份重新从末尾读（会话刚跑完、「跳到最新」）：正开着的、留着的那份都不接着用。
    func reopen(_ file: AgentHistorySessionFile) {
        recentTranscripts.removeAll { $0.model.file.path == file.path }
        prefetched = nil
        open(file, at: nil)
    }

    // MARK: - 搜索

    /// 一次搜索的状态。有它时列表区显示搜索结果。
    struct Search: Equatable {
        enum Phase: Equatable {
            /// 范围里的会话还在列，列完马上搜。
            case waiting
            case searching
            case finished
            /// 用户点了取消。
            case stopped
            case failed(String)
        }

        let query: AgentHistorySearchQuery
        var phase: Phase
        var sessions: [AgentHistorySearchSession] = []
        var searched = 0
        var total = 0
        /// 命中到了上限，后面没再找。
        var truncated = false
        /// 范围里有这么多份压缩过的记录没搜：主机上没有解压的工具（Codex 的旧记录要 `zstd`）。
        var unsearched = 0

        var hitCount: Int { sessions.reduce(0) { $0 + $1.hits.count } }
        var isRunning: Bool { phase == .waiting || phase == .searching }
    }

    /// 搜索框里的字（界面绑定）。改了（和搜着的不一样了）或者清空，就丢掉在途的搜索与结果，回到列表。
    /// 只在内存里：不存「最近搜索」。
    var searchText = "" {
        didSet {
            guard searchText != oldValue else { return }
            searchProblem = nil
            if let search, searchText.trimmingCharacters(in: .whitespacesAndNewlines) != search.query.text {
                cancelSearch()
                self.search = nil
            }
        }
    }
    private(set) var search: Search?
    /// 按回车时搜索词不合规矩（太短、太长、有控制字符）。
    private(set) var searchProblem: AgentHistorySearchQuery.Problem?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchGeneration = 0

    /// 按回车：搜。每次搜索都是主机上的命令，所以不随着打字搜。
    func submitSearch() {
        switch AgentHistorySearchQuery.validate(searchText) {
        case .failure(let problem):
            cancelSearch()
            search = nil
            searchProblem = problem
        case .success(let query):
            searchProblem = nil
            startSearch(query)
        }
    }

    /// 停下在途的搜索，已经出来的结果留着。
    func stopSearch() {
        guard let current = search, current.isRunning else { return }
        cancelSearch()
        search?.phase = .stopped
    }

    /// 清空搜索框：回到原来的列表（选中的会话、滚动位置都还在）。
    func clearSearch() {
        searchText = ""
        cancelSearch()
        search = nil
        searchProblem = nil
    }

    private func cancelSearch() {
        searchGeneration += 1
        searchTask?.cancel()
        searchTask = nil
    }

    private func startSearch(_ query: AgentHistorySearchQuery) {
        cancelSearch()
        guard allowsSearch else {
            search = Search(query: query, phase: .failed(AgentHistoryText.searchCannotExecute))
            return
        }
        // 范围里的会话还没列完：等 `setScope` 列完再来。
        guard !isListing, phase != .loading else {
            search = Search(query: query, phase: .waiting)
            return
        }
        // 范围里的会话全是不能搜的工具的：不发命令，直接说明。
        let excluded = searchExcludedTools
        if !files.isEmpty, Set(files.map(\.tool)).isSubset(of: excluded) {
            search = Search(query: query, phase: .failed(AgentHistoryText.searchUnsupported(excluded)))
            return
        }
        search = Search(query: query, phase: .searching, total: files.count)
        let generation = searchGeneration
        let files = self.files
        let source = self.source
        let limits = searchLimits
        searchTask = Task { [weak self] in
            // 先问一句有没有搜不了的（数据源在列表那一步多半已经知道了，不另外费时间）。
            var unsearched = 0
            for tool in Set(files.map(\.tool)) {
                guard let reporter = self?.source(for: tool) as? any AgentHistorySearchCoverageReporting else { continue }
                unsearched += await reporter.searchCoverage(of: files.filter { $0.tool == tool }).unsearchable
            }
            self?.noteUnsearched(unsearched, generation: generation)
            do {
                try await source.search(query, in: files, limits: limits) { [weak self] event in
                    await self?.apply(event, generation: generation)
                }
            } catch {
                self?.searchFailed(error, generation: generation)
            }
        }
    }

    private func apply(_ event: AgentHistorySearchEvent, generation: Int) {
        guard generation == searchGeneration, var current = search else { return }
        switch event {
        case .progress(let searched, let total):
            current.searched = searched
            current.total = total
        case .session(let session):
            // 几种工具同时搜，各路报来的先后穿插：按会话的新旧插进去（同一种工具本来就是新的先报，顺序不变）。
            let index = current.sessions.firstIndex { $0.file.modifiedAt < session.file.modifiedAt }
            current.sessions.insert(session, at: index ?? current.sessions.endIndex)
        case .finished(let truncated):
            current.truncated = truncated
            current.phase = .finished
            searchTask = nil
        }
        search = current
    }

    private func noteUnsearched(_ count: Int, generation: Int) {
        guard generation == searchGeneration, count > 0 else { return }
        search?.unsearched = count
    }

    private func searchFailed(_ error: any Error, generation: Int) {
        guard generation == searchGeneration, search != nil else { return }
        searchTask = nil
        if error is CancellationError { return }
        search?.phase = .failed(AgentHistoryText.searchFailure(error))
    }

    // MARK: - 主机上正在运行的会话

    /// 主机上正在运行的会话（`AgentHistorySource.liveSessions`，不管在哪开的）。列表露着时隔几秒读一次
    /// （`setLiveSessionsVisible`）；读不到（断线、辅助程序重启）留着上一次的，不清空。只用来排序与在行的右端标状态。
    private(set) var liveSessions: [AgentLiveSession] = []
    /// 多久读一次（测试换成不真睡的）。
    @ObservationIgnored var liveTiming = AgentHistoryLiveTiming.standard
    @ObservationIgnored private var livePolling: Task<Void, Never>?

    /// 记录路径 → 主机上那个会话此刻的状态（直接从预计算快照读取，$O(1)$）。
    var hostRunStatuses: [String: CodeRunStatus] { listSnapshot.hostRunStatuses }

    /// 读一次。读到了返回 true（没变且顺序未变时不动 `listSnapshot`，列表不重画）；读不到留着上一次的，返回 false。
    /// `now`：这一趟读到的时刻（测试给定）。
    @discardableResult
    func refreshLiveSessions(now: Date = Date()) async -> Bool {
        guard let found = try? await source.liveSessions() else { return false }
        let ordered = AgentLiveSession.ordered(found)
        let liveChanged = ordered != liveSessions
        if liveChanged { liveSessions = ordered }
        let statuses = AgentHistoryLiveRuns.statuses(ordered, index: listSnapshot.continuation)
        let activityChanged = noteWorkingSessions(at: now, statuses: statuses)
        if liveChanged || activityChanged {
            let previous = listSnapshot
            rebuildListSnapshot()
            if listSnapshot != previous { storeInCache() }
        }
        return true
    }

    /// 主机上正在干活的会话：最后活跃时间记成这一刻（只增不减）。记录的修改时间要等下一次重列才新，不记的话在跑的会话排不上去；
    /// 跑完了（停在输入框、等人、退出）不再更新，行停在最后一次看到它干活的位置，不往下跳。
    @discardableResult
    private func noteWorkingSessions(at now: Date, statuses: [String: CodeRunStatus]) -> Bool {
        var changed = false
        for (path, status) in statuses {
            guard case .program(let record) = status, record.state == .working else { continue }
            if liveActivityRecorded[path].map({ $0 < now }) ?? true {
                liveActivityRecorded[path] = now
                changed = true
            }
        }
        return changed
    }

    /// 平台告诉它列表现在露没露着：Mac 是侧栏摆着（收成窄轨、切走了标签页、App 进了后台都不算），iOS 是标签在前台、
    /// 列表在屏上、App 不在后台。露着时马上读一次，之后隔 `liveTiming.interval` 读一次，读不到逐次拉长；不露就停。
    /// 跑不了命令的主机（`allowsSearch` 为 false）不读。
    func setLiveSessionsVisible(_ visible: Bool) {
        guard visible, allowsSearch else {
            livePolling?.cancel()
            livePolling = nil
            return
        }
        guard livePolling == nil else { return }
        let timing = liveTiming
        livePolling = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let succeeded = await self?.refreshLiveSessions() else { return }
                failures = succeeded ? 0 : failures + 1
                do { try await timing.sleep(timing.delay(afterFailures: failures)) } catch { return }
            }
        }
    }

    /// 正在定时读（测试看）。
    var isPollingLiveSessions: Bool { livePolling != nil }

    // MARK: - 列表露出来时跟上主机

    /// 隔多久重列（测试换成短的）。
    @ObservationIgnored var relistTiming = AgentHistoryRelistTiming.standard

    @ObservationIgnored private var relistPolling: Task<Void, Never>?
    /// 上一次整个重列是什么时候开始的（`reload`；只重列几个项目的 `refreshProjects` 不算）。nil = 还没列过。
    @ObservationIgnored private var lastListingStarted: ContinuousClock.Instant?
    /// 正在跑的 `reload` 有几趟（列项目那一步还不算 `isListing`）。
    @ObservationIgnored private var reloadsInFlight = 0

    /// 平台告诉它列表现在露没露着（露着的意思同 `setLiveSessionsVisible`，主机上在跑的会话照它读）。
    ///
    /// 另外跟上主机上的记录：别的设备删了会话、新起了会话，这一端开着的列表原来只在下拉刷新、本设备的会话跑完时才重列
    /// （用户报的：Mac 上删了一个会话，iOS 上开着的 Code 标签页里它一直还在）。露出来时离上一次列表超过
    /// `relistTiming.staleAfter` 就悄悄重列一次（不闪「正在读取」），露着的时候隔 `interval` 再看一次；不露就停。
    /// 列目录不用跑命令，只许 SFTP 的主机也照样重列。
    func setListVisible(_ visible: Bool) {
        setLiveSessionsVisible(visible)
        guard visible else {
            relistPolling?.cancel()
            relistPolling = nil
            return
        }
        guard relistPolling == nil else { return }
        let timing = relistTiming
        relistPolling = Task { [weak self] in
            while !Task.isCancelled {
                guard await self?.relistIfStale() != nil else { return }
                do { try await timing.sleep(timing.interval) } catch { return }
            }
        }
    }

    /// 露着时在定时看要不要重列（测试看）。
    var isPollingRelist: Bool { relistPolling != nil }

    /// 离上一次列表够久了就悄悄重列。还没列过（刚打开，`start` 正要列）、正在列、搜着（重列会把搜索在主机上整个重跑一遍）、
    /// 停在失败页（等用户点「重试」）都不动。
    private func relistIfStale() async {
        guard phase == .ready || phase == .empty, !isListing, reloadsInFlight == 0, search == nil,
              let lastListingStarted, ContinuousClock.now - lastListingStarted >= relistTiming.staleAfter else { return }
        await reload(showsLoading: false)
    }

    // MARK: - 实时跟随

    /// 平台告诉它对话现在看不看得见：Mac 是窗口开着且没缩到程序坞，iOS 是标签在前台且 App 不在后台。
    /// 看得见时只有正在显示的那一层（`displayedTranscript`）盯着文件末尾，别的层都停。
    func setTranscriptVisible(_ visible: Bool) {
        guard visible != transcriptVisible else { return }
        transcriptVisible = visible
        updateFollowing()
    }

    private func updateFollowing() {
        let top = displayedTranscript
        for level in [transcript].compactMap({ $0 }) + subagentStack {
            level.setFollowing(transcriptVisible && level === top)
        }
    }

    private func stopFollowingAll() {
        transcript?.setFollowing(false)
        for level in subagentStack { level.setFollowing(false) }
    }

    /// 正在显示的那一层：点进了子代理就是最里面那份，否则是主对话。
    var displayedTranscript: AgentTranscriptModel? { subagentStack.last ?? transcript }

    /// 从正在显示的那一层点进它派出的一个子代理。只读，没有「继续这个会话」。
    func openSubagent(_ link: AgentSubagentLink) {
        guard let parent = displayedTranscript else { return }
        let model = AgentTranscriptModel(file: parent.file, pager: source.subagentTranscript(for: link.file),
                                         source: source, target: .subagent(link.file), subagent: link,
                                         followTiming: followTiming)
        subagentStack.append(model)
        updateFollowing()
        Task { await model.loadEarlier() }
    }

    /// 返回上一层（最里面那份子代理记录关掉，内容随之丢掉）。
    func closeSubagent() {
        guard !subagentStack.isEmpty else { return }
        subagentStack.removeLast().setFollowing(false)
        updateFollowing()
    }

    /// 在终端里继续选中的会话要敲的命令。目录用记录里对得上项目的那个，对不上用终端当前目录对上的项目目录。
    func resumeCommand(for file: AgentHistorySessionFile) -> (command: String, directory: String)? {
        let info = metadata[file.path]
        let directory = info?.resumeDirectory ?? file.project.directory
            ?? (currentProject?.id == file.project.id && currentProject?.tool == file.tool ? currentProject?.directory : nil)
        guard let directory, let source = source(for: file.tool),
              let command = source.resumeCommand(sessionID: file.sessionID, directory: directory) else {
            return nil
        }
        return (command, directory)
    }

    /// 在 `directory` 里新开一个某种工具的会话要敲的命令；那种工具不在终端里用、或者目录不合法为 nil。
    func newSessionCommand(tool: AgentHistoryTool, directory: String) -> String? {
        source(for: tool)?.newSessionCommand(directory: directory)
    }

    /// 新开一个会话：命令行收得了会话 ID 的工具（Claude Code 的 `--session-id`）先定好 ID，带着它起；
    /// 收不了的退回普通的新会话命令，`sessionID` 为 nil（事后再去对记录）。
    func newSessionLaunch(tool: AgentHistoryTool, directory: String) -> (command: String, sessionID: String?)? {
        let sessionID = UUID().uuidString.lowercased()
        if let command = source(for: tool)?.newSessionCommand(directory: directory, sessionID: sessionID) {
            return (command, sessionID)
        }
        return newSessionCommand(tool: tool, directory: directory).map { ($0, nil) }
    }

    /// 「＋」新会话能选的工具：这台主机上有记录的（一种都没有就是建了数据源的那几种），能在终端里新开的。
    func newSessionTools(directory: String?) -> [AgentHistoryTool] {
        guard let directory else { return [] }
        let candidates = availableTools.isEmpty ? configuredTools : availableTools
        return candidates.filter { newSessionCommand(tool: $0, directory: directory) != nil }
    }
}

/// 对话里一次派子代理的调用对上的那份记录。
nonisolated struct AgentSubagentLink: Equatable, Sendable {
    let file: AgentSubagentFile
    var agentType: String?
    var description: String?
}

/// 一份对话：从末尾开始，往上翻一页读一页。主对话与子代理的记录都是它（`subagent` 不为 nil 的是后者）。
///
/// 实时跟随：看得见（`setFollowing(true)`）且末尾已经读过时，每 `followTiming.interval` 看一次文件末尾，新写进来的条目
/// 接在后面（按 ID 去重，新来的工具结果挂回前面的调用）；文件变短就整份从末尾重读。读失败不报错，安静地退避。
///
/// 派子代理的调用要对上它的记录（`subagentLinks`）：读到了派子代理的调用才去列 `subagents(of:)`（懒，列表阶段不碰）；
/// 先按调用结果里报的子代理 ID 对，对不上的（结果还没读到、太大没解析、老版本没报）再读子代理附带的信息文件，
/// 一次最多读 `infoConcurrency` 份、对上了就停，不会一口气把几百份都读了。对不上的不给入口，不报错。
@MainActor
@Observable
final class AgentTranscriptModel {
    let file: AgentHistorySessionFile
    /// 这是哪一份记录。
    let target: AgentTranscriptTarget
    /// 子代理的记录：是从哪次调用点进来的。主对话为 nil。
    let subagent: AgentSubagentLink?
    private(set) var items: [AgentTranscriptItem] = []
    private(set) var reachedStart = false
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    /// 每次往前加了一页就 +1，界面据此把滚动位置留在原来那条上。
    private(set) var prependGeneration = 0
    /// 打开时读进来的那一页的第一条：从它往后（这一页，加上之后接在末尾的）是「末尾这一段」，界面把这一段整段排、不进懒栈，
    /// 打开时才停得到最后一条（`AgentTranscriptMessages`）。往前加页时这一条可能没了（落单的工具结果挂到了更早那页的
    /// 调用上），换成这一段里还在的第一条。
    private(set) var tailStartID: String?
    /// 派子代理的调用（按 `toolUseID`）→ 它的记录。对不上的没有。
    private(set) var subagentLinks: [String: AgentSubagentLink] = [:]
    /// 每次在末尾接上了新条目就 +1，界面据此决定跟着滚到底，还是提示「有新消息」。
    private(set) var appendGeneration = 0
    /// 最近一段时间里文件在变（`followTiming.activeWindow` 内读到过新内容）：标题处的「正在更新」。
    private(set) var isUpdating = false
    /// 末尾来了新条目，而用户正往上翻着、没跟到底：底部的「有新消息」。
    private(set) var hasNewBelow = false
    /// 后面已经读到文件末尾了。从末尾打开的一开始就是；从搜索命中处打开的，往后一页页读（`loadLater`）到末尾才是，
    /// 这之后才接上实时跟随。
    private(set) var reachedEnd: Bool
    /// 是不是从搜索命中处打开的（「跳到最新」只对它有意义）。
    let opensAtHit: Bool
    private(set) var isLoadingLater = false
    private(set) var laterErrorMessage: String?
    /// 每次往后加了一页就 +1。
    private(set) var laterGeneration = 0
    /// 高亮的那一条（搜索命中的）。
    private(set) var highlightedItemID: String?
    /// 要界面滚到高亮那一条时 +1。
    private(set) var focusGeneration = 0
    /// 已加载内容里最新一条的时间（顶栏第二行的「最后活动」）。第一页、实时跟随接上的、往后翻的都算，往前翻旧页不会把它
    /// 改旧；跟随接上的条目没带时间戳就记成读到它的那一刻。还不知道为 nil（界面退回会话信息里的时间）。
    private(set) var lastActivity: Date?

    /// 同时读几份子代理的信息文件。
    nonisolated static let infoConcurrency = 4

    @ObservationIgnored private let pager: any AgentTranscriptPaging
    @ObservationIgnored private let source: (any AgentHistorySource)?
    /// 列过的子代理记录；nil = 还没列过。
    @ObservationIgnored private var subagentIndex: [AgentSubagentFile]?
    /// 读过信息文件的（按路径），和读到的「调用 → 记录」。
    @ObservationIgnored private var infoRead: Set<String> = []
    @ObservationIgnored private var fileByToolUse: [String: (file: AgentSubagentFile, info: AgentSubagentInfo)] = [:]
    @ObservationIgnored private var isResolving = false
    @ObservationIgnored private var resolvesAgain = false
    /// 会话还开着时，调用来了、子代理的记录可能晚一点才写出来：标记要重新列 `subagents/`（有间隔）。
    @ObservationIgnored private var subagentIndexStale = false
    @ObservationIgnored private var lastSubagentListing: ContinuousClock.Instant?

    // 实时跟随
    @ObservationIgnored let followTiming: AgentTranscriptFollowTiming
    @ObservationIgnored private var followTask: Task<Void, Never>?
    @ObservationIgnored private var isFollowReading = false
    @ObservationIgnored private var followFailures = 0
    @ObservationIgnored private var lastGrowth: ContinuousClock.Instant?
    /// 出现过的全部条目 ID（含挂到调用上的工具结果）：往后读到的和已有的重了就不再加。
    @ObservationIgnored private var seenIDs: Set<String> = []
    /// 文件被换掉、整份重读时 +1：在途的读拿到的是旧文件的东西，丢掉。
    @ObservationIgnored private var contentEpoch = 0
    /// 界面报的：用户是不是停在底部（跟着新内容走）。
    @ObservationIgnored private(set) var followsTail = true
    /// 读到更新的活动时间戳时通知外层列表（单调更新 `liveActivityRecorded`）。
    @ObservationIgnored var onActivity: ((Date) -> Void)?

    /// `opensAt`：从这一条（搜索命中）所在的行打开，`pager` 也要是从那一行读的（`transcript(for:around:)`）。
    init(file: AgentHistorySessionFile, pager: any AgentTranscriptPaging, source: (any AgentHistorySource)? = nil,
         target: AgentTranscriptTarget? = nil, subagent: AgentSubagentLink? = nil,
         followTiming: AgentTranscriptFollowTiming = .standard, opensAt itemID: String? = nil) {
        self.file = file
        self.pager = pager
        self.source = source
        self.target = target ?? .session(file)
        self.subagent = subagent
        self.followTiming = followTiming
        opensAtHit = itemID != nil
        reachedEnd = itemID == nil
        highlightedItemID = itemID
        // 停在命中那里，不跟着末尾走。
        followsTail = itemID == nil
    }

    isolated deinit {
        followTask?.cancel()
    }

    /// 在一份历史里唯一：界面拿它当视图身份（主对话与子代理一层一层的不能混）。
    var path: String { target.path }

    /// 已经加载的部分里最早的一条（往前加一页后滚回它）。
    var firstItemID: String? { items.first?.id }

    /// 第一页已经回来了：有条目，或者整份读完了什么都没有。之前界面只有读取中 / 出错那一行。
    var hasFirstPage: Bool { !items.isEmpty || reachedStart }

    /// 切走之后值不值得留着（`AgentHistoryModel.recentTranscripts`）：从末尾打开的、第一页读到了、没出错、不太大。
    /// 从搜索命中处打开的不留：它停在命中那里，切回来要的是从末尾看。
    var canBeKept: Bool {
        subagent == nil && !opensAtHit && hasFirstPage && errorMessage == nil
            && items.count <= AgentTranscriptLimits.keptTranscriptItems
    }

    /// 切走又切回来：界面是新挂的、停在最后一条，从这里重新跟着末尾走；「正在更新」按此刻算。
    func prepareForReopen() {
        followsTail = true
        if hasNewBelow { hasNewBelow = false }
        refreshUpdating()
    }

    /// 已经读到的最后一次用量（标题块显示上下文、Codex 的额度）。从命中处打开、还没读到末尾时是读到那里为止的。
    var latestUsage: (usage: AgentTurnUsage, at: Date?)? {
        for item in items.reversed() {
            if case .usage(var usage) = item.kind {
                if usage.contextWindow == nil {
                    usage.contextWindow = knownContextWindow
                        ?? usage.model.flatMap { knownModelWindows[AgentStatusLineBridge.modelKey($0)] }
                }
                return (usage, item.timestamp)
            }
        }
        return nil
    }

    /// 记录里不写、状态栏告诉了的上下文窗口大小（`AgentHistoryModel.applyStatusLineWindow`）：这个会话自己的；
    /// 没有就按它用的模型最近一次报的（`knownModelWindows`）。
    var knownContextWindow: Int?
    var knownModelWindows: [String: Int] = [:]

    func loadEarlier() async {
        guard !isLoading, !reachedStart else { return }
        isLoading = true
        errorMessage = nil
        let epoch = contentEpoch
        do {
            let page = try await pager.loadPrevious()
            guard epoch == contentEpoch else {
                // 读的时候文件被换掉了：这一页是旧的，丢掉，按新文件重新从末尾读。
                isLoading = false
                await loadEarlier()
                return
            }
            seenIDs.formUnion(page.items.map(\.id))
            let isFirstPage = items.isEmpty
            if isFirstPage { noteActivity(page.items, arrivedNow: false) }
            let tailIDs = tailStartID.flatMap { start in items.firstIndex { $0.id == start } }.map { items[$0...].map(\.id) } ?? []
            items = AgentTranscriptAssembler.attachResults(page.items + items)
            if isFirstPage {
                tailStartID = items.first?.id
            } else {
                let remaining = Set(items.map(\.id))
                tailStartID = tailIDs.first { remaining.contains($0) }
            }
            reachedStart = page.reachedStart
            prependGeneration += 1
            // 从命中处打开的第一页回来了：滚到那一条。
            if isFirstPage, let highlightedItemID, items.contains(where: { $0.id == highlightedItemID }) {
                focusGeneration += 1
            }
            resolveSubagents()
        } catch {
            if epoch == contentEpoch { errorMessage = error.localizedDescription }
        }
        isLoading = false
    }

    /// 从命中处打开的：再往后读一页（滚到底或点「加载更晚的消息」）。读到文件末尾之后实时跟随接上。
    func loadLater() async {
        guard !reachedEnd, !isLoadingLater, !isLoading else { return }
        isLoadingLater = true
        laterErrorMessage = nil
        defer { isLoadingLater = false }
        let epoch = contentEpoch
        do {
            let growth = try await pager.loadNext()
            guard epoch == contentEpoch else { return }
            switch growth {
            case .unchanged:
                reachedEnd = true
            case .appended(let new, let hasMore):
                let fresh = new.filter { !seenIDs.contains($0.id) }
                seenIDs.formUnion(fresh.map(\.id))
                noteActivity(fresh, arrivedNow: false)
                if !fresh.isEmpty { items = AgentTranscriptAssembler.attachResults(items + fresh) }
                reachedEnd = !hasMore
                laterGeneration += 1
                if fresh.contains(where: { if case .toolCall(let call) = $0.kind { return call.spawn != nil } else { return false } }) {
                    subagentIndexStale = true
                }
                resolveSubagents()
            case .replaced:
                reachedEnd = true
                highlightedItemID = nil
                isLoadingLater = false
                await reloadFromEnd()
            }
        } catch {
            if epoch == contentEpoch { laterErrorMessage = error.localizedDescription }
        }
    }

    /// 新读到的条目里最新的时间戳；只往新里改。`arrivedNow`（实时跟随接上的）且没有时间戳时取此刻。
    private func noteActivity(_ new: [AgentTranscriptItem], arrivedNow: Bool) {
        guard !new.isEmpty else { return }
        guard let candidate = new.compactMap(\.timestamp).max() ?? (arrivedNow ? followTiming.date() : nil) else { return }
        if lastActivity.map({ candidate > $0 }) ?? true {
            lastActivity = candidate
            onActivity?(candidate)
        }
    }

    /// 高亮这一条并让界面滚过去（它已经读进来了）。
    func focus(on itemID: String) {
        highlightedItemID = itemID
        focusGeneration += 1
    }

    // MARK: - 实时跟随

    /// 看得见就开始盯着文件末尾（马上看一次，之后按节奏），看不见就停。
    func setFollowing(_ active: Bool) {
        if active {
            guard followTask == nil else { return }
            let timing = followTiming
            followTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let delay = await self?.followOnce() else { return }
                    do { try await timing.sleep(delay) } catch { return }
                }
            }
        } else {
            followTask?.cancel()
            followTask = nil
        }
    }

    var isFollowing: Bool { followTask != nil }

    /// 没在跟随时把文件末尾新写的读进来（记录看不见、它的上下文却露着，见 `AgentHistoryModel.refreshContextUsage`）。
    /// 一下子长了很多就接着读，最多 `rounds` 轮（每轮至多 `AgentTranscriptFollowLimits.bytesPerPoll`），没读完的下一次再读。
    func catchUp(rounds: Int = 8) async {
        var remaining = rounds
        while remaining > 0, await followOnce() == .zero { remaining -= 1 }
    }

    /// 看一次文件末尾，返回隔多久再看。末尾还没读过（第一页没回来）时什么都不做。测试与画廊直接调。
    @discardableResult
    func followOnce() async -> Duration {
        // 从命中处打开、后面还没读到末尾：不跟（后面的由用户一页页往后读，不自动一口气读到末尾）。
        guard !isFollowReading, reachedEnd else { return followTiming.interval }
        isFollowReading = true
        defer { isFollowReading = false }
        let epoch = contentEpoch
        var next = followTiming.interval
        do {
            let growth = try await pager.loadNewer()
            followFailures = 0
            if epoch == contentEpoch {
                switch growth {
                case .unchanged:
                    break
                case .appended(let new, let hasMore):
                    lastGrowth = followTiming.now()
                    append(new)
                    if hasMore { next = .zero }
                case .replaced:
                    lastGrowth = followTiming.now()
                    await reloadFromEnd()
                }
            }
        } catch {
            // 断线之类：不弹错，拉长间隔，恢复后接着跟。
            followFailures += 1
            next = followTiming.delay(afterFailures: followFailures)
        }
        refreshUpdating()
        if subagentIndexStale, isUpdating, !pendingSpawns.isEmpty { resolveSubagents() }
        return next
    }

    /// 连续读失败了几次（测试看退避）。
    var consecutiveFollowFailures: Int { followFailures }

    private func refreshUpdating() {
        let updating = lastGrowth.map { followTiming.now() - $0 < followTiming.activeWindow } ?? false
        if updating != isUpdating { isUpdating = updating }
    }

    private func append(_ new: [AgentTranscriptItem]) {
        let fresh = new.filter { !seenIDs.contains($0.id) }
        guard !fresh.isEmpty else { return }
        seenIDs.formUnion(fresh.map(\.id))
        noteActivity(fresh, arrivedNow: true)
        items = AgentTranscriptAssembler.attachResults(items + fresh)
        appendGeneration += 1
        // 只来了用量（不画成一行）不算新消息。
        if !followsTail, fresh.contains(where: \.isDisplayed) { hasNewBelow = true }
        let spawnsChanged = fresh.contains { item in
            switch item.kind {
            case .toolCall(let call): return call.spawn != nil
            case .toolResult(let result): return result.spawnedAgentID != nil
            default: return false
            }
        }
        if spawnsChanged { subagentIndexStale = true }
        resolveSubagents()
    }

    /// 文件变短了 / 换掉了：清空，整份从末尾重读。
    private func reloadFromEnd() async {
        contentEpoch += 1
        items = []
        tailStartID = nil
        reachedStart = false
        // 文件换掉了：命中处的位置不再作数，从末尾重读。
        reachedEnd = true
        highlightedItemID = nil
        lastActivity = nil
        errorMessage = nil
        seenIDs = []
        subagentLinks = [:]
        subagentIndex = nil
        subagentIndexStale = false
        infoRead = []
        fileByToolUse = [:]
        hasNewBelow = false
        await loadEarlier()
        appendGeneration += 1
    }

    /// 界面报：用户停在底部（跟着走），还是往上翻了。回到底部时「有新消息」消掉。
    func setFollowsTail(_ follows: Bool) {
        followsTail = follows
        if follows, hasNewBelow { hasNewBelow = false }
    }

    /// 已加载部分的纯文字（拷贝对话用）。
    var plainText: String {
        items.map(\.plainText).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// 这次调用派出的子代理的记录；没派、或者找不到记录为 nil。
    func subagentLink(for call: AgentToolCall) -> AgentSubagentLink? {
        guard call.spawn != nil, let id = call.toolUseID else { return nil }
        return subagentLinks[id]
    }

    // MARK: - 子代理

    /// 已加载的条目里还没对上记录的派子代理调用。
    private var pendingSpawns: [(toolUseID: String, agentID: String?, request: AgentSpawnRequest)] {
        items.compactMap { item in
            guard case .toolCall(let call) = item.kind, let request = call.spawn, let id = call.toolUseID,
                  subagentLinks[id] == nil else { return nil }
            return (id, call.result?.spawnedAgentID, request)
        }
    }

    /// 给新读到的派子代理调用找记录。正在找时再叫一次就等这一轮完了再来一轮。
    func resolveSubagents() {
        guard source != nil else { return }
        guard !isResolving else {
            resolvesAgain = true
            return
        }
        guard !pendingSpawns.isEmpty else { return }
        isResolving = true
        Task {
            repeat {
                resolvesAgain = false
                await resolveOnce()
            } while resolvesAgain
            isResolving = false
        }
    }

    private func resolveOnce() async {
        guard let source, !pendingSpawns.isEmpty else { return }
        let epoch = contentEpoch
        let now = followTiming.now()
        let relists = subagentIndexStale
            && lastSubagentListing.map { now - $0 >= followTiming.subagentRelist } ?? true
        if subagentIndex == nil || relists {
            guard let listed = try? await source.subagents(of: target), epoch == contentEpoch else { return }
            subagentIndex = listed
            lastSubagentListing = now
            subagentIndexStale = false
        }
        guard let index = subagentIndex, !index.isEmpty else {
            // 还没有记录（会话开着时可能马上就有）：之后有间隔地再列。
            subagentIndexStale = true
            return
        }
        let byAgentID = Dictionary(index.map { ($0.agentID, $0) }, uniquingKeysWith: { first, _ in first })
        var unresolved: [(toolUseID: String, request: AgentSpawnRequest)] = []
        for spawn in pendingSpawns {
            if let agentID = spawn.agentID, let file = byAgentID[agentID] {
                link(spawn.toolUseID, file: file, request: spawn.request, info: nil)
            } else if let known = fileByToolUse[spawn.toolUseID] {
                link(spawn.toolUseID, file: known.file, request: spawn.request, info: known.info)
            } else {
                unresolved.append((spawn.toolUseID, spawn.request))
            }
        }
        guard !unresolved.isEmpty else { return }
        // 靠信息文件对：新的先读（还开着的会话里，没报结果的多半是刚派出去的那几个），一批一批读，对上了就停。
        let linked = Set(subagentLinks.values.map(\.file.path))
        var candidates = index.filter { $0.hasInfo && !infoRead.contains($0.path) && !linked.contains($0.path) }
        var waiting = Dictionary(unresolved.map { ($0.toolUseID, $0.request) }, uniquingKeysWith: { first, _ in first })
        while !waiting.isEmpty, !candidates.isEmpty {
            let batch = Array(candidates.prefix(Self.infoConcurrency))
            candidates.removeFirst(batch.count)
            let infos = await withTaskGroup(of: (AgentSubagentFile, AgentSubagentInfo?).self) { group in
                for file in batch { group.addTask { (file, await source.info(of: file)) } }
                var results: [(AgentSubagentFile, AgentSubagentInfo?)] = []
                for await result in group { results.append(result) }
                return results
            }
            guard epoch == contentEpoch else { return }
            for (file, info) in infos {
                infoRead.insert(file.path)
                guard let info, let toolUseID = info.toolUseID else { continue }
                fileByToolUse[toolUseID] = (file, info)
                if let request = waiting.removeValue(forKey: toolUseID) {
                    link(toolUseID, file: file, request: request, info: info)
                }
            }
        }
        // 还有对不上的：记录也许还没写出来，之后有间隔地再列。
        if !waiting.isEmpty { subagentIndexStale = true }
    }

    private func link(_ toolUseID: String, file: AgentSubagentFile, request: AgentSpawnRequest, info: AgentSubagentInfo?) {
        subagentLinks[toolUseID] = AgentSubagentLink(file: file, agentType: request.agentType ?? info?.agentType,
                                                     description: request.description ?? info?.description)
    }
}

extension AgentHistoryModel.Phase {
    /// 日志里的写法：失败的原因里可能带路径，不写。
    nonisolated var logName: String {
        switch self {
        case .loading: "loading"
        case .empty: "empty"
        case .failed: "failed"
        case .ready: "ready"
        }
    }
}
