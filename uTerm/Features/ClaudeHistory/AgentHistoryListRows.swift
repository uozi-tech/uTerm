import Foundation

/// 侧栏会话列表拍平后的一行。两端共用，界面只画。
///
/// 列表在 `LazyVStack` 里：原来 `ForEach(groups)` 每组产出可选的组标题 + N 行，个数不定，每次更新懒栈都要把所有组的
/// 闭包跑一遍数出行数。拍平成一个数组之后一个 `ForEach`、每个元素一个视图，懒栈只建露出来的那几行。
nonisolated enum AgentHistoryListRow<Run: Identifiable>: Identifiable where Run.ID == UUID {
    /// 跑着、列表里没有它记录行的会话（列表最顶上，或者它那一组的最上面）。
    case run(Run, showsTool: Bool)
    /// 拖动置顶的落点锚（Mac，还没有置顶的会话时在分组的最上面）。
    case pinDropAnchor
    /// 组标题。
    case header(AgentHistoryGroup, collapsed: Bool)
    /// 一份记录。`inPinned`：在「置顶」一组里。
    case file(AgentHistorySessionFile, inPinned: Bool, showsTool: Bool)

    /// 组标题是组的 ID、记录是它的路径（`ScrollViewProxy.scrollTo` 按这两样滚过去），跑着的会话前面加 `run:`。
    var id: String {
        switch self {
        case .run(let run, _): "run:" + run.id.uuidString
        case .pinDropAnchor: "pin-drop-anchor"
        case .header(let group, _): group.id
        case .file(let file, let inPinned, _): inPinned ? Self.pinnedRecordID(file.path) : file.path
        }
    }

    /// 「置顶」组里那一行的 ID：和它不置顶时（在别的组里）不是同一个。拖进 / 拖出「置顶」时懒栈把同一个 ID 跨组挪动
    /// 画成旧位置淡出、新位置淡入的重影（2026-12 用户录屏逐帧看到）；换了 ID 是一处删、一处加，两边都能当场换上。
    static func pinnedRecordID(_ path: String) -> String { "pinned:" + path }

    var isPinDropAnchor: Bool {
        if case .pinDropAnchor = self { return true }
        return false
    }
}

nonisolated extension AgentHistoryListing {
    /// 按画出来的顺序拍平：最顶上跑着的会话、（要的话）置顶落点锚，再一组一组：组标题（`showsHeader`）、展开着的组里
    /// 最上面那几个跑着的会话与组里的记录。收起的组只有组标题。
    /// `children`：一行下面跟着的（主会话派出的任务），紧接在它后面。
    static func rows<Run: Identifiable>(groups: [AgentHistoryGroup], placement: AgentHistoryRunPlacement<Run>,
                                        tool: (Run) -> AgentHistoryTool, collapsed: Set<String>,
                                        isMultiTool: Bool, pinDropAnchor: Bool = false,
                                        children: (_ run: Run?, _ path: String?) -> [Run] = { _, _ in [] }) -> [AgentHistoryListRow<Run>]
    where Run.ID == UUID {
        func family(_ run: Run, showsTool: Bool) -> [AgentHistoryListRow<Run>] {
            [.run(run, showsTool: showsTool)] + children(run, nil).map { .run($0, showsTool: true) }
        }
        var rows = placement.top.flatMap { family($0, showsTool: isMultiTool) }
        if pinDropAnchor { rows.append(.pinDropAnchor) }
        for group in groups {
            let isCollapsed = collapsed.contains(group.id)
            if showsHeader(group, in: groups) { rows.append(.header(group, collapsed: isCollapsed)) }
            guard !isCollapsed else { continue }
            let showsTool = group.mixesTools
            for run in placement.leading(in: group) {
                let runTool = tool(run)
                rows += family(run, showsTool: showsTool || group.files.contains { $0.tool != runTool })
            }
            let inPinned = group.kind == .pinned
            for file in group.files {
                rows.append(.file(file, inPinned: inPinned, showsTool: showsTool))
                rows += children(placement.inList[file.path], file.path).map { .run($0, showsTool: true) }
            }
        }
        return rows
    }
}
