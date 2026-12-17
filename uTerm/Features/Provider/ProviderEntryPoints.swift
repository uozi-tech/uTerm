import Foundation

/// 一个目标给用户的入口：看屏幕、开终端、浏览文件。按 `features` 给，不按 `kind` 推断（协议第 14 节）。
nonisolated enum ProviderEntryPoint: String, CaseIterable, Sendable {
    case screen, terminal, files
}

nonisolated extension ProviderTarget {
    /// 这个目标能打开的入口，按点卡片时的先后：有画面开画面，没有画面开终端，再没有开文件。
    ///
    /// - 画面要认识 `kind`：指针还是触控、键怎么送都由它定。终端、文件与 `kind` 无关，不认识的种类也能开。
    /// - 终端只给能控制的目标：协议只对 `control` 列出它（第 4 节），列错了也不开一个打不了字的终端。
    /// - 文件不看权限：`view` 的目标上是只读的（第 11 节）。
    var entryPoints: [ProviderEntryPoint] {
        var points: [ProviderEntryPoint] = []
        if has(.screen), knownKind != nil { points.append(.screen) }
        if has(.terminal), canControl { points.append(.terminal) }
        if has(.files) { points.append(.files) }
        return points
    }

    /// 没有画面、只能读的目标：文件是只读的。说「只读」而不是「只能观看」。
    var isReadOnly: Bool { !canControl }
}

extension ProviderDirectory.Row {
    /// 现在能打开的入口（不可用、账户没授权时为空）。
    var entryPoints: [ProviderEntryPoint] { canOpen ? target.entryPoints : [] }

    /// 点卡片打开的那一个。
    var primaryEntry: ProviderEntryPoint? { entryPoints.first }

    func offers(_ entry: ProviderEntryPoint) -> Bool { entryPoints.contains(entry) }

    /// 卡片尾部的图标按钮：终端与文件（画面由点卡片打开，不另放按钮）。
    var quickEntries: [ProviderEntryPoint] { entryPoints.filter { $0 != .screen } }
}

nonisolated extension ProviderHostID {
    /// 这个主机编号是不是某个 Provider 目标的（`make` 写的版本位是 8，`ServerProfile` 的是随机的 v4）。
    /// 只看编号就能分清，不用等目录：账户移除后留着的终端标签、手机上挂着的临时主机都靠它认。
    static func isProviderTarget(_ id: UUID) -> Bool {
        (id.uuid.6 >> 4) == 0x8
    }
}

/// 入口的说法与图标，两端的卡片、菜单共用。
nonisolated extension ProviderEntryPoint {
    /// 菜单项、图标按钮的提示：动宾短语。
    var actionTitle: String {
        switch self {
        case .screen: String(localized: "查看屏幕", comment: "Provider 目标的菜单项")
        case .terminal: String(localized: "打开终端", comment: "Provider 目标的菜单项")
        case .files: String(localized: "浏览文件", comment: "Provider 目标的菜单项")
        }
    }

    var systemImage: String {
        switch self {
        case .screen: "display"
        case .terminal: "terminal"
        case .files: "folder"
        }
    }
}
