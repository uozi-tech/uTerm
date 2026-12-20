import Foundation

/// 终端窗口「＋」菜单、手机 Code 页切换设备的菜单里，主机那一节怎么排。
///
/// 主机少（`flatLimit` 台以内）直接平铺：置顶的在前，其余按名称。主机多了平铺就是一长条，按分组收进子菜单：
/// 置顶的仍在第一层，每个分组一个子菜单，没分组的收进「未分组」；一个分组都没有时就只有置顶的加一个装着其余
/// 主机的子菜单。「仅 SFTP」的主机默认不列（开不了终端）；只读记录的地方（Code）要列。
nonisolated struct TerminalNewTabMenuLayout: Equatable {
    struct Group: Equatable {
        /// nil = 「未分组」（界面上的名字由视图给）。
        let name: String?
        let hostIDs: [UUID]
    }

    /// 第一层直接列的主机。
    let topLevel: [UUID]
    /// 子菜单，按分组名排序，「未分组」在最后。
    let groups: [Group]

    static let flatLimit = 10

    struct Host: Equatable {
        let id: UUID
        let name: String
        let group: String?
        let isPinned: Bool
        let sftpOnly: Bool
    }

    init(topLevel: [UUID], groups: [Group]) {
        self.topLevel = topLevel
        self.groups = groups
    }

    init(hosts: [Host], includesSFTPOnly: Bool = false) {
        let byName: (Host, Host) -> Bool = { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let choices = hosts.filter { includesSFTPOnly || !$0.sftpOnly }
        guard choices.count > Self.flatLimit else {
            let sorted = choices.sorted { lhs, rhs in
                lhs.isPinned != rhs.isPinned ? lhs.isPinned : byName(lhs, rhs)
            }
            self.init(topLevel: sorted.map(\.id), groups: [])
            return
        }
        let pinned = choices.filter(\.isPinned).sorted(by: byName)
        let rest = choices.filter { !$0.isPinned }
        func groupName(_ host: Host) -> String? {
            guard let name = host.group?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            return name
        }
        let named = Dictionary(grouping: rest.filter { groupName($0) != nil }) { groupName($0)! }
        var groups = named.keys
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { Group(name: $0, hostIDs: named[$0]!.sorted(by: byName).map(\.id)) }
        let ungrouped = rest.filter { groupName($0) == nil }.sorted(by: byName)
        if !ungrouped.isEmpty { groups.append(Group(name: nil, hostIDs: ungrouped.map(\.id))) }
        self.init(topLevel: pinned.map(\.id), groups: groups)
    }
}

extension TerminalNewTabMenuLayout.Host {
    init(_ profile: ServerProfile) {
        self.init(id: profile.id, name: profile.name, group: profile.group, isPinned: profile.isPinned,
                  sftpOnly: profile.sftpOnly)
    }
}
