import SwiftUI

/// 首页的「我的 Mac」：配对过的 Mac，在线的点进 `RemoteMacSheet`；下面「附近的 Mac」列局域网里还没配对、
/// 登记在同一个 iCloud 账户里的，点了同样进 `RemoteMacSheet`，先在 Mac 上输入这里显示的 6 位码。
/// 别的 Mac 从「配对 Mac」进向导（`RemotePairingWizard`）：附近的 Mac、扫描二维码、粘贴链接。
struct RemoteMacSection: View {
    /// 筛到别的设备时为 false：不列出来，但仍挂着——配对向导、刚配上的 Mac 自动打开、在线状态的刷新都在这里。
    var isShown = true
    /// 可选：样式画廊、探针等直接渲染首页的地方不注入它，那时整块不显示。
    @Environment(RemoteMacDirectory.self) private var injected: RemoteMacDirectory?
    @Environment(MobileStore.self) private var store: MobileStore?
    @State private var selected: RemoteMacDirectory.Mac?
    /// 配对向导开着。
    @State private var pairing = false
    /// 向导收完之后要做的事：打开刚配上的那台 Mac 的面板。两个 sheet 不能同时换，在向导的 `onDismiss` 里执行。
    @State private var afterWizard = MAfterDismiss()
    /// 「我的设备」（设备组）与不指定 Mac 的网络诊断，从组头菜单打开。
    @State private var showingDevices = false
    @State private var showingDiagnostics = false
    /// Mac 面板收完之后要盖的全屏页（远程桌面、文件、接管终端）：在面板的 `onDismiss` 里执行，不按固定延时。
    @State private var afterMacSheet = MAfterDismiss()
    @State private var diagnosing: RemoteMacDirectory.Mac?
    @State private var editingAddress: RemoteMacDirectory.Mac?
    /// 点了一台不在线的 Mac：说明原因的那一页。它收完之后要弹的下一页（面板、诊断、地址）记在 `afterOffline`。
    @State private var offline: RemoteMacDirectory.Mac?
    @State private var afterOffline = MAfterDismiss()
    /// 工作区盖上过：它滑走之后晚一点再接着问中继（见 `group` 里的 `.task(id:)`）。
    @State private var returningFromWorkspace = false
    @Environment(\.mAccent) private var accent

    var body: some View {
        if let directory = injected {
            group(directory)
        }
    }

