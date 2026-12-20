import Foundation

// MARK: - 运行态与实时跟随

extension AgentHistoryModel {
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

    func updateFollowing() {
        let top = displayedTranscript
        for level in [transcript].compactMap({ $0 }) + subagentStack {
            level.setFollowing(transcriptVisible && level === top)
        }
    }

    func stopFollowingAll() {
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
