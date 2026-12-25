import Foundation

/// 续聊链（`continuedIn`）与会话 ID 的 $O(1)$ 查找索引，一次构建、供列表与 live 状态共享。
///
/// 以前每次渲染列表都要在 `visibleFiles`、`pinnedFiles`、`hostRunStatuses` 里对全量 `files` 做多次 $O(N)$ 线性扫描；
/// 索引把续聊链解析、主/前驱查找和大小写无关的 `(tool, sessionID)` 查找全部压到 $O(1)$。
nonisolated struct AgentHistoryContinuationIndex: Equatable, Sendable {
    static let empty = AgentHistoryContinuationIndex()

    /// 精确路径 → 记录文件（$O(1)$ 查 `file(at:)`）。
    let byPath: [String: AgentHistorySessionFile]
    /// 精确键 `(tool, sessionID)` → 第一份（按 `files` 顺序最新那份）记录。
    let byPinKey: [AgentHistoryPinKey: AgentHistorySessionFile]
    /// 大小写无关键 `(tool, sessionID.lowercased())` → 第一份记录。
    let byLowerKey: [AgentLiveSession.Key: AgentHistorySessionFile]
    /// 已被同一工具的后续记录取代（`continuedIn` 指向列表里另一份记录）的路径。
    let supersededPaths: Set<String>
    /// 路径 → 顺着 `continuedIn` 走到的最新那份记录（仅对确实有后续的记录有值）。
    let latestByPath: [String: AgentHistorySessionFile]
    /// `(tool, sessionID)` → 紧接在它前面的那份记录（`previous(of:)` 与级联删除用）。
    let previousByPinKey: [AgentHistoryPinKey: AgentHistorySessionFile]

    init() {
        byPath = [:]
        byPinKey = [:]
        byLowerKey = [:]
        supersededPaths = []
        latestByPath = [:]
        previousByPinKey = [:]
    }

    init(files: [AgentHistorySessionFile], metadata: [String: AgentHistorySessionMetadata]) {
        var byPath: [String: AgentHistorySessionFile] = [:]
        var byPin: [AgentHistoryPinKey: AgentHistorySessionFile] = [:]
        var byLower: [AgentLiveSession.Key: AgentHistorySessionFile] = [:]
        byPath.reserveCapacity(files.count)
        byPin.reserveCapacity(files.count)
        byLower.reserveCapacity(files.count)
        for file in files {
            if byPath[file.path] == nil { byPath[file.path] = file }
            let pinKey = AgentHistoryPinKey(file)
            if byPin[pinKey] == nil { byPin[pinKey] = file }
            let lowerKey = AgentLiveSession.Key(tool: file.tool, sessionID: file.sessionID.lowercased())
            if byLower[lowerKey] == nil { byLower[lowerKey] = file }
        }

        var superseded = Set<String>()
        var previousByPin: [AgentHistoryPinKey: AgentHistorySessionFile] = [:]
        var latestByPath: [String: AgentHistorySessionFile] = [:]

        for file in files {
            guard let nextID = metadata[file.path]?.continuedIn else { continue }
            let nextKey = AgentHistoryPinKey(tool: file.tool, sessionID: nextID)
            guard let nextFile = byPin[nextKey], nextFile.path != file.path else { continue }
            superseded.insert(file.path)
            if previousByPin[nextKey] == nil { previousByPin[nextKey] = file }
        }

        for file in files where superseded.contains(file.path) {
            var current = file
            var seen: Set<String> = [file.path]
            while let id = metadata[current.path]?.continuedIn,
                  let next = byPin[AgentHistoryPinKey(tool: current.tool, sessionID: id)],
                  seen.insert(next.path).inserted {
                current = next
            }
            if current.path != file.path { latestByPath[file.path] = current }
        }

        self.byPath = byPath
        self.byPinKey = byPin
        self.byLowerKey = byLower
        self.supersededPaths = superseded
        self.latestByPath = latestByPath
        self.previousByPinKey = previousByPin
    }

    func isSuperseded(_ path: String) -> Bool { supersededPaths.contains(path) }

    func latest(of file: AgentHistorySessionFile) -> AgentHistorySessionFile? { latestByPath[file.path] }

    func previous(of file: AgentHistorySessionFile) -> AgentHistorySessionFile? {
        guard let prev = previousByPinKey[AgentHistoryPinKey(file)], prev.path != file.path else { return nil }
        return prev
    }

    func link(of file: AgentHistorySessionFile) -> AgentHistoryContinuation.Link? {
        if let next = latest(of: file) { return .next(next) }
        return previous(of: file).map(AgentHistoryContinuation.Link.previous)
    }

    func file(at path: String) -> AgentHistorySessionFile? { byPath[path] }

    func file(for key: AgentHistoryPinKey) -> AgentHistorySessionFile? { byPinKey[key] }

    func file(tool: AgentHistoryTool, sessionID: String) -> AgentHistorySessionFile? {
        byLowerKey[AgentLiveSession.Key(tool: tool, sessionID: sessionID.lowercased())]
    }
}