    private func group(_ directory: RemoteMacDirectory) -> some View {
        VStack(spacing: 0) {
            if isShown {
                MCardList(alignment: .leading, lazy: false) {
                    header(String(localized: "我的 Mac"), menu: true)
                    if directory.macs.isEmpty {
                        // 还没有 Mac：一张卡片，主按钮进配对向导。有了 Mac 之后入口收到组头右侧。
                        pairingCard
                    } else {
                        MCardGrid(minColumnWidth: HomeScreen.minColumnWidth, lazy: false, joinsSingleColumn: true) {
                            ForEach(directory.macs) { mac in
                                macCard(mac, last: mac.id == directory.macs.last?.id)
                            }
                        }
                    }
                    if directory.isActivated, !directory.nearbyMacs.isEmpty {
                        header(String(localized: "附近的 Mac"))
                        MCardGrid(minColumnWidth: HomeScreen.minColumnWidth, lazy: false, joinsSingleColumn: true) {
                            ForEach(directory.nearbyMacs) { mac in
                                nearbyCard(mac, last: mac.id == directory.nearbyMacs.last?.id)
                            }
                        }
                    }
                }
            }
        }
        // 可见期间按间隔问中继谁在线；切到别的标签页、进终端就不再问（省电，见 `keepLiveStatusFresh`）。
        // 工作区盖着首页时首页并没有消失（收不到 onDisappear），要按 `showWorkspace` 停；从工作区回来时等滑出
        // 停稳、键盘也落下之后再问：开问那一下要在主线程读钥匙串（信任列表），别和滑出、收键盘撞在同一帧。
        .task(id: store?.showWorkspace ?? false) {
            if store?.showWorkspace == true {
                returningFromWorkspace = true
                return
            }
            if returningFromWorkspace {
                try? await Task.sleep(for: WorkspaceLayer.slideSettle + .seconds(1))
                guard !Task.isCancelled else { return }
                returningFromWorkspace = false
            }
            await directory.keepLiveStatusFresh()
        }
        .onAppear {
            if directory.isActivated { directory.startBrowsing() }
            openPendingIfOnline(directory)
            #if DEBUG
            // 调试：启动参数 `-RemoteDebugOpenDesktop YES`（配合 `-RemoteDebugEndpoint`）直接打开第一台 Mac 的屏幕，
            // 模拟器联调远程桌面时不用手点。
            if UserDefaults.standard.bool(forKey: DefaultsKey.remoteDebugOpenDesktop), let mac = directory.macs.first,
               let store, store.remoteDesktop == nil {
                store.remoteDesktop = MRemoteDesktopRequest(client: directory.client(for: mac))
            }
            #endif
        }
        .sheet(item: $selected, onDismiss: {
            directory.refreshPaired()
            let action = afterMacSheet.take()
            action?()
        }) { mac in
            RemoteMacSheet(client: directory.client(for: mac),
                           afterDismiss: { afterMacSheet.schedule($0) },
                           onForget: {
                               let client = directory.client(for: mac)
                               if store?.recentDesktop?.client === client { store?.recentDesktop = nil }
                               directory.forget(mac)
                           })
        }
        .sheet(item: $editingAddress) { mac in
            RemoteAddressEditor(mac: mac, directory: directory)
        }
        .sheet(item: $offline, onDismiss: {
            let action = afterOffline.take()
            action?()
        }) { mac in
            RemoteMacOfflineSheet(macID: mac.id, directory: directory,
                                  onOnline: { online in afterOffline.schedule { selected = online } },
                                  onDiagnose: { target in afterOffline.schedule { diagnosing = target } },
                                  onEditAddress: { target in afterOffline.schedule { editingAddress = target } })
        }
        .sheet(item: $diagnosing) { mac in
            NavigationStack {
                RemoteNetworkDiagnosticsScreen(preferredMacID: mac.id)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { diagnosing = nil }
                        }
                    }
            }
        }
        .sheet(isPresented: $showingDevices) {
            NavigationStack {
                RemoteMyDevicesScreen()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("完成") { showingDevices = false } }
                    }
            }
        }
        .sheet(isPresented: $showingDiagnostics) {
            NavigationStack {
                RemoteNetworkDiagnosticsScreen()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { showingDiagnostics = false } }
                    }
            }
        }
        .sheet(isPresented: $pairing, onDismiss: {
            directory.refreshPaired()
            let action = afterWizard.take()
            action?()
        }) {
            // 向导里配好之后点「打开这台 Mac」：等向导收完再弹它的面板（两个 sheet 不能同时换）。
            RemotePairingWizard(directory: directory) { mac in
                afterWizard.schedule { selected = mac }
            }
        }
        .onChange(of: directory.macs) { _, _ in openPendingIfOnline(directory) }
        .onChange(of: store?.requestMacPairing ?? false, initial: true) { _, requested in
            guard requested else { return }
            store?.requestMacPairing = false
            pairing = true
        }
        .onChange(of: directory.pendingOpenMacID) { _, _ in openPendingIfOnline(directory) }
    }

    /// 刚凭邀请（扫码或链接）配上的 Mac：一上线（局域网或中继）就自动打开，用掉邀请完成配对。
    private func openPendingIfOnline(_ directory: RemoteMacDirectory) {
        guard let id = directory.pendingOpenMacID, selected == nil,
              let mac = directory.macs.first(where: { $0.id == id }), mac.isOnline else { return }
        directory.pendingOpenMacID = nil
        selected = mac
    }

    /// 还没有配对过 Mac 时「我的 Mac」里的那张卡片。
    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("远程控制 Mac").font(M.sans(17, weight: .bold)).foregroundStyle(M.text)
            Text("终端、屏幕与文件").font(M.sans(13)).foregroundStyle(M.text3)
            MBtn(title: String(localized: "配对 Mac"), kind: .primary, full: true, height: 44) { pairing = true }
                .padding(.top, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(M.card)
        .clipShape(RoundedRectangle(cornerRadius: MRadius.card))
    }

    private func header(_ title: String, menu: Bool = false) -> some View {
        HStack(alignment: .lastTextBaseline) {
            MSectionLabel(title)
            // 菜单比标题高，收回上下多出来的，组头和别的组一样高。
            if menu { moreMenu.padding(.vertical, -8) }
        }
    }

    /// 组头右侧的菜单：配对 Mac（进向导）、我的设备（设备组）、网络诊断。后两样以前在「设置 › 远程控制」里，
    /// 现在跟着「我的 Mac」走。
    private var moreMenu: some View {
        MMenu {
            Button { pairing = true } label: { Label("配对 Mac", systemImage: "plus") }
            Button { showingDevices = true } label: { Label("我的设备", systemImage: "iphone") }
            Button { showingDiagnostics = true } label: { Label("网络诊断", systemImage: "stethoscope") }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 17))
                .foregroundStyle(accent)
                .frame(minWidth: 32, minHeight: 28)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("更多"))
    }

    private func macCard(_ mac: RemoteMacDirectory.Mac, last: Bool) -> some View {
        Button { if mac.canConnect { selected = mac } else { offline = mac } } label: {
            MacCardContent(name: mac.name, caption: mac.reachabilityLabel(.status), dimmed: !mac.canConnect,
                           online: mac.isOnline)
                .mDeviceChrome(last: last)
        }
        .buttonStyle(MPressStyle())
        .accessibilityElement(children: .combine)
        .mContextMenu(preview: RoundedRectangle(cornerRadius: MRadius.card)) {
            if mac.source == .paired {
                Button { editingAddress = mac } label: { Label("自定义直连地址", systemImage: "network") }
            }
            if mac.isOnRelay {
                Button { diagnosing = mac } label: { Label("网络诊断", systemImage: "stethoscope") }
            }
        }
    }

    private func nearbyCard(_ mac: RemoteMacDirectory.Mac, last: Bool) -> some View {
        Button { selected = mac } label: {
            MacCardContent(name: mac.name, caption: mac.reachabilityLabel(.status), action: String(localized: "配对"))
                .mDeviceChrome(last: last)
        }
        .buttonStyle(MPressStyle())
        .accessibilityElement(children: .combine)
    }
}

