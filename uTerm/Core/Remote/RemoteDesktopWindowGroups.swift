import Foundation

/// 窗口模式选择器里的一组：同一个 App 的窗口。iOS 的两处选择器与 Mac 的窗口墙共用。
nonisolated struct RemoteDesktopWindowGroup: Equatable, Identifiable, Sendable {
    /// App 的名字，也是组标题。
    var app: String
    /// 这一组的窗口，保持 Mac 给的前后顺序。
    var windows: [RemoteDesktopWindowSummary]

    var id: String { app }
}

nonisolated enum RemoteDesktopWindowGrouping {
    /// 窗口多于这个数才给搜索框。
    static let searchThreshold = 6

    static func needsSearch(_ windows: [RemoteDesktopWindowSummary]) -> Bool {
        windows.count > searchThreshold
    }

    /// 按 App 分组。组的顺序 = 各 App 最前面那个窗口的顺序（Mac 给的列表最前的窗口在前）；组内顺序不变。
    /// `query` 按 App 名和窗口标题过滤，不分大小写、不分全半角与变音符；空白查询不过滤。
    static func groups(_ windows: [RemoteDesktopWindowSummary], matching query: String = "") -> [RemoteDesktopWindowGroup] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var order: [String] = []
        var byApp: [String: [RemoteDesktopWindowSummary]] = [:]
        for window in windows where needle.isEmpty || matches(window, needle) {
            if byApp[window.app] == nil { order.append(window.app) }
            byApp[window.app, default: []].append(window)
        }
        return order.map { RemoteDesktopWindowGroup(app: $0, windows: byApp[$0] ?? []) }
    }

    static func matches(_ window: RemoteDesktopWindowSummary, _ needle: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        return window.app.range(of: needle, options: options) != nil
            || window.title.range(of: needle, options: options) != nil
    }
}

extension RemoteDesktopWindowSummary {
    /// 分组后的行尾：尺寸。App 名已经是组标题，行里不再重复。
    nonisolated var sizeText: String { "\(Int(width))×\(Int(height))" }
}

/// 「打开窗口」窗口墙上摆什么：窗口在前，没有窗口的 App 在后（照 AltTab）。
nonisolated struct RemoteWindowWallContent: Equatable, Sendable {
    enum Item: Hashable, Sendable {
        case window(UInt32)
        /// `RemoteDesktopApp.id`。
        case app(String)
    }

    var windows: [RemoteDesktopWindowSummary]
    var apps: [RemoteDesktopApp]

    var items: [Item] { windows.map { .window($0.id) } + apps.map { .app($0.id) } }

    /// - Parameter matched: 那台 Mac 装着的 App 里和 `query` 对得上的，最像的在前（`RemoteAppSearch`）；空白查询时是全部。
    ///
    /// 没打字时只摆在跑的 App（菜单栏小工具不摆，点了也没有窗口）；打了字就把没启动的也找出来。已经有窗口在墙上的 App
    /// 不再单摆一个。窗口除了按标题、App 名找，也跟着 App 的别名和拼音走（打 `wx` 也找得到微信的窗口）。
    init(windows: [RemoteDesktopWindowSummary], matched: [RemoteDesktopApp], query: String) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.windows = RemoteDesktopWindowGrouping.groups(windows).flatMap(\.windows).filter { window in
            needle.isEmpty || RemoteDesktopWindowGrouping.matches(window, needle) || matched.contains { $0.owns(window) }
        }
        apps = matched.filter { app in
            (!needle.isEmpty || (app.running && app.menuBarOnly != true)) && !windows.contains(where: app.owns)
        }
    }
}

/// 「打开窗口」窗口墙的排法：缩略图同高、按窗口的宽高比定宽，一行放不下就换行。纯规则，方向键也照它走。
nonisolated enum RemoteWindowWallLayout {
    /// 缩略图最宽是高的几倍。
    static let widest: CGFloat = 2.1

    /// 缩略图的宽：按窗口的宽高比，夹在一个范围里（太窄的标题放不下，太宽的一个占一行）。
    static func thumbnailWidth(window: CGSize, height: CGFloat) -> CGFloat {
        guard window.width > 0, window.height > 0 else { return height * 1.5 }
        return min(height * widest, max(height * 0.75, (height * window.width / window.height).rounded()))
    }

    /// 窗口多了缩略图矮一些，不然要滚很久。
    static func thumbnailHeight(count: Int) -> CGFloat {
        count <= 4 ? 200 : count <= 12 ? 170 : 132
    }

    /// 每行放哪几个（下标）。`widths` 是各格的总宽（含格子自己的内边距）。
    static func rows(widths: [CGFloat], maxWidth: CGFloat, spacing: CGFloat) -> [[Int]] {
        var rows: [[Int]] = []
        var current: [Int] = []
        var used: CGFloat = 0
        for (index, width) in widths.enumerated() {
            let next = current.isEmpty ? width : used + spacing + width
            if !current.isEmpty, next > maxWidth {
                rows.append(current)
                current = [index]
                used = width
            } else {
                current.append(index)
                used = next
            }
        }
        if !current.isEmpty { rows.append(current) }
        return rows
    }

    enum Move { case left, right, up, down }

    /// 方向键：左右在整张墙上挨个走（到头不动），上下去相邻那行里水平位置最近的一个。各行居中排。
    static func move(_ move: Move, from index: Int, rows: [[Int]], widths: [CGFloat], spacing: CGFloat) -> Int {
        guard let row = rows.firstIndex(where: { $0.contains(index) }) else { return rows.first?.first ?? index }
        switch move {
        case .left: return max(0, index - 1)
        case .right: return min(widths.count - 1, index + 1)
        case .up, .down:
            let target = move == .up ? row - 1 : row + 1
            guard rows.indices.contains(target) else { return index }
            func centers(_ row: [Int]) -> [Int: CGFloat] {
                let total = row.reduce(CGFloat(0)) { $0 + widths[$1] } + spacing * CGFloat(max(0, row.count - 1))
                var x = -total / 2
                var result: [Int: CGFloat] = [:]
                for item in row {
                    result[item] = x + widths[item] / 2
                    x += widths[item] + spacing
                }
                return result
            }
            let here = centers(rows[row])[index] ?? 0
            return centers(rows[target]).min { abs($0.value - here) < abs($1.value - here) }?.key ?? index
        }
    }
}
