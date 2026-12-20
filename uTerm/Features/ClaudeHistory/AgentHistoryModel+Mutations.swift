import Foundation

// MARK: - 删除、重命名与选中

extension AgentHistoryModel {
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
}