/// 一台 Mac 的卡片内容：图标（角标 = 在不在线）、名字、走哪条路。
private struct MacCardContent: View {
    let name: String
    let caption: String
    var dimmed = false
    /// nil = 不画角标（还没配对的）。
    var online: Bool?
    /// 尾部箭头前面的一个词（「配对」）。
    var action: String?

    @Environment(\.mAccent) private var accent
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let tint = dimmed ? M.text3 : accent
        let large = dynamicTypeSize.isAccessibilitySize
        HStack(spacing: 10) {
            MIcon(name: "mac", size: 18, color: tint)
                .frame(width: 38, height: 38)
                .background(tint.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: MRadius.md))
                .overlay(alignment: .bottomTrailing) {
                    if let online {
                        // 同 Provider 目标的角标：外面一圈卡面色和图标的底分开。
                        MDot(color: online ? M.success : M.text4, size: 10)
                            .padding(2)
                            .background(M.card, in: Circle())
                            .offset(x: 4, y: 4)
                    }
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name)
                    .font(M.sans(16, weight: .semibold))
                    .foregroundStyle(dimmed ? M.text3 : M.text)
                    .lineLimit(large ? 3 : 1)
                Text(verbatim: caption)
                    .font(M.sans(12.5)).foregroundStyle(M.text3)
                    .lineLimit(large ? 2 : 1)
            }
            Spacer(minLength: 4)
            if let action { Text(verbatim: action).font(M.sans(13.5)).foregroundStyle(M.text3) }
            MIcon(name: "chev", size: 14, color: M.text4, weight: .semibold)
        }
    }
}

