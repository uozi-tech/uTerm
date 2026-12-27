import Foundation

/// 连续两次以上的工具调用，折成一行（同 Claude Code Desktop）。
nonisolated struct AgentToolGroup: Equatable, Sendable {
    let items: [AgentTranscriptItem]
    /// 组里有出错的结果。
    let hasError: Bool
    /// 折起来那一行的灰字：「运行命令 ×3、读取」（`AgentToolPresentation.groupSummary`）。
    let summary: String

    init(items: [AgentTranscriptItem]) {
        self.items = items
        hasError = items.contains { item in
            switch item.kind {
            case .toolCall(let call): call.result?.isError == true
            case .toolResult(let result): result.isError
            default: false
            }
        }
        summary = AgentToolPresentation.groupSummary(items)
    }

    /// 取组里第一条的 ID：往前加了一页、这一组又并进了更早的调用时，组的 ID 会变成更早那条的，
    /// 所以找行一律经 `AgentTranscriptLayout.reveal(_:expanding:)`。
    var id: String { items[0].id }

    /// 展开状态（`expanded` 集合里的键）。
    var expansionKey: String { "\(id).group" }
}

/// 对话记录排成的一行（两端共用）：一条普通消息，或连续几次工具调用折成的一组。
nonisolated enum AgentTranscriptEntry: Equatable, Sendable {
    case item(AgentTranscriptItem)
    case tools(AgentToolGroup)
    /// 折起来的过程（`folds`）。
    case process(AgentProcess)

    var id: String {
        switch self {
        case .item(let item): return item.id
        case .tools(let group): return group.id
        case .process(let process): return process.id
        }
    }

    fileprivate func contains(_ itemID: String) -> Bool {
        switch self {
        case .item(let item): return item.id == itemID
        case .tools(let group): return group.items.contains { $0.id == itemID }
        case .process(let process): return process.items.contains { $0.id == itemID }
        }
    }
}

