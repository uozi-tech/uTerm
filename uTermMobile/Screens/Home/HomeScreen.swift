import UDesignKit
import SwiftUI
import SwiftData

/// 首页：能连的设备都在这里——「继续」（开着的终端与文件、等你处理的 Code、刚看过的屏幕）、我的 Mac、SSH 主机（真实
/// SwiftData `ServerProfile`，按分组）、Provider 给的目标。它们都是「一台要连的设备」，不按连接方式拆成几页
///（2026-12-22 用户定：原来「主机」「Provider」两个标签合成这一页）。
///
/// 顶上一排筛选（`HomeFilterBar`）；iPad 横屏由侧栏代替，屏幕矮时收成工具栏里的菜单。
/// 点主机卡片弹出详情抽屉，菜单可连接 / 文件 / 编辑 / 删除。
struct HomeScreen: View {
    @Environment(\.modelContext) private var context
    @Environment(MobileStore.self) private var store
    /// 可选：删主机时先收掉它的会话。单独挂首页的探针 / 画廊不注入它。
    /// **别在 `body` 里读它的属性**：一读，工作区每次增减标签整页（全部主机卡片）都要重算，见 `HomeContinueSection`。
    @Environment(MobileWorkspace.self) private var workspace: MobileWorkspace?
    /// 只看有没有注入（决定「+」里有哪几项），不读它们的属性。
    @Environment(RemoteMacDirectory.self) private var macs: RemoteMacDirectory?
    @Environment(ProviderDirectory.self) private var providers: ProviderDirectory?
    @Environment(\.mChrome) private var chrome
    @Environment(\.mHasSidebar) private var hasSidebar
    /// 可选：决定有主机时还显不显示体验卡。单独挂首页的探针 / 画廊不注入它。
    @Environment(SubscriptionStore.self) private var subscriptions: SubscriptionStore?

    @Query(sort: [SortDescriptor(\ServerProfile.sortOrder)]) private var storedHosts: [ServerProfile]
    /// 同一个 `id` 只留一条：同步刚导入的重复主机在下次启动合并（`ServerProfileStore.mergeDuplicateIDs`）之前
    /// 不显示成两张一样的卡片。
    private var hosts: [ServerProfile] { storedHosts.uniquedByID() }
    @Query(sort: [SortDescriptor(\ServerGroup.sortOrder)]) private var groups: [ServerGroup]

    @State private var inspecting: ServerProfile?
    @State private var editing: ServerProfile?
    @State private var creating = false
    @State private var pendingDelete: ServerProfile?
    /// Provider 的管理页开着；从添加链接进来时带着要添加的地址。
    @State private var managingProviders: ProviderManagement?
    /// 详情面板 / 新建表单收完之后要做的事（编辑页、连接）。在各自的 `onDismiss` 里执行，不按固定延时。
    @State private var afterDismiss = MAfterDismiss()
    /// 「免费体验还剩 N 天」的提示上次被关掉的时间（秒，0 = 没关过）。
    @AppStorage(DefaultsKey.freeTrialReminderDismissedAt) private var trialReminderDismissedAt = 0.0

    /// 设备卡片的最小列宽。比别的卡片网格（`M.cardMinColumnWidth`，300）小一点：卡片只有两行，Duo 合上横握
    ///（可用 562pt）排得下两列，iPad 11 寸横屏除去侧栏（888pt）排得下三列。
    nonisolated static let minColumnWidth: CGFloat = 272

    /// 屏幕矮（Duo 合上横握、手机横屏）：「继续」压成一行小标签，筛选收进工具栏，首屏多看几台设备。
    /// 没量到尺寸时（单独挂的探针、画廊）按不矮算。
    static func isShort(_ chrome: MChromeGeometry) -> Bool {
        chrome.root.height > 0 && chrome.screen.height < 500
    }

