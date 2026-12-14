import Foundation

/// 窗口模式选择器里的一组：同一个 App 的窗口。三处选择器（iOS 两处、Mac 一处）共用。
nonisolated struct RemoteDesktopWindowGroup: Equatable, Identifiable, Sendable {
    /// App 的名字，也是组标题。
    var app: String
    /// 这一组的窗口，保持 Mac 给的前后顺序。
    var windows: [RemoteDesktopWindowSummary]

    var id: String { app }
}

nonisolated enum RemoteDesktopWindowGrouping {
    /// 窗口多于这个数才给搜索框。
    static let searchThreshold = 8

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

    private static func matches(_ window: RemoteDesktopWindowSummary, _ needle: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        return window.app.range(of: needle, options: options) != nil
            || window.title.range(of: needle, options: options) != nil
    }
}

extension RemoteDesktopWindowSummary {
    /// 分组后的行尾：尺寸。App 名已经是组标题，行里不再重复。
    nonisolated var sizeText: String { "\(Int(width))×\(Int(height))" }
}
