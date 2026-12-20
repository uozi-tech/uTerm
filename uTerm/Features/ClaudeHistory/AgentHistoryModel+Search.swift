import Foundation

// MARK: - 搜索

extension AgentHistoryModel {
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

    func cancelSearch() {
        searchGeneration += 1
        searchTask?.cancel()
        searchTask = nil
    }

    func startSearch(_ query: AgentHistorySearchQuery) {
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
}
