import Foundation

/// 左 nav 的逻辑分区。Hashable 让它能进 Set / 作 Dictionary key（counts 字典）。
nonisolated enum NavSection: Hashable, Sendable {
    case allHosts
    case pinned
    case recent
    case group(String)
    case ungrouped
}

/// Welcome 窗口的过滤状态。`section` 决定主分类，`query` 是搜索词。
@MainActor
struct ServerFilter {
    var query: String = ""
    var section: NavSection = .allHosts

    /// 双过滤：先按 section 取子集，再按 query 字符串过滤。
    /// `recent` 段额外按 `lastConnectedAt` 倒序、截最多 20 条。
    func apply(to entries: [HostSearchIndex.Entry]) -> [ServerProfile] {
        var bySection = entries.filter { matches(section: section, $0) }
        if case .recent = section {
            bySection = Array(bySection
                .sorted { ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast) }
                .prefix(20))
        }
        let needle = HostSearchIndex.folded(query)
        return bySection.filter { $0.contains(needle) }.map(\.profile)
    }

    func apply(to profiles: [ServerProfile]) -> [ServerProfile] {
        apply(to: profiles.map(HostSearchIndex.Entry.init))
    }

    /// 每个 NavSection 当前的命中数。section 始终用 `allHosts` 风格全集，再额外算每段；
    /// query 会一并应用到子集计数（用户搜索时 nav 计数立即反映）。
    ///
    /// **一趟过，别改回「每段扫一遍」。** 这是 `WelcomeSidebar.body` 的第一行，
    /// 而 body 在**搜索框每一次击键**与**主机列表每按一次 ↑/↓**（`selectedProfileID`
    /// 是 `WelcomeView` 的 `@State`）都要重跑一次。
    ///
    /// 改前是「每个 section 各扫一遍 profiles」，其中分组那一段是
    /// `for g in allGroups { profiles.filter { $0.group == g } }` ——
    /// 2000 台 × 60 组 = 12 万次 `ServerProfile.group` 取值。SwiftData 的属性
    /// 读要走一遍持久化 / 观察机制（实测约 0.4µs 一次），于是这一行**单独就要
    /// 50ms**（空 query）/ 63ms（打字中）。改成一趟过之后每台主机只取 3 次值，
    /// 后来连这 3 次也省了：字段从 `HostSearchIndex` 存着的值里取。
    /// 读数与闸门见 `uTermTests/Features/Welcome/WelcomeSidebarCostTests`。
    ///
    /// 语义与改前逐字等价（`WelcomeSidebarCountsEquivalenceTests` 逐档比字典）：
    /// 分组键取自 profiles 自身（不是 `ServerGroup` 表），命中数为 0 的分组仍然
    /// 出现在字典里（值 0），未出现的键由调用方 `?? 0` 兜底。
    static func counts(in entries: [HostSearchIndex.Entry], query: String) -> [NavSection: Int] {
        let needle = HostSearchIndex.folded(query)
        var all = 0, pinned = 0, recent = 0, ungrouped = 0
        var groupHits: [String: Int] = [:]

        for entry in entries {
            if !entry.group.isEmpty, groupHits[entry.group] == nil { groupHits[entry.group] = 0 }
            guard entry.contains(needle) else { continue }
            all += 1
            if entry.isPinned { pinned += 1 }
            if entry.lastConnectedAt != nil { recent += 1 }
            if entry.group.isEmpty { ungrouped += 1 } else { groupHits[entry.group, default: 0] += 1 }
        }

        var result: [NavSection: Int] = [:]
        result.reserveCapacity(groupHits.count + 4)
        result[.allHosts] = all
        result[.pinned] = pinned
        result[.recent] = recent
        result[.ungrouped] = ungrouped
        for (name, hits) in groupHits { result[.group(name)] = hits }
        return result
    }

    static func counts(for profiles: [ServerProfile], query: String) -> [NavSection: Int] {
        counts(in: profiles.map(HostSearchIndex.Entry.init), query: query)
    }

    // MARK: private

    private func matches(section: NavSection, _ entry: HostSearchIndex.Entry) -> Bool {
        switch section {
        case .allHosts:        return true
        case .pinned:          return entry.isPinned
        case .recent:          return entry.lastConnectedAt != nil
        case .group(let g):    return entry.group == g
        case .ungrouped:       return entry.group.isEmpty
        }
    }
}