nonisolated struct AgentTranscriptLayout: Sendable {
    nonisolated struct Row: Identifiable, Equatable, Sendable {
        let entry: AgentTranscriptEntry
        var id: String { entry.id }
    }

    private(set) var rows: [Row]
    /// 每一行的第一条在 `items` 里是第几条（增量重排用）。
    private var rowStarts: [Int]
    /// 一轮结束后整个过程收成一行，进行中做完的几步并成一句（`buildFolded`）；不收的，连续几次工具调用折成一组。
    private let folds: Bool

    /// - Parameter isGroupable: 这次工具调用能不能并进组。派出了子代理、找得到它记录的调用单独一行（入口要露在外面）。
    init(items: [AgentTranscriptItem], folds: Bool = false, isGroupable: (AgentToolCall) -> Bool = { _ in true }) {
        self.folds = folds
        var rows: [Row] = []
        var starts: [Int] = []
        if folds {
            Self.buildFolded(items, from: 0, into: &rows, starts: &starts)
        } else {
            Self.build(items, from: 0, into: &rows, starts: &starts, isGroupable: isGroupable)
        }
        self.rows = rows
        rowStarts = starts
    }

    /// 条目从第 `changedFrom` 条起变了（前面的一条没动）：前面那些行照旧，从变了的那一行（往回多退一行：接上来的
    /// 工具调用可能并进前一组）起重排，改完和整份重排的一样。返回从第几行起重排的。
    /// 流式时只有末尾那条在长，这里花的时间跟着末尾走，不跟着整段对话（所以是原地改：另出一份要把前面几千行都拷一遍）。
    mutating func update(items: [AgentTranscriptItem], changedFrom: Int,
                         isGroupable: (AgentToolCall) -> Bool = { _ in true }) -> Int {
        if folds {
            // 收起来的是一整轮：从变了的那一轮（和它前一条所在的那一轮，接上新的一轮时它就结束了）的开头重排。
            let start = Self.turnStart(items, at: changedFrom - 1)
            let firstRow = start == 0 ? 0 : rowStarts.partitioningIndex { $0 >= start }
            rows.removeSubrange(firstRow...)
            rowStarts.removeSubrange(firstRow...)
            Self.buildFolded(items, from: start, into: &rows, starts: &rowStarts)
            return firstRow
        }
        // 最后一个从 `changedFrom` 之前（含）起的行，再往回退一行。
        var low = 0, high = rowStarts.count - 1, found = -1
        while low <= high {
            let mid = (low + high) / 2
            if rowStarts[mid] <= changedFrom { found = mid; low = mid + 1 } else { high = mid - 1 }
        }
        let firstRow = max(0, found - 1)
        guard firstRow < rows.count else {
            self = AgentTranscriptLayout(items: items, folds: folds, isGroupable: isGroupable)
            return 0
        }
        // 第一行之前还有不画的条目（用量）：它们变了也许变成了要画的，从头排。
        let start = firstRow == 0 ? 0 : rowStarts[firstRow]
        rows.removeSubrange(firstRow...)
        rowStarts.removeSubrange(firstRow...)
        Self.build(items, from: start, into: &rows, starts: &rowStarts, isGroupable: isGroupable)
        return firstRow
    }

    /// 从第 `start` 条起排成行，接在 `rows` 后面（`rows` 里已有的是前面那些条目排成的）。
    private static func build(_ items: [AgentTranscriptItem], from start: Int, into rows: inout [Row], starts: inout [Int],
                              isGroupable: (AgentToolCall) -> Bool) {
        var pending: [AgentTranscriptItem] = []
        var pendingStart = 0

        func append(_ entry: AgentTranscriptEntry, at index: Int) {
            rows.append(Row(entry: entry))
            starts.append(index)
        }

        func flush() {
            if pending.count == 1 {
                append(.item(pending[0]), at: pendingStart)
            } else if pending.count > 1 {
                append(.tools(AgentToolGroup(items: pending)), at: pendingStart)
            }
            pending.removeAll(keepingCapacity: true)
        }

        var index = start
        while index < items.count {
            let item = items[index]
            defer { index += 1 }
            guard item.isDisplayed else { continue }
            switch item.kind {
            case .toolCall(let call) where isGroupable(call):
                if pending.isEmpty { pendingStart = index }
                pending.append(item)
            case .toolResult:
                if pending.isEmpty { pendingStart = index }
                pending.append(item)
            default:
                flush()
                append(.item(item), at: index)
            }
        }
        flush()
    }

    // MARK: 收起过程

    private static func startsTurn(_ item: AgentTranscriptItem) -> Bool {
        switch item.kind {
        case .userText, .sent, .command: true
        default: false
        }
    }

    /// 第 `index` 条所在的那一轮从第几条起。有记号（`AgentTurnMark`）的按记号，之前的按用户说的话。
    private static func turnStart(_ items: [AgentTranscriptItem], at index: Int) -> Int {
        var at = min(index, items.count - 1), spoken: Int?
        while at >= 0 {
            if case .turn = items[at].kind { return at }
            if spoken == nil, startsTurn(items[at]) { spoken = at }
            at -= 1
        }
        return spoken ?? 0
    }

    private static func buildFolded(_ items: [AgentTranscriptItem], from start: Int, into rows: inout [Row], starts: inout [Int]) {
        var begin = start
        while begin < items.count {
            var mark: AgentTurnMark?
            if case .turn(let own) = items[begin].kind { mark = own }
            var end = begin + 1
            while end < items.count {
                if case .turn = items[end].kind { break }
                if mark == nil, startsTurn(items[end]) { break }
                end += 1
            }
            foldTurn(items[begin..<end], mark: mark, isLast: end == items.count, into: &rows, starts: &starts)
            begin = end
        }
    }

    private static func foldTurn(_ turn: ArraySlice<AgentTranscriptItem>, mark: AgentTurnMark?, isLast: Bool,
                                 into rows: inout [Row], starts: inout [Int]) {
        func append(_ entry: AgentTranscriptEntry, at index: Int) {
            rows.append(Row(entry: entry))
            starts.append(index)
        }
        func isText(_ item: AgentTranscriptItem) -> Bool { if case .assistantText = item.kind { true } else { false } }

        let lastStep = turn.lastIndex(where: \.isStep)
        // 历史记录里最后一轮停在一步上：多半还在别处跑着，不说「处理了」。
        let isRunning = mark?.isRunning ?? (isLast && turn.last(where: \.isDisplayed)?.isStep == true)
        guard let lastStep, !isRunning else {
            var pending: [AgentTranscriptItem] = [], pendingStart = 0
            func flush() {
                guard let first = pending.first else { return }
                append(.process(AgentProcess(items: pending, isFinished: false, key: first.id + ".steps")), at: pendingStart)
                pending = []
            }
            for index in turn.indices where turn[index].isDisplayed {
                if turn[index].isStep {
                    if pending.isEmpty { pendingStart = index }
                    pending.append(turn[index])
                } else {
                    flush()
                    append(.item(turn[index]), at: index)
                }
            }
            return flush()
        }
        // 最后一步之前说的话收进过程里，之后的是回答。最后一步之后什么都没说：最后说的那句留在外面。
        let shown = turn[(lastStep + 1)...].contains(where: isText) ? nil : turn[..<lastStep].lastIndex(where: isText)
        let folded = turn.indices.filter { turn[$0].isStep || $0 < lastStep && $0 != shown && isText(turn[$0]) }
        let process = folded.map { turn[$0] }
        let times = turn.compactMap(\.timestamp)
        let measured = times.first.flatMap { first in times.last.map { $0.timeIntervalSince(first) } }
        let key = (turn.first(where: startsTurn) ?? turn.last!).id + ".process"
        var next = folded.startIndex
        for index in turn.indices where turn[index].isDisplayed {
            if next < folded.endIndex, folded[next] == index {
                if next == folded.startIndex {
                    append(.process(AgentProcess(items: process, isFinished: true, duration: mark == nil ? measured : mark?.duration, key: key)), at: index)
                }
                next += 1
            } else {
                append(.item(turn[index]), at: index)
            }
        }
    }

    /// 展开着的过程（`AgentProcess.slotID`）里是什么。
    func process(slotID: String) -> AgentProcess? {
        for row in rows.reversed() {
            if case .process(let process) = row.entry, process.slotID == slotID { return process }
        }
        return nil
    }

    /// 要露出这条消息：它在折起来的组里就把那一组展开。返回要滚到的那一行。
    func reveal(_ itemID: String, expanding expanded: inout Set<String>) -> String {
        guard let row = rows.first(where: { $0.entry.contains(itemID) }) else { return itemID }
        switch row.entry {
        case .tools(let group): expanded.insert(group.expansionKey)
        case .process(let process): expanded.insert(process.key)
        case .item: break
        }
        return row.id
    }
}

/// 工具调用一行上的图标（两端共用）。名字按各家工具记录里的原样（Claude、Codex、Antigravity……）。
nonisolated enum AgentToolSymbol {
    static func systemImage(for name: String) -> String {
        switch AgentToolPresentation.kind(of: name) {
        case .shell: return "terminal"
        case .read: return "doc.text"
        case .edit, .write: return "pencil"
        case .delete: return "trash"
        case .search, .findFiles: return "magnifyingglass"
        case .listDirectory: return "folder"
        case .webSearch, .webFetch, .browser: return "globe"
        case .subagent, .message: return "person.2"
        case .plan: return "checklist"
        case .progress: return "flag"
        case .question: return "questionmark.bubble"
        case .schedule: return "clock"
        case .backgroundTask: return "gearshape.2"
        case .finish: return "checkmark.circle"
        case .skill: return "book"
        case .findTools, .workflow, .worktree: return "wrench.and.screwdriver"
        case .sendFile: return "paperplane"
        case .other: return name.hasPrefix("mcp__") ? "puzzlepiece.extension" : "wrench.and.screwdriver"
        }
    }
}

private nonisolated extension Array {
    /// 第一个满足的是第几个；满足的都在后面。
    func partitioningIndex(where matches: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if matches(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
