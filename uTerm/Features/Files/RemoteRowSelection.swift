import AppKit

/// 文件列表的选中状态（工作区侧栏与独立 SFTP 窗口共用）：单击只留一行，⌘ 点击逐行加选 / 取消。
nonisolated struct RemoteRowSelection: Equatable {
    /// `..` 上级行的 id。真实条目名不会是 ".."（列目录时已过滤）。它只能单独选中，不参与多选。
    static let parentRowID: RemoteEntry.ID = ".."

    private(set) var ids: Set<RemoteEntry.ID> = []
    /// 最后点到的那一行：方向键从它开始移动。
    private(set) var lead: RemoteEntry.ID?

    /// 恰好选中一行时的那一行；没选或多选都是 nil。
    var single: RemoteEntry.ID? { ids.count == 1 ? ids.first : nil }
    var isMultiple: Bool { ids.count > 1 }

    func contains(_ id: RemoteEntry.ID) -> Bool { ids.contains(id) }

    mutating func select(_ id: RemoteEntry.ID) {
        ids = [id]
        lead = id
    }

    mutating func toggle(_ id: RemoteEntry.ID) {
        ids.remove(Self.parentRowID)
        if ids.remove(id) == nil { ids.insert(id) }
        lead = id
    }

    /// 条目要被删了，不再留在选中里（之后出现同名文件也不会莫名其妙是选中的）。
    mutating func deselect(_ entries: [RemoteEntry]) {
        ids.subtract(entries.map(\.id))
    }

    mutating func clear() { self = RemoteRowSelection() }

    /// 在条目行上按下鼠标。返回 true = 普通单击，调用方可以接着做单击的事（预览）。
    mutating func press(_ id: RemoteEntry.ID, modifiers: NSEvent.ModifierFlags) -> Bool {
        // ⌃ 点击是右键：点在多选里的一行上要保住整组，菜单才作用于全部。
        if modifiers.contains(.control), isMultiple, contains(id) { return false }
        if modifiers.contains(.command) {
            toggle(id)
            return false
        }
        select(id)
        return true
    }

    /// 在 `entry` 上点右键时菜单作用于哪些条目：点在多选里 = 整组（按列表顺序），否则只有它自己。
    func targets(for entry: RemoteEntry, in entries: [RemoteEntry]) -> [RemoteEntry] {
        guard isMultiple, contains(entry.id) else { return [entry] }
        return entries.filter { ids.contains($0.id) }
    }
}
