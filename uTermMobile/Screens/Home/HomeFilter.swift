import SwiftUI

/// 首页（和 iPad 侧栏）只看哪一部分设备。
enum HomeFilter: Hashable {
    case all
    case pinned
    case recent
    /// 配对过的 Mac（连同附近的）。
    case macs
    /// 全部 SSH 主机。
    case hosts
    /// 某个 Provider 给的目标（`ProviderAccount.id`）。
    case provider(UUID)
    /// 某个主机分组，按显示出来的组名（没有分组的是 `ServerGrouping.ungroupedLabel`）。
    case group(String)

    var showsMacs: Bool { self == .all || self == .macs }

    var showsHosts: Bool {
        switch self {
        case .all, .pinned, .recent, .hosts, .group: true
        case .macs, .provider: false
        }
    }

    func showsProvider(_ id: UUID) -> Bool { self == .all || self == .provider(id) }

    var showsProviders: Bool {
        switch self {
        case .all, .provider: true
        default: false
        }
    }
}

/// 筛选条、侧栏里的一项。
struct HomeFilterOption: Identifiable, Equatable {
    let filter: HomeFilter
    let title: String
    /// 有几台；「全部」不标。
    var count: Int?

    var id: HomeFilter { filter }

    /// 此刻有哪些可选的。没有内容的不列；只有一类设备时不列那一类（和「全部」一样），只有一个分组时不列分组。
    static func options(pinned: Int, recent: Int, macs: Int, hosts: Int,
                        providers: [(id: UUID, name: String, count: Int)],
                        groups: [(name: String, count: Int)]) -> [HomeFilterOption] {
        var options = [HomeFilterOption(filter: .all, title: String(localized: "全部"))]
        if pinned > 0 {
            options.append(.init(filter: .pinned, title: String(localized: "sidebar.pinned", defaultValue: "置顶", comment: "侧栏：置顶的主机（列表名，不是动作）"), count: pinned))
        }
        if recent > 0 {
            options.append(.init(filter: .recent, title: String(localized: "最近", comment: "侧栏：最近连接的主机"), count: recent))
        }
        let kinds = (macs > 0 ? 1 : 0) + (hosts > 0 ? 1 : 0) + providers.count
        if kinds > 1 {
            if macs > 0 { options.append(.init(filter: .macs, title: String(localized: "我的 Mac"), count: macs)) }
            if hosts > 0 {
                options.append(.init(filter: .hosts, title: String(localized: "tab.hosts", defaultValue: "主机", comment: "首页筛选：SSH 主机（复数：Hosts）"), count: hosts))
            }
            options += providers.map { .init(filter: .provider($0.id), title: $0.name, count: $0.count) }
        }
        if groups.count > 1 {
            options += groups.map { .init(filter: .group($0.name), title: $0.name, count: $0.count) }
        }
        return options
    }
}

/// 把此刻的选项算好交给 `content`：Mac、Provider 的目录只在这里读，首页的 `body` 不跟着它们重算。
/// 选着的那一项没有了（分组改名、移除了 Provider）就回到「全部」。
struct HomeFilterReader<Content: View>: View {
    let hosts: [ServerProfile]
    @ViewBuilder let content: ([HomeFilterOption]) -> Content

    @Environment(MobileStore.self) private var store
    /// 都可选：样式画廊、探针直接挂首页时不注入。
    @Environment(RemoteMacDirectory.self) private var macs: RemoteMacDirectory?
    @Environment(ProviderDirectory.self) private var providers: ProviderDirectory?

    var body: some View {
        let options = HomeFilterOption.options(
            pinned: hosts.count(where: \.isPinned),
            recent: ServerGrouping.recent(hosts).count,
            macs: macs?.macs.count ?? 0,
            hosts: hosts.count,
            providers: providers?.sections.map { ($0.account.id, $0.account.name, $0.rows.count) } ?? [],
            groups: ServerGrouping.grouped(hosts).map { ($0.name, $0.hosts.count) })
        content(options)
            .onChange(of: options.map(\.filter), initial: true) { _, filters in
                if !filters.contains(store.homeFilter) { store.homeFilter = .all }
            }
    }
}

/// 首页顶上的筛选条：一排胶囊，横着滑。只有「全部」一项时不出现。
struct HomeFilterBar: View {
    let options: [HomeFilterOption]
    @Environment(MobileStore.self) private var store

    var body: some View {
        if options.count > 1 {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(options) { option in
                            chip(option).id(option.filter)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .scrollIndicators(.hidden)
                .mKeepsScrollContentInSafeArea()
                .onChange(of: store.homeFilter) { _, filter in
                    withAnimation(.mSwap) { proxy.scrollTo(filter) }
                }
            }
        }
    }

    private func chip(_ option: HomeFilterOption) -> some View {
        let selected = store.homeFilter == option.filter
        return Button { withAnimation(.mSwap) { store.homeFilter = option.filter } } label: {
            Text(verbatim: option.title)
                .font(M.sans(13.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? .white : M.text)
                .lineLimit(1)
                .padding(.horizontal, 13).padding(.vertical, 7)
                .background(selected ? M.accent : M.card, in: Capsule())
                // 画出来约 32pt 高，能点的补到 44pt，不改排版。
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .padding(.vertical, -6)
        }
        .buttonStyle(MPressStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 筛选收成工具栏里的一个菜单：屏幕矮、放不下一整条时（Duo 合上横握、手机横屏）。
struct HomeFilterMenu: View {
    let options: [HomeFilterOption]
    @Environment(MobileStore.self) private var store

    var body: some View {
        @Bindable var store = store
        if options.count > 1 {
            MMenu {
                Picker(selection: $store.homeFilter) {
                    ForEach(options) { Text(verbatim: $0.title).tag($0.filter) }
                } label: {
                    Text("筛选")
                }
                .pickerStyle(.inline)
            } label: {
                Label("筛选", systemImage: store.homeFilter == .all
                    ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
            }
        }
    }
}
