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

    var id: String {
        switch self {
        case .item(let item): return item.id
        case .tools(let group): return group.id
        }
    }

    fileprivate func contains(_ itemID: String) -> Bool {
        switch self {
        case .item(let item): return item.id == itemID
        case .tools(let group): return group.items.contains { $0.id == itemID }
        }
    }
}

nonisolated struct AgentTranscriptLayout: Sendable {
    nonisolated struct Row: Identifiable, Equatable, Sendable {
        let entry: AgentTranscriptEntry
        var id: String { entry.id }
    }

    let rows: [Row]
    /// 每一行的第一条在 `items` 里是第几条（增量重排用）。
    private let rowStarts: [Int]

    /// - Parameter isGroupable: 这次工具调用能不能并进组。派出了子代理、找得到它记录的调用单独一行（入口要露在外面）。
    init(items: [AgentTranscriptItem], isGroupable: (AgentToolCall) -> Bool = { _ in true }) {
        var rows: [Row] = []
        var starts: [Int] = []
        Self.build(items, from: 0, into: &rows, starts: &starts, isGroupable: isGroupable)
        self.rows = rows
        rowStarts = starts
    }

    /// 条目从第 `changedFrom` 条起变了（前面的一条没动）：前面那些行照旧，从变了的那一行（往回多退一行：接上来的
    /// 工具调用可能并进前一组）起重排。返回的和整份重排的一样；`firstRow` 是从第几行起重排的。
    /// 流式时只有末尾那条在长，这里花的时间跟着末尾走，不跟着整段对话。
    func updated(items: [AgentTranscriptItem], changedFrom: Int,
                 isGroupable: (AgentToolCall) -> Bool = { _ in true }) -> (layout: AgentTranscriptLayout, firstRow: Int) {
        // 最后一个从 `changedFrom` 之前（含）起的行，再往回退一行。
        var low = 0, high = rowStarts.count - 1, found = -1
        while low <= high {
            let mid = (low + high) / 2
            if rowStarts[mid] <= changedFrom { found = mid; low = mid + 1 } else { high = mid - 1 }
        }
        let firstRow = max(0, found - 1)
        guard firstRow < rows.count else { return (AgentTranscriptLayout(items: items, isGroupable: isGroupable), 0) }
        var newRows = Array(rows[..<firstRow])
        var starts = Array(rowStarts[..<firstRow])
        // 第一行之前还有不画的条目（用量）：它们变了也许变成了要画的，从头排。
        Self.build(items, from: firstRow == 0 ? 0 : rowStarts[firstRow], into: &newRows, starts: &starts,
                   isGroupable: isGroupable)
        return (AgentTranscriptLayout(rows: newRows, rowStarts: starts), firstRow)
    }

    private init(rows: [Row], rowStarts: [Int]) {
        self.rows = rows
        self.rowStarts = rowStarts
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

    /// 要露出这条消息：它在折起来的组里就把那一组展开。返回要滚到的那一行。
    func reveal(_ itemID: String, expanding expanded: inout Set<String>) -> String {
        guard let row = rows.first(where: { $0.entry.contains(itemID) }) else { return itemID }
        if case .tools(let group) = row.entry { expanded.insert(group.expansionKey) }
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
        case .other: return name.hasPrefix("mcp__") ? "puzzlepiece.extension" : "wrench.and.screwdriver"
        }
    }
}
