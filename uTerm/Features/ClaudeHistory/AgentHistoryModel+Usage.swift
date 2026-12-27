import Foundation

// MARK: - 账号额度与上下文

extension AgentHistoryModel {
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

    /// 侧栏底部、Duo 那一列显示的上下文：正在 Code 里跑的用它自己报的，其余的从记录里读。
    var currentContextUsage: AgentTurnUsage? { liveContext?.merged(with: recordedContextUsage) ?? recordedContextUsage }

    /// 看着的会话的记录开着就用它的，否则用单独读到的。
    private var recordedContextUsage: AgentTurnUsage? {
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
        return recordedContextUsage == nil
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
    func applyStatusLineWindow() {
        guard let transcript else { return }
        let snapshot = statusLines[transcript.file.tool]
        let window = snapshot?.contextWindow(forSession: transcript.file.sessionID)
        if transcript.knownContextWindow != window { transcript.knownContextWindow = window }
        let models = snapshot?.modelWindows ?? [:]
        if transcript.knownModelWindows != models { transcript.knownModelWindows = models }
    }
}
