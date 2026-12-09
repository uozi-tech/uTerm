import SwiftData
import SwiftUI

/// 工作区「+」弹出的新建终端 / 浏览文件选择框的内容：和主机页同样分组、同样的卡片与网格
///（`MCardGrid`，宽屏两列起、窄屏一列；最小列宽比主机页小一点，见 `minColumnWidth`）。先「我的 Mac」（只有终端才有），再按主机分组。
/// 卡片是主机页的 `HostCard`，不给菜单：点卡片 = 选这台主机。
struct NewTabHostPicker: View {
    let hosts: [ServerProfile]
    let kind: MConnectKind
    /// 只有终端给：Mac 的本机终端。
    var macs: RemoteMacDirectory?
    let onOpenMac: (RemoteMacClient, UUID) -> Void
    let onOpenHost: (ServerProfile) -> Void

    @Query(sort: [SortDescriptor(\ServerGroup.sortOrder)]) private var groups: [ServerGroup]

    /// 网格的最小列宽。抽屉比整屏窄：Duo 展开时抽屉内容约 604pt，按主机页的 300pt 只排得下一列；
    /// 卡片在 280pt 宽时字段仍放得下（时间会先让位，见 `HostCard`），这样 Duo 展开时一行两张，
    /// Duo 外屏、普通 iPhone 竖屏（抽屉 ≤ 440pt）仍是一列。
    static let minColumnWidth: CGFloat = 280

    /// 选择框里的主机分组：终端不列只开文件的主机；分组、组序、组名同主机页（`ServerGrouping.grouped`），
    /// 同一个 `id` 只留一条（同主机页，重复的 `id` 会画成空白格）。
    static func sections(_ hosts: [ServerProfile], kind: MConnectKind)
        -> [(name: String, hosts: [ServerProfile])] {
        let candidates = kind == .terminal ? hosts.filter { !$0.sftpOnly } : hosts
        return ServerGrouping.grouped(candidates.uniquedByID())
    }

    var body: some View {
        let sections = Self.sections(hosts, kind: kind)
        let groupColors = ServerGroupTint.colors(for: groups)
        // 懒加载的取舍同主机页（`HostsScreen.eagerHostLimit`）。
        let lazy = hosts.count > HostsScreen.eagerHostLimit
        MCardList(alignment: .leading, lazy: lazy) {
            if let macs {
                // 一台 Mac 都没有时不出标题（行也不出）。
                if !macs.pairedMacs.isEmpty {
                    MSectionLabel(ServerGrouping.sectionTitle(String(localized: "我的 Mac"),
                                                              count: macs.pairedMacs.count))
                }
                MacTerminalRows(directory: macs, minColumnWidth: Self.minColumnWidth, onOpen: onOpenMac)
            }
            if sections.isEmpty {
                if macs?.pairedMacs.isEmpty ?? true {
                    Text("没有可连接的主机").font(M.sans(14)).foregroundStyle(M.text3)
                        .frame(maxWidth: .infinity).padding(.top, 40)
                }
            } else {
                ForEach(sections, id: \.name) { section in
                    MSectionLabel(ServerGrouping.sectionTitle(section.name, count: section.hosts.count))
                    MCardGrid(minColumnWidth: Self.minColumnWidth, lazy: lazy) {
                        ForEach(section.hosts) { host in
                            HostCard(info: HostCardInfo(host),
                                     groupColor: ServerGroupTint.color(for: host.group, colors: groupColors),
                                     onOpen: { onOpenHost(host) })
                                .equatable()
                        }
                    }
                }
            }
        }
    }
}
