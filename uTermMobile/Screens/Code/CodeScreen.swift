import SwiftUI
import UIKit
import SwiftData

/// 底部标签栏里的「Code」页：一台主机（或一台配对过的 Mac）上编码工具（Claude Code、Codex、Antigravity）的会话。
///
/// 一台主机一份（`ClaudeHistoryTab`），由根视图持有的 `MobileWorkspace.codes` 管着（横竖屏、外壳重建不丢，键盘归属、
/// 实时活动、归档、接管镜像和工作区的终端标签一起算）；这里只是画面：当前主机的会话列表 / 记录 / 终端，一个下拉菜单切换
/// 主机（`CodeHostMenu`）：窄屏上在页头，列表与详情并排时在列表顶上那一行。
///
/// 从没打开过任何一台时整页是选主机的列表（`CodeHostPicker`）。打开过之后就不再出它：进来默认打开上次看的那台
/// （`lastDevice`，重新打开 App 后也是），换一台用下拉菜单；一台都没开着（都关了、上次那台已经删了）是一页空的，中间一个
/// 同样的下拉菜单。
///
/// 键盘不在这里交：工作区屏是唯一的仲裁者（`WorkspaceScreen.keyboardOwner`），Code 页在前时它把键盘交给这里露着的终端。
/// 窄屏上进到一份记录、一个终端、一个控制台时导航栏和底部标签栏一起让开（终端要占满，键盘条才放得下）。
struct CodeScreen: View {
    @Environment(MobileStore.self) private var store
    @Environment(MobileWorkspace.self) private var workspace
    @Environment(\.modelContext) private var context
    @Environment(\.mAccent) private var accent
    @Environment(RemoteMacDirectory.self) private var remoteMacs: RemoteMacDirectory?
    /// 下拉菜单要列的那些（同主机页）。
    @Query(sort: [SortDescriptor(\ServerProfile.sortOrder)]) private var hosts: [ServerProfile]
    /// 上次看的是哪台设备（`AgentHistoryPinHost.stored`，空串 = 还没有）。
    @AppStorage(DefaultsKey.mobileCodeLastDevice) private var lastDevice = ""
    /// 打开一台已保存的主机（测试换成不连真主机的）。
    var makeServerCode: @MainActor (ServerProfile, ModelContainer) -> ClaudeHistoryTab = {
        ClaudeHistoryTab(server: $0, directory: nil, container: $1)
    }
    /// 「继续这个会话」等没做成（那台 Mac 不能新建终端等）。
    @State private var actionError: CodeActionFailure?
    @State private var switcher = CodeHostSwitcher()
    /// 这一页有多宽：放得下列表与详情并排时不要导航栏。
    @State private var pageWidth: CGFloat = 0
    @Environment(\.mChrome) private var chrome
    /// iPad 横屏：左边是自绘的侧栏，标签栏藏着（`MobileTabShell`）。
    @Environment(\.mHasSidebar) private var hasSidebar
    /// 当前主机在窄屏上露着详情、列表让开了（`CodeDetailCoversList`）：导航栏、底部标签栏一起收起。
    @State private var detailCoversList = false
    /// 系统标签栏在哪（全局坐标，`MTabBarFrameProbe`）：Duo 横握时它竖在状态栏那一列的下半截，额度放在它上面。
    @State private var tabBarFrame: CGRect?
    /// 这一页（一台主机那一层）在哪（全局坐标）：把侧列里的额度从这一页挪过去。
    @State private var pageFrame: CGRect = .zero

    /// 列表与详情并排（Duo 展开横屏、iPad、大屏 iPhone 横屏）：导航栏会在两栏上面单占一行，只为放一个主机名。
    /// 收掉它，切换主机的下拉菜单挪到列表顶上那一行（`codeHostSwitcher`），两栏都从顶上开始。
    private var sideBySide: Bool { pageWidth >= ClaudeHistoryBrowser.sideBySideMinWidth }

    /// Code 页在屏上：底部标签选在 Code、工作区没盖着。
    private var pageVisible: Bool { store.tab == .code && !store.showWorkspace }

    /// 可以打开上次的设备了：Code 页在屏上，而且上次的标签页已经开回来（`MobileWorkspace.awaitsRestore`）。
    /// 只在它变成 true 时开一次：用户关掉最后一台之后停在空的那一页，不马上又开出来。
    private var readyForLastDevice: Bool { pageVisible && !workspace.awaitsRestore }