    var body: some View {
        // 三个派生量在这里**各求一次**，往下传。
        //
        // 改前它们是三个计算属性，其中 `groupColorHexes` 由 `card(_:)` 逐行调用 ——
        // 每渲染一行就重建一次整张「组名 → hex」字典再解析一次十六进制，
        // 也就是 O(主机 × 分组)。
        //
        // 这里**不做跨 body 的记忆化**：cache key 只能拿 `hosts.count` 之类的
        // O(1) 签名，而「改了某台主机的分组名」恰恰不改条数 —— 编辑表单一关
        // 分组就会停在旧值。派生量本来每次 body 也只需要一趟，跨 body 缓存
        // 换不来什么，却要拿正确性去赌。
        let hosts = hosts
        let filter = store.homeFilter
        let groupColors = ServerGroupTint.colors(for: groups)
        let short = Self.isShort(chrome)

        return MScreen(title: MTab.home.label,
                       sub: String(localized: "\(hosts.count) 台主机"),
                       maxContentWidth: M.gridContentWidth, pinsHeader: true, actions: {
            if short, !hasSidebar {
                HomeFilterReader(hosts: hosts) { HomeFilterMenu(options: $0) }
            }
            MRoundBtn(icon: "search", title: String(localized: "搜索")) { store.showPalette = true }
            addMenu
        }) {
            VStack(spacing: 12) {
                HomeContinueSection(compact: short)

                if !short, !hasSidebar {
                    HomeFilterReader(hosts: hosts) { HomeFilterBar(options: $0) }
                }

                // 免费体验的最后几天提示一次，关掉后当天不再出现。订阅了的人没有 `.trial` 这个状态。
                if case .trial(let daysLeft) = subscriptions?.access,
                   FreeTrial.showsReminder(state: .active(daysLeft: daysLeft),
                                           dismissedAt: trialReminderDismissedAt > 0
                                               ? Date(timeIntervalSince1970: trialReminderDismissedAt) : nil,
                                           now: Date()) {
                    FreeTrialReminderCard(daysLeft: daysLeft,
                                          onSubscribe: { subscriptions?.paywallPresented = true },
                                          onDismiss: { trialReminderDismissedAt = Date().timeIntervalSince1970 })
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 16)
                }

                // 筛掉时仍挂着（见 `isShown`），收回它多占的那道间距；Provider 同。
                RemoteMacSection(isShown: filter.showsMacs)
                    .padding(.horizontal, 16)
                    .padding(.bottom, filter.showsMacs ? 0 : -12)

                // 体验主机：没有主机时始终显示。有主机后只给没订阅的人留在「全部」里（同步来的主机要订阅才能连，
                // 体验主机是他们唯一能用的）；订阅了又有主机就不再显示。权益还没读出来时按已订阅算，免得卡片闪一下又消失。
                if (hosts.isEmpty && filter.showsHosts) || (filter == .all && !(subscriptions?.isEntitled ?? false)) {
                    DemoHostCard(onTerminal: { store.openDemo(.terminal) }, onFiles: { store.openDemo(.sftp) })
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 16)
                }

                if filter.showsHosts {
                    if hosts.isEmpty {
                        MEmptyState(icon: "server", title: String(localized: "还没有主机"),
                                    message: String(localized: "添加一台主机，即可连接终端、浏览文件或运行命令。"),
                                    actionTitle: String(localized: "添加主机"), action: { creating = true })
                    } else {
                        // 宽屏（iPhone Duo 展开 / iPad / 横屏）一行排 2–3 张卡（MCardWindow 按宽度定列数），
                        // 窄屏连成一列。分组标题在网格外，独占一行。
                        MCardList(alignment: .leading, lazy: false) {
                            ForEach(HomeHostSection.sections(hosts, filter: filter)) { section in
                                MSectionLabel(ServerGrouping.sectionTitle(section.title, count: section.hosts.count))
                                MCardWindow(ids: section.hosts.map(ObjectIdentifier.init), minColumnWidth: Self.minColumnWidth,
                                            joinsSingleColumn: true, menu: { actions(section.hosts[$0]).menuElements() }) { index in
                                    card(section.hosts[index], groupColors: groupColors, last: index == section.hosts.count - 1,
                                         showsTime: filter == .recent)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                ProviderHomeSections(filter: filter) { managingProviders = ProviderManagement() }
                    .padding(.horizontal, 16)
            }
            .animation(.mSwap, value: filter)
        }
        // iPad 横屏没有筛选条：侧栏里选着的那一项没有了，由侧栏自己的 `HomeFilterReader` 改回「全部」。
        .refreshable {
            HostReachabilityMonitor.shared.refreshVisible()
            await providers?.refresh(force: true)
        }
        // 主机详情用自绘底部面板（MBottomPanel），不用 .sheet + 测量 detent（真机上「有时候很高」）。
        .mBottomPanel(item: $inspecting, onDismiss: runAfterDismiss) { host in
            HostSheet(host: host,
                      groupColor: ServerGroupTint.color(for: host.group, colors: groupColors),
                      onConnect: { inspecting = nil; store.openTerminal(host) },
                      onSFTP: { inspecting = nil; store.openSFTP(host) },
                      onEdit: {
                          // 面板收完再弹编辑页：两层弹层同时换，后一个会被系统丢掉。
                          afterDismiss.schedule { editing = host }
                          inspecting = nil
                      })
        }
        .sheet(isPresented: $creating, onDismiss: runAfterDismiss) {
            // 新建主机保存后自动连接（sftpOnly → 文件浏览，否则 → 终端）。
            // 等表单收完再展开工作区，避免与 sheet dismiss 同帧冲突。
            HostFormSheet(host: nil) { newHost in
                afterDismiss.schedule {
                    store.requestConnect(newHost, kind: newHost.sftpOnly ? .sftp : .terminal)
                }
            }
            .presentationDragIndicator(.visible)
            .mSheetContentMargins()
        }
        .sheet(item: $editing) { host in
            HostFormSheet(host: host).presentationDragIndicator(.visible).mSheetContentMargins()
        }
        .sheet(item: $managingProviders) { management in
            NavigationStack {
                ProviderSettingsScreen(initialEndpoint: management.endpoint)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("完成") { managingProviders = nil } }
                    }
            }
        }
        .alert("删除「\(pendingDelete?.name ?? "")」？", item: $pendingDelete) { h in
            Button("删除主机", role: .destructive) { delete(h) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("将一并删除该主机保存的密码 / 口令。此操作无法撤销。")
        }
        .onChange(of: store.requestNewServer) { _, newVal in
            if newVal { creating = true; store.requestNewServer = false }
        }
        .onChange(of: store.providerLink, initial: true) { _, link in
            guard let link, providers != nil else { return }
            store.providerLink = nil
            managingProviders = ProviderManagement(endpoint: link.endpoint)
        }
    }

    /// 「+」：新建主机、配对 Mac、添加 Provider。只能建主机时（探针、画廊）是个普通按钮。
    @ViewBuilder private var addMenu: some View {
        if macs == nil, providers == nil {
            MRoundBtn(icon: "plus", title: String(localized: "新建主机"), filled: true) { creating = true }
        } else {
            MMenu {
                Button { creating = true } label: { Label("新建主机", systemImage: "server.rack") }
                if macs != nil {
                    Button { store.requestMacPairing = true } label: { Label("配对 Mac", systemImage: "laptopcomputer") }
                }
                if providers != nil {
                    Button { managingProviders = ProviderManagement() } label: {
                        Label("添加 Provider", systemImage: "display")
                    }
                }
            } label: {
                Label(String(localized: "添加", comment: "首页工具栏「+」：新建主机、配对 Mac、添加 Provider"), systemImage: "plus")
                    .labelStyle(.iconOnly)
                    // 工具栏里的菜单不跟根视图的 `.tint`，会用系统蓝，和旁边的搜索按钮不是一个颜色。
                    .foregroundStyle(M.accentInk)
            }
        }
    }

    private struct ProviderManagement: Identifiable {
        let id = UUID()
        var endpoint: ProviderEndpoint?
    }

    private func runAfterDismiss() {
        let action = afterDismiss.take()
        action?()
    }

    private func card(_ host: ServerProfile, groupColors: [String: Color], last: Bool, showsTime: Bool) -> some View {
        HostCard(info: HostCardInfo(host),
                 groupColor: ServerGroupTint.color(for: host.group, colors: groupColors),
                 last: last, showsTime: showsTime,
                 onOpen: { inspecting = host },
                 actions: actions(host))
            .equatable()
    }

    private func actions(_ host: ServerProfile) -> HostCard.Actions {
        HostCard.Actions(onConnect: { store.openTerminal(host) },
                         onSFTP: { store.openSFTP(host) },
                         onEdit: { editing = host },
                         onDelete: { pendingDelete = host })
    }

    private func delete(_ host: ServerProfile) {
        // 先收掉这台主机开着的会话：标签强持着 `ServerProfile`，删掉以后再读它的属性会崩。
        if let workspace {
            workspace.closeSessions(ofHost: host.persistentModelID)
            if workspace.isEmpty { store.showWorkspace = false }
        }
        // 钥匙串 secrets / 端口转发规则 / 跳板机悬空引用一并清理（改前漏了后三者）。
        ServerProfileStore(context: context).delete(host)
        pendingDelete = nil
    }
}

/// 首页里主机的一段。
struct HomeHostSection: Identifiable {
    let title: String
    let hosts: [ServerProfile]
    var id: String { title }

    /// 按筛选分段：「全部」「主机」按分组，某个分组只有它自己，「置顶」「最近」各一段（最近按连接时间排）。空的不出。
    static func sections(_ hosts: [ServerProfile], filter: HomeFilter) -> [HomeHostSection] {
        let sections: [HomeHostSection]
        switch filter {
        case .all, .hosts:
            sections = ServerGrouping.grouped(hosts).map { HomeHostSection(title: $0.name, hosts: $0.hosts) }
        case .group(let name):
            sections = ServerGrouping.grouped(hosts).filter { $0.name == name }
                .map { HomeHostSection(title: $0.name, hosts: $0.hosts) }
        case .pinned:
            sections = [HomeHostSection(title: String(localized: "sidebar.pinned", defaultValue: "置顶", comment: "侧栏：置顶的主机（列表名，不是动作）"),
                                        hosts: hosts.filter(\.isPinned))]
        case .recent:
            sections = [HomeHostSection(title: String(localized: "最近", comment: "侧栏：最近连接的主机"),
                                        hosts: ServerGrouping.recent(hosts))]
        case .macs, .provider:
            sections = []
        }
        return sections.filter { !$0.hosts.isEmpty }
    }
}

/// 卡片要画的字段，由首页从 `ServerProfile` 抄一份值。
///
/// 卡片不直接读 SwiftData 对象：iCloud 合并数据时 SwiftData 对每台主机都发「跳板机变了」，凡是读过这台主机
/// 任何一个字段的视图都跟着重算，不管读的是哪个字段、值变没变（Duo 回前台的头 1.4 秒里 22 张卡重算 480 次，
/// 2026-11-16 实测；把读跳板机的那一处挪进子视图也没用）。抄成值以后，首页照样会被叫醒重算一遍，
/// 卡片按这份值判等，没变就不重算。
struct HostCardInfo: Equatable {
    let name: String
    let endpoint: String
    let monogram: String
    let groupLabel: String
    let authLabel: String
    let isPinned: Bool
    let sftpOnly: Bool
    let lastConnectedAt: Date?
    /// 在线探测的端点；走跳板机 / 没填地址时为 nil，不探也不画角标。
    let reachabilityKey: HostEndpointKey?

    init(_ host: ServerProfile) {
        name = host.name
        endpoint = host.endpointWithPort
        monogram = host.monogram
        groupLabel = host.groupLabel
        authLabel = host.authMethod.label
        isPinned = host.isPinned
        sftpOnly = host.sftpOnly
        lastConnectedAt = host.lastConnectedAt
        reachabilityKey = HostEndpointKey(host)
    }
}

/// 主机卡片：头像、名字、地址，尾部「…」菜单。首页：点击弹详情抽屉，「…」与长按菜单含连接 / 文件 / 编辑 / 删除。
/// 新建标签页的选择框也用它：不给 `actions`，没有菜单，点卡片 = 选这台主机。
///
/// 只有两行：分组写在组头上，登录方式在详情抽屉里，卡片上不再重复（2026-12-22 改版，一屏能多看几台）。
///
/// 按「字段值 + 组色 + 有没有菜单」判等（闭包不比）：首页每次重算都给每张卡新建一套闭包，不判等的话每张卡都要跟着重算。
struct HostCard: View, Equatable {
    static func == (lhs: HostCard, rhs: HostCard) -> Bool {
        lhs.info == rhs.info && lhs.groupColor == rhs.groupColor && (lhs.actions == nil) == (rhs.actions == nil)
            && lhs.last == rhs.last && lhs.showsTime == rhs.showsTime
    }

    /// 「…」菜单与长按菜单里的操作。
    struct Actions {
        var onConnect: () -> Void
        var onSFTP: () -> Void
        var onEdit: () -> Void
        var onDelete: () -> Void

        /// `separatesDelete`：「…」菜单里「删除」前面有一条分隔线，长按菜单没有。
        func menuElements(separatesDelete: Bool = false) -> [UIMenuElement] {
            func item(_ title: String, _ symbol: String, attributes: UIMenuElement.Attributes = [],
                      run: @escaping () -> Void) -> UIAction {
                UIAction(title: title, image: UIImage(systemName: symbol), attributes: attributes) { _ in run() }
            }
            let delete = item(String(localized: "删除"), "trash", attributes: .destructive, run: onDelete)
            return [item(String(localized: "连接终端"), "terminal", run: onConnect),
                    item(String(localized: "浏览文件"), "folder", run: onSFTP),
                    item(String(localized: "编辑"), "pencil", run: onEdit),
                    separatesDelete ? UIMenu(options: .displayInline, children: [delete]) : delete]
        }
    }

    let info: HostCardInfo
    var groupColor: Color? = nil
    /// 连成一整块列表时是不是最后一行（`mDeviceChrome`）。
    var last = true
    /// 写上次连接是什么时候（筛到「最近」时）。
    var showsTime = false
    var onOpen: () -> Void
    /// nil = 不出菜单（选择框里）。
    var actions: Actions? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 共享格式化器。**别改回「每行现建一个」**——这是逐行调用的。
    private var lastText: String { UTermFormat.relative(info.lastConnectedAt, fallback: String(localized: "从未连接")) }

    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        Button(action: onOpen) {
            HStack(spacing: 10) {
                avatar
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(info.name).font(M.sans(16, weight: .semibold))
                            .foregroundStyle(M.text).lineLimit(large ? 3 : 1)
                        if info.isPinned { MIcon(name: "tag", size: 11, color: M.warning) }
                    }
                    Text(info.endpoint)
                        .font(M.mono(12.5)).foregroundStyle(M.text3).lineLimit(large ? 2 : 1)
                }
                Spacer(minLength: 4)
                if info.sftpOnly { MChip(text: String(localized: "仅 SFTP"), icon: "folder") }
                if showsTime {
                    // 窄屏让位给名字和地址：时间单行截断。
                    Text(lastText).font(M.sans(12)).foregroundStyle(M.text3)
                        .lineLimit(1).layoutPriority(-1)
                }
                if let actions {
                    MLazyMenu(title: String(localized: "更多操作"),
                              items: { actions.menuElements(separatesDelete: true) }) {
                        MIcon(name: "ellipsis", size: 18, color: M.text3)
                            .frame(width: M.minTarget, height: M.minTarget)
                            .contentShape(Rectangle())
                            .contentShape(.hoverEffect, Circle())
                    }
                    .padding(.vertical, -5).padding(.trailing, -6)   // 命中区 44pt，不撑高卡片
                }
            }
            .mDeviceChrome(last: last)
        }
        .buttonStyle(MPressStyle())
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: MRadius.card))
        // 平常的长按菜单由 `MCardWindow` 统一挂；辅助功能字号下它退回普通网格，卡片自己挂。
        .modifier(HostCardContextMenu(actions: large ? actions : nil))
    }

    /// 分组色色块 + 首字母，角标 = 在线状态（见 `HostAvatar`）。
    private var avatar: some View {
        HostAvatar(monogram: info.monogram,
                   tint: groupColor,
                   reachability: info.reachabilityKey.map(HostReachabilityMonitor.shared.entry(for:)))
            .watchesReachability(of: info.reachabilityKey)
    }
}

/// 主机卡片的长按菜单；没有操作时不挂（选择框里长按不该弹出编辑 / 删除）。
private struct HostCardContextMenu: ViewModifier {
    let actions: HostCard.Actions?

    func body(content: Content) -> some View {
        if let actions {
            content.mContextMenu(preview: RoundedRectangle(cornerRadius: MRadius.card)) {
                Button { actions.onConnect() } label: { Label("连接终端", systemImage: "terminal") }
                Button { actions.onSFTP() } label: { Label("浏览文件", systemImage: "folder") }
                Button { actions.onEdit() } label: { Label("编辑", systemImage: "pencil") }
                Button(role: .destructive) { actions.onDelete() } label: { Label("删除", systemImage: "trash") }
            }
        } else {
            content
        }
    }
}
