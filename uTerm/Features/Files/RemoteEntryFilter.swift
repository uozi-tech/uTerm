import Foundation

/// 「排好序的目录列表 + 筛选词 → 可见列表」的记忆化。
///
/// **为什么要它**：`SFTPBrowserView` 的 `visible` 原本是 computed property，
/// 一次 body 求值要跑三遍全表 `localizedStandardContains`
/// —— 文件表读一次（`entries:`），检视器经 `selected` 读一次，状态栏的
/// `selectedCount` 再经 `selected` 读一次。20000 条目下一次筛选击键端到端
/// 实测 112~130ms（`SFTPFileTableScrollCostTests.testFileTableInteractionCost`）。
///
/// 记忆化的 key 是「整份 `sortedEntries` 值 + 筛选词」。放整份数组而不是
/// 「条目数 + 路径」这种指纹：`Array ==` 先比缓冲区身份，`FileBrowserModel`
/// 不重算 `sortedEntries` 时是 O(1)，重算了就必然是新缓冲区、必然重算 —— 不会
/// 出现「指纹一样但内容变了」的漏判（抄自 uTable 侧栏记忆化，
/// `docs/table-rendering-guide.md` T2 硬约束第 2 条）。
///
/// 引用类型：由视图的 `@State` 持有，跨 body 求值存活。
@MainActor
final class RemoteEntryFilter {

    private var cachedSource: [RemoteEntry]?
    private var cachedQuery = ""
    private var cachedResult: [RemoteEntry] = []
    /// 上次按 id 找到的条目（`cachedResult` 里的）。一次 body 会问好几遍同一个。
    private var cachedEntry: (id: RemoteEntry.ID, entry: RemoteEntry?)?
    private var cachedCount: (ids: Set<RemoteEntry.ID>, count: Int)?
    /// `cachedSource` 各名字折叠过大小写与变音的样子，第一次筛选时建，之后每个字只剩子串查找。
    private var foldedNames: [String]?

    /// 命中缓存的次数 / 真正重算的次数。闸门用（「一次 body 只重算一遍」）。
    private(set) var recomputeCount = 0

    /// 按筛选词过滤。空词直接返回源数组（不复制、不扫描）。
    func apply(_ source: [RemoteEntry], query: String) -> [RemoteEntry] {
        if let cachedSource, cachedQuery == query, cachedSource == source {
            return cachedResult
        }
        recomputeCount += 1
        if cachedSource != source { foldedNames = nil }
        cachedSource = source
        cachedQuery = query
        cachedResult = query.isEmpty ? source : filtered(source, query: query)
        cachedEntry = nil
        cachedCount = nil
        return cachedResult
    }

    private func filtered(_ source: [RemoteEntry], query: String) -> [RemoteEntry] {
        let names = foldedNames ?? source.map { Self.folded($0.name) }
        foldedNames = names
        let needle = Self.folded(query)
        return zip(source, names).filter { $1.contains(needle) }.map(\.0)
    }

    /// 与 `localizedStandardContains` 同一套规则：忽略大小写与变音（同 HighlightedText），按当前语言。
    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    /// 在**过滤后的**列表里按 id 找条目。选中项被筛掉时返回 nil —— 与原先
    /// `visible.first { $0.id == id }` 的语义一字不差。
    func entry(id: RemoteEntry.ID?, in source: [RemoteEntry], query: String) -> RemoteEntry? {
        guard let id else { return nil }
        _ = apply(source, query: query)
        if let cachedEntry, cachedEntry.id == id { return cachedEntry.entry }
        // 直接比名字的字节：`RemoteEntry.id` 每取一次都要拷一份名字，上万条建一张索引就是几十毫秒。
        let entry = cachedResult.first { $0.name.utf8.elementsEqual(id.utf8) }
        cachedEntry = (id, entry)
        return entry
    }

    /// 多选的条目里，**过滤后的**列表还看得见几个。
    func count(ids: Set<RemoteEntry.ID>, in source: [RemoteEntry], query: String) -> Int {
        _ = apply(source, query: query)
        if let cachedCount, cachedCount.ids == ids { return cachedCount.count }
        let count = cachedResult.count { ids.contains($0.id) }
        cachedCount = (ids, count)
        return count
    }
}