    var body: some View {
        NavigationStack {
            if let active = workspace.activeCode {
                hostPage(active)
            } else if lastDevice.isEmpty {
                MScreen(title: "Code", embedsNavigationStack: false) {
                    CodeHostPicker(hosts: hosts, onOpenMac: open, onOpenHost: open)
                        .padding(.horizontal, 16)
                }
                .toolbarVisibility(hasSidebar ? .hidden : .automatic, for: .tabBar)
            } else {
                emptyPage
                    .toolbarVisibility(hasSidebar ? .hidden : .automatic, for: .tabBar)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pageWidth = $0 }
        .onChange(of: readyForLastDevice, initial: true) { _, ready in if ready { openLastDevice() } }
        .modifier(CodeTakeoverRestore(pageVisible: pageVisible))
        // 只记选过的那台：接管时在后台开出来、还没人看的不算。
        .onChange(of: workspace.chosenCode?.device, initial: true) { _, device in
            if let device { lastDevice = device.stored }
        }
        .alert(actionError?.title ?? "", item: $actionError) { _ in
            Button("好", role: .cancel) { actionError = nil }
        } message: { error in
            Text(verbatim: error.message)
        }
    }

    // MARK: - 一台主机

    /// 状态栏在侧边一列（Duo 横握）、这一列放得下时，额度那一块的位置（全局坐标）；否则额度照旧在会话列表底部。
    private func sideLimitsFrame(_ active: ClaudeHistoryTab) -> CGRect? {
        guard pageVisible, let column = chrome.sideColumn, let center = chrome.sideLimitsCenter,
              active.connection.history != nil else { return nil }
        return CodeSideLimitsPlacement.frame(column: column, center: center, screen: chrome.screen, root: chrome.root,
                                             tabBar: tabBarFrame, tabs: MTab.allCases.count)
    }

    private func hostPage(_ active: ClaudeHistoryTab) -> some View {
        switcher.openMac = open
        switcher.openHost = open
        let side = sideLimitsFrame(active)
        return ZStack {
            // 开过的主机都挂着、只露当前那一台：换回来时列表的滚动位置、详情里看着的都还在，跑着的终端不用重建。
            ForEach(workspace.codes) { code in
                let current = code.id == active.id
                ClaudeHistorySessionBody(tab: code, isActive: pageVisible && current,
                                         onFailure: { actionError = $0 }) { command, directory in
                    runInNewTerminal(code, command: command, directory: directory)
                }
                .opacity(current ? 1 : 0)
                .allowsHitTesting(current)
                .accessibilityHidden(!current)
                // 不在前面的那几台不管导航栏的去留。
                .transformPreference(CodeDetailCoversList.self) { if !current { $0 = false } }
            }
        }
        // Duo 展开竖屏：时间、信号只占顶行右端，整条顶行却都是安全区。详情盖住列表、导航栏收起来时伸进去，标题和时间
        // 同一行（标题自己让开时间，见 `codeDetailHeader`）；列表露着时那一行是系统的导航栏。
        .ignoresSafeArea(.container, edges: detailCoversList && chrome.statusRowHeight != nil ? .top : [])
        .environment(\.codeHostSwitcher, sideBySide ? switcher : nil)
        // 额度放进了状态栏那一列：会话列表底部不再列（也不再读，那一列自己读）。
        .environment(\.agentHistoryHidesAccountLimits, side != nil)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { pageFrame = $0 }
        .overlay(alignment: .topLeading) {
            if let side, let history = active.connection.history {
                CodeSideAccountLimits(history: history, width: side.width, height: side.height)
                    .offset(x: side.minX - pageFrame.minX, y: side.minY - pageFrame.minY)
            }
        }
        .background {
            MTabBarFrameProbe { frame in if frame != tabBarFrame { tabBarFrame = frame } }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // 没有导航栏、顶边也没有安全区（Duo 展开横屏）：顶上那一行离屏幕边留一点。
        .safeAreaPadding(.top, sideBySide && chrome.safeAreaInsets.top == 0 ? M.topBreath : 0)
        .onPreferenceChange(CodeDetailCoversList.self) { covers in detailCoversList = covers }
        // 铺到状态栏、导航栏后面：不铺就透出系统的底（深色是纯黑），和下面的列表、记录分成两截。
        .background { M.surface.ignoresSafeArea() }
        .navigationTitle(Text(verbatim: active.displayHostName))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { CodeHostMenu(active: active, switcher: switcher) }
        }
        .toolbarVisibility(detailCoversList || sideBySide ? .hidden : .automatic, for: .navigationBar)
        // 有侧栏（iPad 横屏）时标签栏一直藏着。
        .toolbarVisibility(detailCoversList || hasSidebar ? .hidden : .automatic, for: .tabBar)
        .animation(.easeOut(duration: 0.2), value: detailCoversList)
    }

    // MARK: - 选主机

    /// 以前打开过、此刻一台都没开着：还在等着把上次的开回来时转圈，否则中间一个下拉菜单选一台。
    private var emptyPage: some View {
        Group {
            if workspace.awaitsRestore {
                ProgressView()
            } else if CodeDeviceChoices(hosts: hosts, directory: remoteMacs, opened: workspace.codes).isEmpty {
                Text("没有可连接的主机").font(M.sans(14)).foregroundStyle(M.text3)
            } else {
                VStack(spacing: 14) {
                    MIcon(name: "code", size: 30, color: M.text4, weight: .light)
                        .frame(width: 64, height: 64)
                        .background(M.fillFaint)
                        .clipShape(Circle())
                    Text("查看主机或 Mac 上的 AI 编码会话").font(M.sans(14)).foregroundStyle(M.text3)
                        .multilineTextAlignment(.center)
                    MLazyMenu(title: String(localized: "选择主机"), items: {
                        CodeDeviceChoices(hosts: CodeDeviceChoices.hosts(in: context), directory: remoteMacs, opened: workspace.codes)
                            .menuElements(openMac: open, openHost: open)
                    }) { pickerLabel }
                }
                .padding(.horizontal, 30)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { M.surface.ignoresSafeArea() }
        .navigationTitle(Text(verbatim: "Code"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var pickerLabel: some View {
        HStack(spacing: 6) {
            Text("选择主机").font(M.sans(16, weight: .semibold))
            Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(accent)
        .padding(.horizontal, 18)
        .frame(minHeight: M.minTarget)
        .background(accent.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: MRadius.lg))
    }

    /// 打开上次看的那台。已经选着一台、那台已经不在了（删了主机、忘了那台 Mac）就不动；没订阅时也不替用户去连
    /// （同恢复上次的标签页）。
    private func openLastDevice() {
        guard workspace.chosenCode == nil, store.subscription?.isEntitled ?? true else { return }
        switch AgentHistoryPinHost(stored: lastDevice) {
        case .server(let id):
            if let host = hosts.first(where: { $0.id == id && !DemoHostProfile.isDemo($0) }) { open(host) }
        case .pairedMac(let id):
            if let mac = remoteMacs?.macs.first(where: { $0.deviceID == id }) { open(mac) }
        case .local, nil:
            break
        }
        // 上次的开不了，页上却已经露着一台（接管时在后台开出来的）：就当选了它，下次默认也是它。
        if workspace.chosenCode == nil, let shown = workspace.activeCode { workspace.activateCode(shown.id) }
    }

    private func open(_ host: ServerProfile) {
        workspace.openHistory(makeServerCode(host, context.container))
    }

    /// 此刻没看到它在线也照开：先等它被找到再连，连不上时页面上说明原因、可以重试。
    private func open(_ mac: RemoteMacDirectory.Mac) {
        guard let remoteMacs else { return }
        workspace.openHistory(ClaudeHistoryTab(pairedMac: remoteMacs.client(for: mac)) { [weak remoteMacs] in
            await remoteMacs?.waitUntilReachable(macID: mac.id)
        })
    }

    // MARK: - 在新终端里跑

    /// 配对的 Mac 上「继续这个会话」「＋新会话」（Mac 不认得 `codeTabAction` 时）：请它开一个本机终端（开在项目目录里），
    /// 再整台接管、把那个终端放到工作区前台。直连的主机不走这里，就在 Code 里起终端（`ClaudeHistoryTab.resumeInPlace`）。
    private func runInNewTerminal(_ code: ClaudeHistoryTab, command: String, directory: String) {
        Task {
            do {
                try await code.runInNewTerminal(command, directory: directory, store: store)
            } catch {
                actionError = CodeActionFailure(title: String(localized: "无法继续这个会话"),
                                                message: error.localizedDescription)
            }
        }
    }
}

/// 第一次用 Code 时的整页选择：配对过的 Mac 在前，已保存的主机在后（体验主机没有）。没有一台可选时说一句。
private struct CodeHostPicker: View {
    let hosts: [ServerProfile]
    let onOpenMac: (RemoteMacDirectory.Mac) -> Void
    let onOpenHost: (ServerProfile) -> Void
    @Environment(RemoteMacDirectory.self) private var remoteMacs: RemoteMacDirectory?
    @Environment(\.mAccent) private var accent

    var body: some View {
        let candidates = hosts.filter { !DemoHostProfile.isDemo($0) }
        let macs = remoteMacs?.pairedMacs ?? []
        MCardList {
            ForEach(macs) { mac in
                row(icon: "mac", title: mac.name, subtitle: String(localized: "本机")) { onOpenMac(mac) }
            }
            ForEach(candidates) { host in
                row(icon: "server", title: host.name, subtitle: host.displayEndpoint) { onOpenHost(host) }
            }
            if candidates.isEmpty && macs.isEmpty {
                Text("没有可连接的主机").font(M.sans(14)).foregroundStyle(M.text3)
                    .frame(maxWidth: .infinity).padding(.top, 40)
            }
        }
        // 中继在线查询只在有界面看着时才轮询（同新建终端的抽屉）。
        .task { await remoteMacs?.keepLiveStatusFresh() }
    }

    private func row(icon: String, title: String, subtitle: String, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack(spacing: 12) {
                MIcon(name: icon, size: 18, color: accent)
                    .frame(width: 38, height: 38)
                    .background(M.accentTint)
                    .clipShape(RoundedRectangle(cornerRadius: MRadius.md))
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).font(M.sans(15.5, weight: .semibold)).foregroundStyle(M.text)
                    Text(verbatim: subtitle).font(M.mono(12)).foregroundStyle(M.text3)
                }
                Spacer()
                MIcon(name: "clock", size: 14, color: M.text4, weight: .semibold)
            }
            .padding(14)
            .background(M.card)
            .clipShape(RoundedRectangle(cornerRadius: MRadius.card))
        }
        .buttonStyle(MPressStyle())
    }
}

/// Code 页下拉菜单里还没开着的设备：配对过的 Mac（不在线的也列，点了再等它），和已保存的主机（体验主机不列；主机多了
/// 按分组收进子菜单，同 Mac 终端窗口的「＋」）。
@MainActor
struct CodeDeviceChoices {
    let macs: [RemoteMacDirectory.Mac]
    let layout: TerminalNewTabMenuLayout
    private let hostsByID: [UUID: ServerProfile]

    var isEmpty: Bool { macs.isEmpty && hostsByID.isEmpty }

    init(hosts: [ServerProfile], directory: RemoteMacDirectory?, opened: [ClaudeHistoryTab]) {
        macs = (directory?.macs ?? []).filter { mac in
            guard let client = directory?.existingClient(macID: mac.id) else { return true }
            return !opened.contains { $0.remoteMac === client }
        }
        let openedHosts = Set(opened.filter { $0.remoteMac == nil }.map(\.host.persistentModelID))
        let rest = hosts.filter { !DemoHostProfile.isDemo($0) && !openedHosts.contains($0.persistentModelID) }.uniquedByID()
        layout = TerminalNewTabMenuLayout(hosts: rest.map(TerminalNewTabMenuLayout.Host.init), includesSFTPOnly: true)
        hostsByID = Dictionary(uniqueKeysWithValues: rest.map { ($0.id, $0) })
    }

    func host(_ id: UUID) -> ServerProfile? { hostsByID[id] }
}

extension CodeDeviceChoices {
    /// 已保存的主机，顺序同主机页。
    static func hosts(in context: ModelContext) -> [ServerProfile] {
        (try? context.fetch(FetchDescriptor<ServerProfile>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
    }

    /// 下拉菜单里的项，点开时才建（`MLazyMenu`）。
    func menuElements(openMac: @escaping (RemoteMacDirectory.Mac) -> Void,
                      openHost: @escaping (ServerProfile) -> Void) -> [UIMenuElement] {
        func hostActions(_ ids: [UUID]) -> [UIMenuElement] {
            ids.compactMap { id in
                host(id).map { host in
                    UIAction(title: host.name, image: UIImage(systemName: MGlyph.symbol("server"))) { _ in openHost(host) }
                }
            }
        }
        var sections: [UIMenuElement] = []
        if !macs.isEmpty {
            sections.append(UIMenu(title: String(localized: "我的 Mac"), options: .displayInline, children: macs.map { mac in
                UIAction(title: mac.name, image: UIImage(systemName: MGlyph.symbol("mac"))) { _ in openMac(mac) }
            }))
        }
        if !layout.topLevel.isEmpty || !layout.groups.isEmpty {
            let groups = layout.groups.map { group in
                UIMenu(title: group.name ?? String(localized: "未分组"), image: UIImage(systemName: "folder"),
                       children: hostActions(group.hostIDs))
            }
            sections.append(UIMenu(title: String(localized: "主机"), options: .displayInline,
                                   children: hostActions(layout.topLevel) + groups))
        }
        return sections
    }
}

/// Code 的列表与详情在窄屏上只露详情（看着一份记录、一个跑着的会话、一个控制台）：Code 页据此收起导航栏和底部标签栏。
/// 由 `ClaudeHistoryBrowser` 报。宽屏并排、宽屏上收起列表都不算（底部标签栏不挡什么）。
struct CodeDetailCoversList: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}
