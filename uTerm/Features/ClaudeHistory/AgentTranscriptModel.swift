import Foundation
import Observation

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
            items = AgentTranscriptAssembler.attachResults(page.items + items)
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