/// 侧栏列表的预计算不可变快照。
///
/// 由 `AgentHistoryModel` 在数据批次提交、筛选、隐藏集或主机 live 状态真正变化时构建一次，
/// SwiftUI 列表 `body` 直接消费，不在渲染热路径里反复排序、分组与 $O(K \times N)$ 扫描。
///
/// 刻意不把「每 4 秒刷新一次的实时时间戳」放进快照的 `Equatable` 比较：只要可见顺序、主机运行状态与续聊链没有变，
/// 4 秒轮询不会触发 `@Observable` 通知，避免侧栏整棵视图树无谓重绘。
nonisolated struct AgentHistoryListSnapshot: Equatable, Sendable {
    static let empty = AgentHistoryListSnapshot()

    /// 全部已解析、应列出、未取代、未隐藏的会话，已按有效活跃时间降序排好。
    let allEligibleOrdered: [AgentHistorySessionFile]
    /// 当前列表展示窗口内（`displayLimit` 截断后）的可见会话，已按有效活跃时间降序排好。
    let visibleFiles: [AgentHistorySessionFile]
    /// 主机上正在运行的会话映射到列表记录路径的状态表（$O(L)$ 构建）。
    let hostRunStatuses: [String: CodeRunStatus]
    /// 已读过元数据但不列出的会话数。
    let hiddenCount: Int
    /// 从 `files` 开头连续已读到元数据的前缀长度（诊断与兼容只读属性）。
    let resolvedPrefixCount: Int
    /// 后面还有没展示的已读记录，或者还有未读/待提交元数据的记录（放进快照参与 `@Observable` 通知，并免去视图每帧 $O(N)$ 扫 `files`）。
    let hasMore: Bool
    /// $O(1)$ 续聊、路径与 ID 索引。
    let continuation: AgentHistoryContinuationIndex

    init() {
        allEligibleOrdered = []
        visibleFiles = []
        hostRunStatuses = [:]
        hiddenCount = 0
        resolvedPrefixCount = 0
        hasMore = false
        continuation = .empty
    }

    init(files: [AgentHistorySessionFile],
         metadata: [String: AgentHistorySessionMetadata],
         hiddenSessionIDs: Set<String>,
         listedSessionIDs: Set<String> = [],
         activeRunPaths: Set<String> = [],
         liveSessions: [AgentLiveSession],
         displayLimit: Int,
         hasPendingMetadata: Bool = false,
         failedPaths: Set<String> = [],
         activity: (AgentHistorySessionFile) -> Date) {
        let continuation = AgentHistoryContinuationIndex(files: files, metadata: metadata)

        var prefixCount = 0
        var prefixOpen = true
        var hidden = 0
        var hasUnread = false
        var eligible: [(file: AgentHistorySessionFile, date: Date, index: Int)] = []
        eligible.reserveCapacity(files.count)

        for (index, file) in files.enumerated() {
            guard let info = metadata[file.path] else {
                prefixOpen = false
                if !failedPaths.contains(file.path) { hasUnread = true }
                continue
            }
            if prefixOpen { prefixCount += 1 }
            if !info.isListed, !listedSessionIDs.contains(file.sessionID) {
                hidden += 1
                continue
            }
            guard !continuation.isSuperseded(file.path), !hiddenSessionIDs.contains(file.sessionID) else { continue }
            eligible.append((file, activity(file), index))
        }
        eligible.sort { a, b in
            if a.date != b.date { return a.date > b.date }
            return a.index < b.index
        }

        let orderedAll = eligible.map(\.file)
        var visible = displayLimit > 0 ? Array(orderedAll.prefix(displayLimit)) : []
        // 已对上记录的运行中会话若因活跃时间较早排在当前分页窗口之后，按原有降序保底纳入可见列表，
        // 避免落进 `AgentHistoryRunPlacement.leading` 被误当成新会话强行提到分组（尤其是「今天」）最顶上。
        if !activeRunPaths.isEmpty, displayLimit > 0, orderedAll.count > displayLimit {
            let resolvedRuns = Set(activeRunPaths.map { continuation.latestByPath[$0]?.path ?? $0 })
            let tailRuns = orderedAll[displayLimit...].filter { resolvedRuns.contains($0.path) }
            if !tailRuns.isEmpty { visible.append(contentsOf: tailRuns) }
        }
        let hostStatuses = AgentHistoryLiveRuns.statuses(liveSessions, index: continuation)

        self.allEligibleOrdered = orderedAll
        self.visibleFiles = visible
        self.hostRunStatuses = hostStatuses
        self.hiddenCount = hidden
        self.resolvedPrefixCount = prefixCount
        self.hasMore = visible.count < orderedAll.count || hasPendingMetadata || hasUnread
        self.continuation = continuation
    }

    /// $O(P)$ 解析「置顶」一组的行：按置顶键顺序查索引、顺着续聊链换到最新一份、去重并滤掉隐藏会话。
    func pinnedFiles(for pinKeys: [AgentHistoryPinKey],
                     metadata: [String: AgentHistorySessionMetadata],
                     hiddenSessionIDs: Set<String>,
                     listedSessionIDs: Set<String> = []) -> [AgentHistorySessionFile] {
        guard !pinKeys.isEmpty else { return [] }
        var pinned: [AgentHistorySessionFile] = []
        var seen = Set<String>()
        pinned.reserveCapacity(pinKeys.count)
        for key in pinKeys {
            guard let base = continuation.file(for: key),
                  let info = metadata[base.path], info.isListed || listedSessionIDs.contains(base.sessionID) else { continue }
            let target = continuation.latest(of: base) ?? base
            guard !hiddenSessionIDs.contains(target.sessionID),
                  seen.insert(target.path).inserted else { continue }
            pinned.append(target)
        }
        return pinned
    }
}