/// 一台 Mac：首次连接走配对（这里显示 6 位码，在 Mac 上输入），之后列出 Mac 上的终端。
struct RemoteMacSheet: View {
    let client: RemoteMacClient
    /// 记下面板收完之后要做的事（盖远程桌面 / 文件 / 接管的全屏页）。由呈现它的一方在 sheet 的 `onDismiss` 里执行：
    /// 按固定延时的话主线程一忙，全屏页会在面板还没收完时弹出、被系统丢掉。
    let afterDismiss: (@escaping () -> Void) -> Void
    /// 「忘记这台 Mac」：由目录做（拉黑、丢掉客户端）。没给时只让客户端自己撤销信任。
    var onForget: (() -> Void)? = nil
    @Environment(MobileStore.self) private var store
    @Environment(MobileWorkspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var openingShell = false
    @State private var shellError: String?
    @State private var workspaceChoices: RemoteLocalWorkspaces?
    @State private var pendingClose: RemoteSessionInfo?
    /// 进了「窗口模式」那一页（列 Mac 上的窗口，点一个直接只看它）。
    @State private var choosingWindow = false

    var body: some View {
        NavigationStack {
            content
            .background(M.canvas)
            .navigationDestination(isPresented: $choosingWindow) {
                MacWindowListPage(client: client) { openDesktop(window: $0) }
            }
            .navigationTitle(client.macName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(M.canvas)
        .task { await client.connectInteractively() }
        .alert("无法新建终端", item: $shellError) { _ in
            Button("好", role: .cancel) { shellError = nil }
        } message: { error in
            Text(error)
        }
        .alert("关闭「\(pendingClose?.displayTitle ?? "")」？", item: $pendingClose) { session in
            Button("关闭", role: .destructive) { client.closeSessionOnMac(session.id) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("终端将在「\(client.macName)」上关闭，其中运行的程序随之结束。")
        }
    }

    /// 正在连（含失败后自动重试中）。
    private var connectingRow: some View {
        scrolling {
            statusRow(icon: "refresh", text: client.connectProgress?.title ?? "", detail: client.connectProgress?.detail)
        }
    }

    @ViewBuilder private var content: some View {
        switch client.state {
        case .idle, .connecting:
            connectingRow
        case .failed where client.isAutoRetrying:
            connectingRow
        case .awaitingApproval(let code):
            scrolling { pairing(code) }
        case .failed(let message):
            scrolling {
                MInsetGroup(footer: client.failureContext) {
                    MInsetRow(icon: "warn", iconColor: M.danger, label: String(localized: "连接失败"), sub: message, last: false)
                    MInsetRow(icon: "refresh", label: String(localized: "重试"), chevron: true, last: true) {
                        Task { await client.connectInteractively() }
                    }
                }
            }
        case .connected:
            sessions
        }
    }

    /// 这条连接走哪条路、延迟多少。中继上卡顿时用户一眼能看出原因。
    @ViewBuilder private var pathBadge: some View {
        if let path = client.path {
            VStack(spacing: 2) {
                HStack(spacing: 6) {
                    Text(path.label)
                    if let millis = client.roundTripMillis { Text("\(millis) ms") }
                }
                // 填了自定义地址却走了别的路：说一声，不然用户以为直连生效了。
                if let note = client.routeNote {
                    Text(verbatim: note).foregroundStyle(M.warning).multilineTextAlignment(.center)
                }
            }
            .font(M.sans(12))
            .foregroundStyle(M.text3)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
        }
    }

    private func scrolling(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) { content() }
                .padding(.vertical, 16)
        }
    }

    private func statusRow(icon: String, text: String, detail: String? = nil) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                ProgressView()
                Text(text).font(M.sans(14)).foregroundStyle(M.text2)
            }
            if let detail {
                Text(detail).font(M.sans(12)).foregroundStyle(M.text3)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private func pairing(_ code: String) -> some View {
        VStack(spacing: 14) {
            Text(RemotePairingCopy.controllerTitle(client.macName)).font(M.sans(18, weight: .bold)).foregroundStyle(M.text)
                .multilineTextAlignment(.center)
            Text(RemotePairingCode.grouped(code))
                .font(.system(size: 40, weight: .semibold, design: .monospaced))
                .foregroundStyle(M.text)
            Text(RemotePairingCopy.controllerDetail)
                .font(M.sans(13)).foregroundStyle(M.text3)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            ProgressView().padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    // List 而不是 MInsetGroup：swipeActions 只在 List 里生效。
    private var sessions: some View {
        List {
            // 版本过旧时行里写「需要更新 Mac 上的 uTerm」。走哪条路、延迟多少放在第一组的组头上面，跟着列表一起滚、不钉在顶上：
            // 单独占一行的话，列表顶上的留白加一整行再加组间距，空出一大块（2026-11-29 用户反馈）。
            section(String(localized: "这台 Mac"), badge: true) {
                if client.supportsLocalShell {
                    MInsetRow(icon: "term", label: openingShell ? String(localized: "正在打开…") : String(localized: "新建终端"),
                              sub: String(localized: "Mac 本机的 shell"), chevron: !openingShell, last: true) {
                        guard !openingShell else { return }
                        Task { await chooseWorkspace() }
                    }
                    .macWorkspaceDialog($workspaceChoices) { directory in
                        Task { await openLocalShell(directory: directory) }
                    }
                } else {
                    MInsetRow(icon: "term", iconColor: M.text3, label: String(localized: "新建终端"), sub: String(localized: "需要更新 Mac 上的 uTerm"), last: true)
                }
            }
            section(String(localized: "屏幕", comment: "Mac 面板分组：远程桌面")) {
                if client.supportsDesktop {
                    // 分隔线交给 List（`last: true` 关掉行自带的）。
                    MInsetRow(icon: "display", label: String(localized: "查看并控制屏幕"),
                              chevron: true, last: true) {
                        openDesktop()
                    }
                    if client.supportsDesktopWindows {
                        MInsetRow(icon: "window", label: String(localized: "窗口模式"), sub: String(localized: "只看一个窗口"),
                                  chevron: true, last: true) {
                            choosingWindow = true
                        }
                    }
                } else {
                    MInsetRow(icon: "display", iconColor: M.text3, label: String(localized: "查看并控制屏幕"), sub: String(localized: "需要更新 Mac 上的 uTerm"), last: true)
                }
            }
            section(String(localized: "文件", comment: "Mac 面板分组：浏览文件")) {
                if client.supportsFiles {
                    MInsetRow(icon: "folder", label: String(localized: "浏览文件"), chevron: true, last: true) {
                        openFiles()
                    }
                } else {
                    MInsetRow(icon: "folder", iconColor: M.text3, label: String(localized: "浏览文件"), sub: String(localized: "需要更新 Mac 上的 uTerm"), last: true)
                }
            }
            section(String(localized: "Mac 上的终端")) {
                if client.sessions.isEmpty {
                    MInsetRow(icon: "term", label: String(localized: "Mac 上没有已连接的终端"), last: true)
                } else {
                    // Mac 的 Code 每台主机收成一行（里面的会话接管后在手机的 Code 页上那台主机里），排在它在 Mac 上的位置。
                    let rows = RemoteMacSessionRow.rows(sessions: client.sessions, codeTabs: client.codeTabs)
                    ForEach(rows) { row in
                        // 分隔线交给 List（`last: true` 关掉行自带的），滑动时才会跟着行走。
                        switch row {
                        case .session(let session):
                            MInsetRow(icon: "term", label: session.displayTitle, sub: subtitle(session),
                                      chevron: true, last: true) {
                                takeOver(focus: session.id)
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: false) { closeAction(session) }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) { closeAction(session) }
                        case .codeTab(let info, let sessions):
                            // 接管并切到 Code 页看这台主机。一个会话都没有时接管落在别的终端上；整台 Mac 一个终端都没有就不能点。
                            let focus = row.focus ?? client.sessions.first?.id
                            MInsetRow(icon: "code", label: "Code", sub: codeSubtitle(info, sessions: sessions),
                                      chevron: focus != nil, last: true,
                                      onTap: focus.map { focus in { takeOver(focus: focus, revealingCode: info.serverID) } })
                        }
                    }
                }
                if workspace.followedClients.contains(where: { $0 === client }) {
                    // 工作区里的标签与 Code 页上一起关掉的主机分开数（`endTakeover`）。
                    MInsetRow(icon: "x", label: String(localized: "断开全部终端"),
                              sub: Self.disconnectAllSubtitle(
                                  tabs: workspace.remoteWorkspaceTabIDs(of: client).count,
                                  codes: workspace.codesClosedByEndingTakeover(of: client).count),
                              last: true) {
                        endTakeover()
                    }
                }
            }
            section(nil) {
                MInsetRow(icon: "x", label: String(localized: "忘记这台 Mac"), danger: true, last: true) {
                    endTakeover()
                    if let onForget { onForget() } else { client.forget() }
                    dismiss()
                }
            }
        }
        .scrollContentBackground(.hidden)
        .animation(.default, value: client.sessions.map(\.id))
    }

    /// `badge`：组头上面先放一行走哪条路、延迟多少（`pathBadge`，只放在第一组）。
    private func section(_ header: String?, badge: Bool = false, @ViewBuilder rows: () -> some View) -> some View {
        Section {
            rows()
                .listRowInsets(EdgeInsets())
                .listRowBackground(M.card)
        } header: {
            VStack(alignment: .leading, spacing: 8) {
                if badge { pathBadge.textCase(nil) }
                if let header { Text(header) }
            }
        }
    }

    /// 「断开全部终端」下面那一行：手机上会关掉什么。`tabs` 是工作区里这台 Mac 的标签，`codes` 是 Code 页上一起关掉的主机
    /// （这台 Mac 本机的、镜像开出来的）。
    static func disconnectAllSubtitle(tabs: Int, codes: Int) -> String {
        switch (tabs, codes) {
        case (0, 0): String(localized: "不再自动接入这台 Mac 新开的终端")
        case (_, 0): String(localized: "关闭手机上的 \(tabs) 个标签页，Mac 上的终端继续运行")
        case (0, _): String(localized: "关闭 Code 页上的 \(codes) 台主机，Mac 上的终端继续运行")
        default: String(localized: "关闭手机上的 \(tabs) 个标签页和 Code 页上的 \(codes) 台主机，Mac 上的终端继续运行")
        }
    }

    /// 老 Mac 不认 `closeSession`（收到会断开整条连接），那时不给这个动作。
    /// 不用 role: .destructive：那会在确认之前就把行乐观地划走。
    @ViewBuilder private func closeAction(_ session: RemoteSessionInfo) -> some View {
        if client.supportsCloseSession {
            Button { pendingClose = session } label: { Image(systemName: "trash") }
                .tint(M.danger)
                .accessibilityLabel("删除")
        }
    }

    private func subtitle(_ session: RemoteSessionInfo) -> String {
        var parts = [session.serverName]
        if let controller = session.controlledBy { parts.append(String(localized: "\(controller) 正在接管")) }
        return parts.joined(separator: " · ")
    }

    /// Code 那一行：哪台主机、谁在接管（里面任一个被接管就写）。
    /// 不写「几个会话正在运行」：Mac 只报程序退出没有（`endedAt`），停在输入框里的也算在跑，数出来比真在干活的多得多。
    private func codeSubtitle(_ info: RemoteCodeTabInfo, sessions: [RemoteSessionInfo]) -> String {
        var parts = [info.serverName]
        if let controller = sessions.lazy.compactMap(\.controlledBy).first {
            parts.append(String(localized: "\(controller) 正在接管"))
        }
        return parts.joined(separator: " · ")
    }

    /// `window`：直接只看这个窗口（不先开整个屏幕）。窗口要按画布的大小调，得等全屏页排好版才知道，所以不提前开流。
    private func openDesktop(window: UInt32? = nil) {
        let tapped = ContinuousClock.now
        let session = window == nil ? Self.startDesktopEarly(client: client, tappedAt: tapped) : nil
        let client = self.client
        let store = self.store
        // 同终端：等面板收起再盖全屏，避免两个转场叠在一起。知道要多大时流已经在开了（`startDesktopEarly`）。
        afterDismiss {
            store.openRemoteDesktop(MRemoteDesktopRequest(client: client, tappedAt: tapped, session: session, windowID: window))
        }
        dismiss()
    }

    /// 这块屏幕开过屏、记得要多大：点按钮就开流，不等面板收起、全屏页排版（见 `RemoteDesktopRequestSizeMemory`）。
    private static func startDesktopEarly(client: RemoteMacClient, tappedAt: ContinuousClock.Instant)
        -> RemoteDesktopSession? {
        let scenes = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
        guard let window = scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow
                ?? scenes.compactMap(\.keyWindow).first else { return nil }
        let scale = window.screen.scale
        guard let size = RemoteDesktopRequestSizeMemory.load(screen: window.bounds.size, scale: scale) else { return nil }
        let maxFPS = max(window.screen.maximumFramesPerSecond, scenes.map(\.screen.maximumFramesPerSecond).max() ?? 60)
        let session = RemoteDesktopSession(client: client, maxWidth: size.width, maxHeight: size.height,
                                           pointScale: RemoteDesktopRequestSize.pointScale(displayScale: scale),
                                           maxFrameRate: maxFPS, cursorImages: true)
        session.openRequestedAt = tappedAt
        Task { await session.start() }
        return session
    }

    private func openFiles() {
        let client = self.client
        let store = self.store
        afterDismiss { store.openRemoteFiles(client) }
        dismiss()
    }

    private func endTakeover() {
        store.teardownTabIDs = workspace.endTakeover(of: client)
    }

    /// `revealingCode`：点的是 Code 那一行，接管完切到 Code 页看 Mac 上这台主机（`RemoteCodeTabInfo.serverID`）。
    private func takeOver(focus: UUID, revealingCode server: UUID? = nil) {
        let client = self.client
        let store = self.store
        // 等面板收起再开，避免工作区展开与收起动画叠在一起。
        afterDismiss { store.takeOver(client, focus: focus, revealingCode: server) }
        dismiss()
    }

    /// Mac 有最近的工作区就先问开在哪，没有就直接开。
    private func chooseWorkspace() async {
        openingShell = true
        let plan = await client.newShellPlan()
        openingShell = false
        switch plan {
        case .ask(let workspaces): workspaceChoices = workspaces
        case .openDirectly: await openLocalShell(directory: nil)
        }
    }

    private func openLocalShell(directory: String?) async {
        openingShell = true
        defer { openingShell = false }
        do {
            let sessionID = try await client.openLocalShell(directory: directory)
            takeOver(focus: sessionID)
        } catch {
            shellError = error.localizedDescription
        }
    }
}

extension RemoteMacClient {
    /// 远控标签的 `ServerProfile`（标题）：**不入库**的临时对象，只描述 Mac 上那个终端。
    /// 传输不读它的连接参数，所以不要求这台服务器已同步到手机；Mac 本机 shell 没有服务器，用这台 Mac 代表。
    /// 「最近连接」这类记账已按 `modelContext == nil` 跳过。
    /// 文件标签挂的临时主机：只用来显示名字，不入库。
    var filesTabHost: ServerProfile {
        let host = ServerProfile()
        host.id = RemoteConstants.localShellServerID
        host.name = macName
        host.host = String(localized: "本机")
        return host
    }

    func tabHost(for sessionID: UUID) -> ServerProfile {
        let host = ServerProfile()
        if let session = sessions.first(where: { $0.id == sessionID }),
           session.serverID != RemoteConstants.localShellServerID {
            host.id = session.serverID
            host.name = session.title
            host.host = session.serverName
        } else {
            host.id = RemoteConstants.localShellServerID
            host.name = macName
            host.host = String(localized: "本机")
        }
        return host
    }
}

/// 新建终端抽屉里的「这台 Mac 的本机终端」：每台配对过的 Mac 一行，点一下在 Mac 上开一个新的登录 shell。
/// Mac 面板里的「窗口模式」页：进来时向 Mac 要一次窗口列表（下拉再要一次），点一行直接只看那个窗口。
struct MacWindowListPage: View {
    let client: RemoteMacClient
    let onOpen: (UInt32) -> Void

    @State private var windows: [RemoteDesktopWindowSummary] = []
    @State private var note: String?
    @State private var loading = true
    @State private var query = ""
    @State private var icons = RemoteDesktopWindowIcons()

    var body: some View {
        List {
            Section {
                NavigationLink {
                    RemoteWindowOptionsPage(supportsFront: client.supportsDesktopWindowFront,
                                            supportsInput: client.supportsDesktopWindowInput)
                } label: {
                    Text("窗口选项").foregroundStyle(M.text)
                }
                if client.supportsDesktopApps {
                    NavigationLink {
                        RemoteAppLauncherPage(client: client, onOpen: onOpen)
                    } label: {
                        Text("打开 App").foregroundStyle(M.text)
                    }
                }
            }
            .listRowBackground(M.card)
            RemoteWindowGroupSections(windows: windows, query: query, selectedID: nil,
                                      loading: loading, note: note, icons: icons, onPick: onOpen)
        }
        .remoteWindowSearch($query, enabled: RemoteDesktopWindowGrouping.needsSearch(windows))
        .scrollContentBackground(.hidden)
        .background(M.canvas)
        .navigationTitle("窗口模式")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let list = try await client.desktopWindows()
            windows = list.windows
            note = list.message
            icons = RemoteDesktopWindowIcons(list)
        } catch {
            note = error.localizedDescription
        }
    }
}

struct MacTerminalRows: View {
    let directory: RemoteMacDirectory
    var minColumnWidth: CGFloat = M.cardMinColumnWidth
    let onOpen: (RemoteMacClient, UUID) -> Void

    @Environment(\.mAccent) private var accent
    @State private var openingMac: String?
    @State private var shellError: String?
    @State private var choosingMac: String?
    @State private var workspaceChoices: RemoteLocalWorkspaces?

    var body: some View {
        let macs = directory.pairedMacs
        // 提示、任务挂在一个容器上：直接挂在 `ForEach` 上是每行一份，两台以上 Mac 时几个 alert 共用一个绑定
        //（重复弹或弹不出）。一行都没有时不出容器（外层列表不多一道间距），同改前：抽屉打开那一刻读
        // `pairedMacs` 会补问一次中继。
        if !macs.isEmpty {
            // 和下面主机卡片同一套网格（宽屏两列起、窄屏一列）。Mac 只有几台，不用懒加载。
            MCardGrid(minColumnWidth: minColumnWidth, lazy: false) {
                ForEach(macs) { mac in
                    row(mac)
                }
            }
            .onAppear {
                if directory.isActivated { directory.startBrowsing() }
            }
            // 可见期间让在线状态保持新鲜（Mac 下线了能及时从抽屉里消失）。
            .task { await directory.keepLiveStatusFresh() }
            .alert("无法新建终端", item: $shellError) { _ in
                Button("好", role: .cancel) { shellError = nil }
            } message: { error in
                Text(error)
            }
        }
    }

    private func row(_ mac: RemoteMacDirectory.Mac) -> some View {
        Button { chooseWorkspace(mac) } label: {
            HStack(spacing: 12) {
                MIcon(name: "mac", size: 18, color: accent)
                    .frame(width: 38, height: 38)
                    .background(M.accentTint)
                    .clipShape(RoundedRectangle(cornerRadius: MRadius.md))
                VStack(alignment: .leading, spacing: 2) {
                    Text(mac.name).font(M.sans(15.5, weight: .semibold)).foregroundStyle(M.text)
                    Text(openingMac == mac.id ? "正在打开…" : "Mac 本机的 shell")
                        .font(M.sans(12)).foregroundStyle(M.text3)
                }
                Spacer()
                if openingMac == mac.id {
                    ProgressView()
                } else {
                    MIcon(name: "run", size: 14, color: accent, weight: .semibold)
                }
            }
            .padding(14)
            .background(M.card)
            .clipShape(RoundedRectangle(cornerRadius: MRadius.card))
        }
        .buttonStyle(MPressStyle())
        .disabled(openingMac != nil)
        .macWorkspaceDialog($workspaceChoices.only { _ in choosingMac == mac.id }) { directory in
            open(mac, directory: directory)
        }
    }

    /// Mac 有最近的工作区就先问开在哪，没有就直接开。要先连上 Mac 才知道，所以这段时间也显示「正在打开…」。
    private func chooseWorkspace(_ mac: RemoteMacDirectory.Mac) {
        openingMac = mac.id
        Task {
            let plan = await directory.client(for: mac).newShellPlan()
            openingMac = nil
            switch plan {
            case .ask(let workspaces):
                choosingMac = mac.id
                workspaceChoices = workspaces
            case .openDirectly:
                open(mac, directory: nil)
            }
        }
    }

    private func open(_ mac: RemoteMacDirectory.Mac, directory shellDirectory: String?) {
        let client = directory.client(for: mac)
        openingMac = mac.id
        Task {
            defer { openingMac = nil }
            do {
                onOpen(client, try await client.openLocalShell(directory: shellDirectory))
            } catch {
                shellError = error.localizedDescription
            }
        }
    }
}
