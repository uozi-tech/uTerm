import UDesignKit
import SwiftUI
import SwiftData

/// 会话工作区：终端与文件浏览同在一条标签条里（多态标签），可拆成两格并排分屏。
/// 由根视图常驻挂载、全屏盖住标签栏（`store.showWorkspace` 控制展开 / 收起）；
/// 「返回」只是收起回到主机列表，会话不断，主机页的「会话 N」再展开。
///
/// 连接流程不变：主机列表 / 命令面板 / 「+」都走 `store.requestConnect`，连接中页盖在上面，
/// 这里消费 `store.openTarget` 建会话、开标签，并把控制器回填给连接中页观察。
struct WorkspaceScreen: View {
    @Environment(\.mChrome) private var chrome
    @Environment(MobileStore.self) private var store
    @Environment(HostKeyChallengeRelay.self) private var relay
    @Environment(MobileWorkspace.self) private var workspace
    @Environment(RemoteMacDirectory.self) private var remoteMacs: RemoteMacDirectory?
    @Environment(\.modelContext) private var context
    @Environment(\.mAccent) private var accent
    @Environment(\.layoutDirection) private var layoutDirection
    @Query(sort: [SortDescriptor(\ServerProfile.sortOrder)]) private var hosts: [ServerProfile]

    /// 新建会话抽屉要开的类型（「+」菜单选的）。
    @State private var newKind: MConnectKind?
    @State private var dragging = false
    /// 正被拖着的标签与它此刻会怎样（标签条里让位、分屏高亮）。投放端直接读它，不去异步解包载荷。
    @State private var tabDrag = WorkspaceTabDragTracker()
    /// 标签条与标签的位置，拖动判定用。
    @State private var stripFrames = WorkspaceStripFrames()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 新建抽屉里已选了主机、连接中页还没盖上来的那一小段（抽屉收完才发起连接）。
    /// 期间 UIKit 会把抽屉弹出前的第一响应者（旧标签的终端）恢复回来，必须算作「没人拥有键盘」。
    @State private var awaitingConnect = false
    /// 新建抽屉收完之后要发起的连接：在抽屉的 `onDismiss` 里执行，不按固定延时（主线程忙时连接中页会被系统丢掉）。
    @State private var afterNewTabSheet = MAfterDismiss()
    /// 关标签前的确认流程（弹窗挂在对应标签上，见 `WorkspaceTabChip`）。
    @State private var closeFlow = MTabCloseFlow()
    /// 正在 stat、还没开预览标签的主机（`showPreview`）。
    @State private var previewsBeingChecked: Set<PersistentIdentifier> = []
    /// 「+」菜单选了「Code」：先选主机。
    @State private var pickingHistoryHost = false
    /// 「继续这个会话」没开成（那台 Mac 不能新建终端等）。
    @State private var resumeError: CodeActionFailure?

    private var visible: Bool { store.showWorkspace }

    /// 侧列按钮移进状态栏那一列，并把中线挪到状态栏内容的中线上。
    private func sideControlsOffset(_ column: (edge: HorizontalEdge, width: CGFloat, statusBottom: CGFloat)) -> CGFloat {
        let center = chrome.statusColumnControlCenter ?? column.width / 2
        // 列中线 → 状态栏中线：往屏幕里挪。
        let inward = center - column.width / 2
        return column.edge == .leading ? -column.width + inward : column.width - inward
    }

    /// 额度那一块在整块（已按 `sideControlsOffset` 对齐时间）之上还要挪多少，落到 `sideLimitsCenter`。
    private func sideColumnCentering(_ column: (edge: HorizontalEdge, width: CGFloat, statusBottom: CGFloat)) -> CGFloat {
        let controls = chrome.statusColumnControlCenter ?? column.width / 2
        let limits = chrome.sideLimitsCenter ?? column.width / 2
        // 两个中心都从那一侧的屏幕边量；offset 的正方向是往右。
        return column.edge == .leading ? limits - controls : controls - limits
    }

    var body: some View {
        ZStack {
            // 只在连接请求刚到、标签还没开出来的一瞬为空（连接中页正盖着），什么也不画。
            if !(workspace.isEmpty && !workspace.isSplit) { panesView }
        }
        // 状态栏在侧边一列时（Duo 横握）额度放进那一列，Code 标签页的列表底部不再列。
        .environment(\.agentHistoryHidesAccountLimits, chrome.sideColumn != nil)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Duo 展开竖屏：状态栏只占顶行右端，整条顶行却都是安全区——工作区伸进顶行，
        // 贴顶的标签条与状态栏同一行（标签条自己让出状态栏，见 mAvoidsStatusBar）。
        .ignoresSafeArea(.container, edges: chrome.statusRowHeight != nil ? .top : [])
        // Duo 折叠 / 展开横屏：状态栏在侧边一列的顶部（折叠横握在左边），下面空着——Agent 开关放到那里（分屏开关在标签条上）。
        .overlay(alignment: chrome.sideColumn?.edge == .leading ? .topLeading : .topTrailing) {
            if let column = chrome.sideColumn, !(workspace.isEmpty && !workspace.isSplit) {
                VStack(spacing: 14) {
                    WorkspaceSideControls(
                        // 远控标签、体验主机没有 Agent（同标签条，见 WorkspaceTabStrip）。
                        agentOn: focusedFrontTerminal.flatMap { $0.offersAgent ? $0.mode == .agent : nil },
                        onAgent: { toggleAgent(in: workspace.focusedPane) })
                    // 聚焦格前台是 Code 标签页：账号额度放在这一列（列表底部就不再列）。
                    if let history = focusedFrontHistory {
                        // 整块挪到和状态栏里的时间对齐（下面的 offset），额度这一块再挪到 sideLimitsCenter：
                        // 右边一列跟着时间，左边一列在列宽里居中（两次实机反馈，见 MChromeGeometry.sideLimitsCenter）。
                        WorkspaceSideAccountLimits(history: history, width: column.width)
                            .offset(x: sideColumnCentering(column))
                    }
                }
                    .frame(width: column.width)
                    // 上面没有状态栏要让时（反过来横握）和标签条的按钮对齐。
                    .padding(.top, column.statusBottom > 0 ? column.statusBottom : 12)
                    // 与状态栏里的时间对齐（见 statusColumnControlCenter），不是按列宽居中。
                    .offset(x: sideControlsOffset(column))
            }
        }
        .onChange(of: store.openTarget) { _, t in consume(t) }
        .onChange(of: store.demoRequest) { _, r in consume(r) }
        .onChange(of: store.remoteTakeover) { _, t in consume(t) }
        .onChange(of: store.remoteFiles) { _, r in consume(r) }
        .onChange(of: followedSessionIDs) { _, _ in followRemoteSessions() }
        // Mac 上的 Code 标签页变了（会话进出、结束、标题）：它的镜像跟着变。只变了它、会话列表没变时也要跟。
        .onChange(of: followedCodeTabs) { _, _ in followRemoteSessions() }
        .task(id: workspace.followedClients.map(ObjectIdentifier.init)) { await keepFollowedMacsConnected() }
        .onAppear {
            workspace.onFilePreviewRequest = { term, path in showPreview(path, beside: term) }
            // 接管的 Mac 上 SSH 主机的 Code 标签页、远控终端的「历史会话」按 id 找手机上的那台主机（先于下面的接管请求）。
            let container = context.container
            workspace.savedHost = { id in
                var descriptor = FetchDescriptor<ServerProfile>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                return (try? container.mainContext.fetch(descriptor))?.first.flatMap { DemoHostProfile.isDemo($0) ? nil : $0 }
            }
            consume(store.openTarget)
            consume(store.remoteTakeover)
            consume(store.remoteFiles)
        }
        .onChange(of: workspace.activeTab?.id) { _, _ in syncKeyboard() }
        .onChange(of: workspace.focusedPaneID) { _, _ in syncKeyboard() }
        // 收起回主机列表（会话不断）时收起键盘，否则键盘会残留在标签页之上。回来时不自动弹（各格记成收着，
        // 见 `collapseKeyboardsOnLeave`）；新开的终端照旧弹，也等工作区滑进来、停稳了再聚焦：终端拿第一响应者
        // 要起键盘会话，主线程一次占几十到几百 ms，压在滑进来的头几拍上就掉帧。
        .onChange(of: store.showWorkspace) { _, visible in visibilityChanged(visible) }
        // 连接中页盖上即收回所有键盘归属；撤下（连接完成）后再弹——建连期刻意不弹。
        .onChange(of: store.connecting?.id) { _, _ in syncKeyboard() }
        .onChange(of: newKind) { _, _ in syncKeyboard() }
        .onChange(of: awaitingConnect) { _, _ in syncKeyboard() }
        // 连接中页取消、断开整台 Mac：关掉并移除这些标签。
        .onChange(of: store.teardownTabIDs) { _, ids in tearDown(ids) }
        // 主机被同步删掉（LAN 覆盖 / 别的设备经 CloudKit 删除）：收掉它的会话标签。
        // 本机在主机页删除时 HostsScreen 会先收，这里兜的是同步路径。
        .onChange(of: Set(hosts.map(\.persistentModelID))) { _, live in
            let orphaned = orphanedHosts(live: live)
            guard !orphaned.isEmpty else { return }
            for host in orphaned {
                let closed = workspace.closeSessions(ofHost: host)
                if let req = store.connecting, let tabID = req.tabID, closed.contains(tabID) {
                    store.connecting = nil
                }
            }
            syncKeyboard()
            if workspace.isEmpty { store.showWorkspace = false }
        }
        .sheet(item: $newKind, onDismiss: runAfterNewTabSheet) { kind in newTabSheet(kind).mSheetContentMargins() }
        .modifier(ClaudeHistoryOverlays(picking: $pickingHistoryHost, resumeError: $resumeError,
                                        codeKeyboardTerminal: workspace.activeTab?.history?.keyboardTerminal?.id,
                                        onPickingChanged: syncKeyboard) {
            historyHostSheet.mSheetContentMargins()
        })
    }

    /// 标签挂着、库里却没有了的主机。跳过远控标签（含配对 Mac 的历史会话标签）与体验主机：它们挂的是不入库的临时主机，
    /// 本来就不在列表里，不是被删了。不能按 modelContext 判：被同步删掉的主机 modelContext 也会变 nil，那正是要收掉的。
    private func orphanedHosts(live: Set<PersistentIdentifier>) -> Set<PersistentIdentifier> {
        let saved = workspace.tabs.filter { tab in
            tab.terminal?.remote == nil && tab.history?.remoteMac == nil && !DemoHostProfile.isDemo(tab.host)
        }
        return Set(saved.map { $0.host.persistentModelID }).subtracting(live)
    }

    // MARK: - 打开 / 关闭

    /// 外部「打开主机」请求（来自主机列表 / 详情 / 命令面板 / 「+」）：
    /// 默认聚焦同主机同类型的已有标签，`allowDuplicate` 时总是新开一个，开在聚焦格里。
    private func consume(_ target: MOpenTarget?) {
        guard let target else { return }
        store.openTarget = nil
        guard let host = hosts.first(where: { $0.persistentModelID == target.hostID }),
              !(target.kind == .terminal && host.sftpOnly) else {
            // 找不到主机 / 仅 SFTP 却要终端：撤下正在等待绑定的连接中页，避免空转卡死。
            if let req = store.connecting, req.tabID == nil, req.host.persistentModelID == target.hostID {
                store.cancelConnect()
            }
            return
        }
        if !(store.connecting?.allowDuplicate ?? false),
           let existing = workspace.existing(host: target.hostID, kind: target.kind) {
            workspace.activate(existing.id)
            bindConnecting(existing)   // 已有会话（多半已连）：让连接中页据其状态立即收尾
            return
        }
        let tab: MWorkTab
        switch target.kind {
        case .terminal:
            let term = TermTab(host: host)
            term.controller.start(profile: host, container: context.container, relay: relay)
            tab = .terminal(term)
        case .sftp:
            let files = FileTab(host: host)
            files.controller.start(profile: host, container: context.container, relay: relay)
            tab = .files(files)
        }
        workspace.open(tab, typing: target.command)
        bindConnecting(tab)
    }

    /// 接管 Mac：把它上面的全部终端开成标签并建连，连接中页跟踪放到前台的那个。
    private func consume(_ takeover: MRemoteTakeover?) {
        guard let takeover else { return }
        store.remoteTakeover = nil
        let changes = workspace.takeOver(takeover)
        apply(changes)
        guard let req = store.connecting else { return }
        let focus = MRemoteSource(client: takeover.client, sessionID: takeover.focus)
        // 前台的可能是 Code 标签页里镜像着的会话：连接中页盖那个标签页、跟着那个会话的终端。
        let front = workspace.remoteTerminal(focus)
        req.tabID = front?.tabID
        req.terminal = front?.term.controller
        req.companionTabIDs = changes.opened.map(\.id).filter { id in id != front?.term.id && workspace.tab(id) != nil }
    }

    /// 浏览一台 Mac 的文件：已有它的文件标签就带到前台，没有就开一个。文件走远控链路，和终端标签共用连接。
    private func consume(_ request: MRemoteFilesRequest?) {
        guard let request else { return }
        store.remoteFiles = nil
        if let existing = workspace.existing(remoteFiles: request.client) {
            workspace.activate(existing.id)
            return
        }
        let files = FileTab(host: request.client.filesTabHost,
                            controller: MobileSFTPController(remoteMac: request.client))
        files.controller.startRemote()
        workspace.open(.files(files))
    }

    /// 体验主机：已有同类标签就带到前台，没有就开一个。终端与文件共用进程里同一份模拟文件系统。
    private func consume(_ request: MDemoRequest?) {
        guard let request else { return }
        store.demoRequest = nil
        let host = DemoHostProfile.shared
        if let existing = workspace.existing(host: host.persistentModelID, kind: request.kind) {
            workspace.activate(existing.id)
            return
        }
        switch request.kind {
        case .terminal:
            let term = TermTab(host: host, transportFactory: .demo)
            term.controller.start(profile: host, container: context.container, relay: relay)
            workspace.open(.terminal(term))
        case .sftp:
            let files = FileTab(host: host, controller: MobileSFTPController(demo: DemoSFTPProvider()))
            files.controller.startDemo()
            workspace.open(.files(files))
        }
        syncKeyboard()
    }

    /// 接管中的 Mac 的终端列表（按 Mac 上的标签顺序发来，重排了也会变）。nil = 这条连接上还没收到，
    /// 不能当成「终端都没了」。
    private var followedSessionIDs: [[UUID]?] {
        workspace.followedClients.map(\.listedSessionIDs)
    }

    /// 接管中的 Mac 的 Code 标签页（63 号消息）。nil = 老 Mac、还没收到。
    private var followedCodeTabs: [[RemoteCodeTabInfo]?] {
        workspace.followedClients.map(\.codeTabs)
    }

    /// Mac 上开关、重排了终端：手机上的标签跟着开关、换顺序。
    private func followRemoteSessions() {
        for client in workspace.followedClients {
            apply(workspace.follow(client, sessionIDs: client.listedSessionIDs, order: client.sessions.macTabOrder))
        }
    }

    /// 终端全关时没有标签，也就没有后端负责重连：由这里连回去，才收得到之后新开的终端。
    private func keepFollowedMacsConnected() async {
        guard !workspace.followedClients.isEmpty else { return }
        while !Task.isCancelled {
            for client in workspace.followedClients where client.canAutoReconnect {
                await client.connect()
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private func apply(_ changes: RemoteTabChanges) {
        changes.removed.forEach(finishClosing)
        for term in changes.opened {
            term.controller.start(profile: term.host, container: context.container, relay: relay)
        }
        // 最后一个会话没了就没有可看的了：收回主机列表。
        if workspace.isEmpty { store.showWorkspace = false }
    }

    /// 若此次开标签由连接中页发起，把控制器回填给请求，供连接中页观察真实状态并推进阶段。
    private func bindConnecting(_ tab: MWorkTab) {
        guard let req = store.connecting, req.kind == tab.kind, req.tabID == nil,
              req.host.persistentModelID == tab.host.persistentModelID else { return }
        req.tabID = tab.id
        switch tab {
        case .terminal(let t): req.terminal = t.controller
        case .files(let f): req.sftp = f.controller
        case .preview, .history: break
        }
    }

    /// 终端里的程序请在旁边预览一个文件（`TerminalFilePreview`）：这台主机已有预览标签就换内容，没有就开一个，
    /// 放在终端旁边那一格，键盘留在终端上。体验主机没有真文件系统可读。
    /// 先 stat 再开（目录、不存在的不开，同 Mac）。这台主机已有预览标签就复用它的会话去看；还没有就先建控制器、
    /// 看过再放进工作区，看的期间同一台主机再来的请求不另开一个。
    private func showPreview(_ path: String, beside term: TermTab) {
        let host = term.host
        guard !DemoHostProfile.isDemo(host) else { return }
        if let existing = workspace.existingPreview(host: host.persistentModelID) {
            Task {
                guard await existing.controller.isOpenableFile(path) else { return }
                existing.controller.show(path)
                workspace.placePreview(existing, beside: term)
            }
            return
        }
        guard !previewsBeingChecked.contains(host.persistentModelID) else { return }
        previewsBeingChecked.insert(host.persistentModelID)
        let controller = MobileFilePreviewController(path: path, profile: host,
                                                     container: context.container, relay: relay)
        Task {
            defer { previewsBeingChecked.remove(host.persistentModelID) }
            guard await controller.isOpenableFile(path), workspace.tab(term.id) != nil else {
                controller.close()
                return
            }
            controller.reload()
            workspace.placePreview(FilePreviewTab(host: host, controller: controller), beside: term)
        }
    }

    // MARK: - Code 标签页

    /// 终端标签长按「历史会话」：切到 / 新开这台主机的 Code 标签页（按项目分组，定位到终端当前目录那一组），
    /// 远控标签读那台 Mac 的（在 Mac 的 SSH 主机上的读手机上那台主机的）。已经开着就带到前台、再定位一次。
    private func openHistory(for tabID: UUID) {
        guard let term = workspace.tab(tabID)?.terminal else { return }
        workspace.focus(pane: workspace.panes[workspace.paneIndex(containing: tabID) ?? 0].id)
        workspace.showCode(for: term, container: context.container)
        syncKeyboard()
    }

    /// 配对的 Mac 上「继续这个会话」「＋新会话」：请它开一个本机终端（开在项目目录里），再整台接管、把那个终端放到前台。
    /// 直连的主机不走这里，就在 Code 标签页里起终端（`ClaudeHistoryTab.resumeInPlace`）。
    private func runInNewTerminal(_ history: ClaudeHistoryTab, command: String, directory: String) {
        Task {
            do {
                try await history.runInNewTerminal(command, directory: directory, store: store)
            } catch {
                resumeError = CodeActionFailure(title: String(localized: "无法继续这个会话"),
                                                message: error.localizedDescription)
            }
        }
    }

    /// 「+」菜单的「Code」：选一台主机（或一台配对过的 Mac）。没有终端，不知道目录：不定位，「＋」新会话说明原因。
    private var historyHostSheet: some View {
        let candidates = hosts.filter { !DemoHostProfile.isDemo($0) }
        return NavigationStack {
            ScrollView {
                MCardList {
                    if let macs = remoteMacs {
                        ForEach(macs.pairedMacs) { mac in
                            historyRow(icon: "mac", title: mac.name, subtitle: String(localized: "本机")) {
                                pickingHistoryHost = false
                                workspace.openHistory(ClaudeHistoryTab(pairedMac: macs.client(for: mac)))
                            }
                        }
                    }
                    ForEach(candidates) { host in
                        historyRow(icon: "server", title: host.name, subtitle: host.displayEndpoint) {
                            pickingHistoryHost = false
                            workspace.openHistory(ClaudeHistoryTab(server: host, directory: nil, container: context.container))
                        }
                    }
                    if candidates.isEmpty && (remoteMacs?.pairedMacs.isEmpty ?? true) {
                        Text("没有可连接的主机").font(M.sans(14)).foregroundStyle(M.text3)
                            .frame(maxWidth: .infinity).padding(.top, 40)
                    }
                }
                .padding(16)
            }
            .background(M.canvas)
            .navigationTitle(Text(verbatim: "Code"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { pickingHistoryHost = false } } }
        }
        .task { await remoteMacs?.keepLiveStatusFresh() }
        .presentationDetents([.medium, .large])
    }

    private func historyRow(icon: String, title: String, subtitle: String, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack(spacing: 12) {
                MIcon(name: icon, size: 18, color: accent)
                    .frame(width: 38, height: 38)
                    .background(accent.opacity(0.12))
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

    /// 用户要关一个标签：要不要先问由 `MTabCloseFlow` 裁决。
    private func requestClose(_ id: UUID) {
        guard let tab = workspace.tab(id) else { return }
        closeFlow.request(tab, close: closeTab)
    }

    private func confirmClose(_ id: UUID, alsoOnMac: Bool) {
        if alsoOnMac, let remote = workspace.tabs.first(where: { $0.id == id })?.terminal?.remote {
            remote.client.closeSessionOnMac(remote.sessionID)
        }
        closeTab(id)
    }

    /// 连接中页取消、断开整台 Mac（`store.teardownTabIDs`）。
    private func tearDown(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        close(ids) {
            for id in ids {
                guard let removed = workspace.close(id) else { continue }
                removed.shutdown()
                dispose(removed)
                workspace.noteClosedByUser(removed)
                workspace.stopFollowingIfLastTab(removed)
            }
            if workspace.isEmpty { store.showWorkspace = false }
        }
        store.teardownTabIDs = []
    }

    private func closeTab(_ id: UUID) {
        close([id]) {
            guard let removed = workspace.close(id) else { return }
            finishClosing(removed)
            workspace.noteClosedByUser(removed)
            workspace.stopFollowingIfLastTab(removed)
            // 关掉最后一个会话就没有可看的了：收回主机列表。
            if workspace.isEmpty { store.showWorkspace = false }
        }
    }

    /// 关这些标签（`body` 摘下、断开、清理）。会把露着的工作区关空时：先收起工作区，等它滑走了再执行 `body`。
    ///
    /// 改前当场摘下：标签一没，工作区那一拍要重算各格（Duo 实测 ~27 ms），摘下的视图（终端 surface、Code 列表）
    /// 又跟着收起的动画淡出、在动画末尾才拆（~63 ms），滑动的头尾各掉几帧，滑走的还是一块空白。现在标签照常显示、
    /// 跟着整层滑出去，拆的时候已经没有东西在动了。正在建连的标签不等：它的连接中页要当场撤（见 `finishClosing`）。
    private func close(_ ids: Set<UUID>, then body: @escaping () -> Void) {
        let emptiesWorkspace = workspace.tabs.allSatisfy { ids.contains($0.id) || workspace.closingTabIDs.contains($0.id) }
        let connecting = store.connecting?.tabID.map(ids.contains) ?? false
        guard store.showWorkspace, emptiesWorkspace, !connecting else { return body() }
        workspace.closingTabIDs.formUnion(ids)
        store.showWorkspace = false
        Task {
            try? await Task.sleep(for: WorkspaceLayer.slideSettle)
            workspace.closingTabIDs.subtract(ids)
            body()
        }
    }

    /// 标签已从工作区摘下：断连接，撤掉跟它绑定的连接中页，清理视图侧。
    private func finishClosing(_ tab: MWorkTab) {
        tab.shutdown()
        // 分屏时连接中页只盖这一格，标签条仍可点：用户直接关掉正在建连的标签时，
        // 那张连接中页随标签消失、再没人调 onFinish。不在这里撤掉请求的话，
        // `requestConnect` 会吞掉之后所有连接、`keyboardOwner` 恒为 nil（谁都打不了字）。
        if let req = store.connecting, req.tabID == tab.id { store.connecting = nil }
        dispose(tab)
    }

    /// 关闭后的视图侧清理（连接已关）：收键盘、停 Agent 在途任务。
    private func dispose(_ tab: MWorkTab) {
        tab.disposeSession()
    }

    /// 「+」：先把焦点给发起的那一格（新标签开在聚焦格），再开抽屉选主机。
    private func requestNew(_ kind: MConnectKind, in pane: MPane) {
        workspace.focus(pane: pane.id)
        newKind = kind
    }

    /// 改分屏布局不带动画：动画期间终端的宽度逐帧变化，每一帧都是一次重排 + 一次 PTY resize，
    /// 一次点击实测让网格变了 11 次（98 列一路到 55 列），全屏程序跟着反复重绘，整屏闪烁。
    private func toggleSplit() {
        if workspace.isSplit { workspace.unsplit() } else { workspace.split() }
    }

    /// 切换当前终端标签的「终端 ⇄ Agent」模式（对齐 macOS 终端窗口的分段开关）。
    private func toggleAgent(in pane: MPane) {
        guard let term = workspace.tab(pane.activeID)?.terminal, term.offersAgent else { return }
        workspace.focus(pane: pane.id)
        withAnimation(.easeInOut(duration: 0.16)) {
            term.mode = term.mode == .agent ? .terminal : .agent
        }
        syncKeyboard()
    }

    // MARK: - 键盘

    /// 此刻该拿键盘的终端标签：聚焦格的前台标签、终端模式，且上面没有连接中页 / 新建抽屉。
    /// 连接中页期间一个都没有——键盘窗口恒在最上，会盖住中转页的取消按钮。
    private var keyboardOwner: TermTab? {
        guard store.connecting == nil, store.showWorkspace, newKind == nil, !awaitingConnect, !pickingHistoryHost
        else { return nil }
        switch workspace.activeTab {
        case .terminal(let term): return term.mode == .terminal ? term : nil
        // Code 标签页：详情露着某个会话的终端（连接中页已撤下）时键盘归它。
        case .history(let code): return code.keyboardTerminal
        case .files, .preview, nil: return nil
        }
    }

    /// 键盘只归一个标签：先把归属逐会话下发（立即生效，丢了归属的终端当场收键盘、
    /// 也拒绝 UIKit 的自动恢复；键盘正在别的终端标签上时直接换主，不先收起，见 `handKeyboard`），
    /// 再在布局落定后让归属者聚焦——它没连上时 `focusKeyboard`
    /// 什么也不做。没有归属者（文件浏览 / Agent / 连接中）就全局收起，否则击键会落到另一格。
    private func visibilityChanged(_ visible: Bool) {
        guard !visible else { return syncKeyboard(focusAfter: WorkspaceLayer.slideSettleSeconds) }
        // 收起：先滑、滑完再收键盘。当场收的话，终端交出键盘、键盘一走终端跟着变高重排重画，都压在滑出的
        // 头一帧上（vphone 120 Hz 实测：12 次里 11 次开头掉一帧 23–41 ms）。滑出期间键盘还在，停稳后再落下。
        Task {
            try? await Task.sleep(for: .seconds(WorkspaceLayer.slideSettleSeconds))
            guard !store.showWorkspace else { return }
            workspace.collapseKeyboardsOnLeave()
            syncKeyboard()
        }
    }

    private func syncKeyboard() { syncKeyboard(focusAfter: nil) }

    /// `focusAfter`：多久之后再聚焦 / 收起（nil = 等布局落定，约一拍）。
    private func syncKeyboard(focusAfter: TimeInterval?) {
        #if DEBUG || UTERM_BENCH
        BenchTimings.measure("handKeyboard") { _ = workspace.handKeyboard(to: keyboardOwner) }
        #else
        workspace.handKeyboard(to: keyboardOwner)
        #endif
        Task {
            try? await Task.sleep(for: .seconds(focusAfter ?? 0.05))
            // 连接中页 / 收起态不做全局收起：上面可能叠着要输入的弹层；终端已按归属各自收了。
            guard store.connecting == nil, store.showWorkspace else { return }
            if let owner = keyboardOwner {
                owner.controller.focusKeyboard()
            } else {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                to: nil, from: nil, for: nil)
            }
        }
    }

    // MARK: - 分屏

    private var panesView: some View {
        GeometryReader { geo in
            let layout = WorkspaceSplitGeometry(size: geo.size, paneCount: workspace.panes.count,
                                                preferredAxis: workspace.splitAxis,
                                                fraction: workspace.splitFraction)
            let horizontal = layout.axis == .horizontal
            let split = workspace.isSplit
            ZStack(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    ForEach(Array(workspace.panes.enumerated()), id: \.element.id) { index, pane in
                        let rect = layout.rects[min(index, layout.rects.count - 1)]
                        paneView(pane, showsBack: index == 0,
                                 splitState: index == workspace.panes.count - 1 ? split : nil)
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .overlayPreferenceValue(WorkspacePaneBodySlots.self) { slots in
                    tabBodies(in: slots)
                }
                if split {
                    divider(horizontal: horizontal, length: layout.length,
                            crossLength: horizontal ? geo.size.height : geo.size.width)
                        .offset(x: horizontal ? layout.firstLength - Self.dividerHitWidth / 2 : 0,
                                y: horizontal ? 0 : layout.firstLength - Self.dividerHitWidth / 2)
                }
                if let dropTarget = tabDrag.splitTarget {
                    let rect = layout.highlightRect(for: dropTarget, panes: workspace.panes)
                    WorkspaceDropHighlight(target: dropTarget)
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: tabDrag.splitTarget)
            .coordinateSpace(.named(WorkspaceTabStrip.coordinateSpace))
            .onDrop(of: [.utermTabID], delegate: WorkspaceDropDelegate(
                resolve: { point in
                    guard let id = tabDrag.tabID else { return nil }
                    // 标签条贴顶时会撑到状态行高度（Duo 竖屏，见 mAvoidsStatusBar），按较高的算。
                    let strip = max(WorkspaceTabStrip.height, chrome.statusRowHeight ?? 0)
                    return WorkspaceTabDragResolver.action(at: point, tabID: id, strips: stripFrames.strips,
                                                           split: layout, in: workspace, stripHeight: strip,
                                                           layoutDirection: layoutDirection)
                },
                onHover: { tabDrag.update($0, in: workspace, move: tabMoveAnimation) },
                onDrop: { tabDrag.drop($0, in: workspace, move: tabMoveAnimation, land: tabLandAnimation) },
                onExit: { tabDrag.cancel(in: workspace, move: tabMoveAnimation, land: tabLandAnimation) }))
        }
        .environment(\.mTerminalHoldsFontSize, dragging)
        .background(M.surface)
    }

    private static let dividerHitWidth: CGFloat = 24

    /// 标签条里别的标签给被拖的标签让位时的滑动（与 macOS 标签条同一条曲线）。「减弱动态效果」时不滑，直接换位。
    private var tabMoveAnimation: Animation? { reduceMotion ? nil : WorkspaceTabDragTracker.moveAnimation }
    /// 松手后空位变回标签的过渡：只是淡入，「减弱动态效果」时也保留。
    private var tabLandAnimation: Animation { .easeOut(duration: 0.2) }

    /// 两格之间的分隔条：1pt `divider` 线，中间一枚把手；拖动时线与把手转 accent
    ///（对齐 macOS `UPaneSplitter`）。命中区 24pt，比线宽得多，手指好抓。
    private func divider(horizontal: Bool, length: CGFloat, crossLength: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(dragging ? accent : M.divider)
                .frame(width: horizontal ? 1 : nil, height: horizontal ? nil : 1)
            Capsule().fill(dragging ? accent : M.text4)
                .frame(width: horizontal ? 4 : 36, height: horizontal ? 36 : 4)
        }
        .frame(width: horizontal ? Self.dividerHitWidth : crossLength,
               height: horizontal ? crossLength : Self.dividerHitWidth)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named(WorkspaceTabStrip.coordinateSpace))
                .onChanged { value in
                    dragging = true
                    let position = horizontal
                        ? (layoutDirection == .rightToLeft ? length - value.location.x : value.location.x)
                        : value.location.y
                    workspace.splitFraction = min(max(position / max(length, 1), 0.25), 0.75)
                }
                .onEnded { _ in dragging = false })
        .accessibilityLabel(Text("分屏分隔条"))
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = direction == .increment ? 0.05 : -0.05
            workspace.splitFraction = min(max(workspace.splitFraction + step, 0.25), 0.75)
        }
    }

    // MARK: - 一格

    private var focusedFrontTerminal: TermTab? {
        workspace.tab(workspace.focusedPane.activeID)?.terminal
    }

    /// 聚焦格前台的 Code 标签页（列完了才有）。
    private var focusedFrontHistory: AgentHistoryModel? {
        workspace.tab(workspace.focusedPane.activeID)?.history?.connection.history
    }

    private func paneView(_ pane: MPane, showsBack: Bool, splitState: Bool?) -> some View {
        let paneTabs = workspace.tabs(in: pane)
        let focused = pane.id == workspace.focusedPaneID
        return VStack(spacing: 0) {
            WorkspaceTabStrip(
                tabs: paneTabs, activeID: pane.activeID,
                paneFocused: focused || !workspace.isSplit,
                showsBack: showsBack, splitState: splitState,
                onSelect: { workspace.activate($0) },
                onClose: requestClose,
                onNew: { requestNew($0, in: pane) },
                onNewHistory: {
                    workspace.focus(pane: pane.id)
                    pickingHistoryHost = true
                },
                onOpenHistory: openHistory(for:),
                onBack: { store.showWorkspace = false },
                onAgent: { toggleAgent(in: pane) },
                onToggleSplit: toggleSplit,
                onMoveToOtherPane: { workspace.moveToOtherPane($0) },
                showsAgentButton: chrome.sideColumn == nil,
                paneID: pane.id,
                drag: tabDrag,
                frames: stripFrames,
                onDragTab: { tabDrag.begin($0) },
                closePrompt: $closeFlow.pending,
                onConfirmClose: confirmClose)
            // 标签主体不在这里，见 `tabBodies`；这里只留位置。
            Group {
                if paneTabs.isEmpty { emptyPane(pane) } else { Color.clear }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .anchorPreference(key: WorkspacePaneBodySlots.self, value: .bounds) { [pane.id: $0] }
        }
        .background(M.surface)
        .contentShape(Rectangle())
        // 点到格里任何地方都把焦点给它（终端的 UIKit 视图另由 onInteract 报告）。
        .simultaneousGesture(TapGesture().onEnded { workspace.focus(pane: pane.id) })
    }

    /// 所有标签主体都挂在同一个 `ForEach` 下，只按所在格摆位置。标签换格时视图身份不变：
    /// 按格分开挂的话换格等于新建，SwiftUI 之后再也不更新新终端的 frame（布局算得对，
    /// UIKit 宿主却停在换格那一刻的尺寸），转屏、拖分隔条后终端就盖到别的格上。
    private func tabBodies(in slots: [UUID: Anchor<CGRect>]) -> some View {
        GeometryReader { proxy in
            ForEach(workspace.tabs) { tab in
                let pane = workspace.paneIndex(containing: tab.id).map { workspace.panes[$0] }
                let slot = pane.flatMap { slots[$0.id] }.map { proxy[$0] } ?? .zero
                let front = pane?.activeID == tab.id
                coveredTabBody(tab, front: front, focused: front && pane?.id == workspace.focusedPaneID)
                    .frame(width: slot.width, height: slot.height)
                    .contentShape(Rectangle())
                    // 点到格里任何地方都把焦点给它（终端的 UIKit 视图另由 onInteract 报告）。
                    .simultaneousGesture(TapGesture().onEnded {
                        if let pane { workspace.focus(pane: pane.id) }
                    })
                    .opacity(front ? 1 : 0)
                    .allowsHitTesting(front)
                    // 用真实布局位置而不是 offset：正文底色要按实际位置判断是否贴着安全区。
                    .padding(.leading, slot.minX)
                    .padding(.top, slot.minY)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    /// 正在为这个标签建连、且连接中页只盖这个标签（分屏时在工作区里新开的）时，返回该请求。
    private func paneCover(for tab: MWorkTab) -> MConnectRequest? {
        guard let req = store.connecting, req.tabID == tab.id,
              req.showsInPane(workspace, workspaceVisible: store.showWorkspace) else { return nil }
        return req
    }

    /// 标签主体；建连中（格内连接中页）时主体移到屏外、连接中页顶上。
    /// 不能把连接中页叠在终端上面：终端的 UIView 会无视 ZStack 顺序盖住上面的 SwiftUI
    ///（见 TerminalSessionBody 的 Agent 层）。主体仍挂着，建连期 shell 首屏的字节照收。
    @ViewBuilder
    private func coveredTabBody(_ tab: MWorkTab, front: Bool, focused: Bool) -> some View {
        let cover = paneCover(for: tab)
        ZStack {
            tabBody(tab, front: front, focused: focused && cover == nil)
                .offset(x: cover == nil ? 0 : -100_000)
            if let cover {
                ConnectingCoverView(request: cover,
                                    onFinish: { store.finishConnect() },
                                    onCancel: { store.cancelConnect() },
                                    onRetry: { store.retryConnect() },
                                    fillsScreen: false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: cover?.id)
    }

    @ViewBuilder
    private func tabBody(_ tab: MWorkTab, front: Bool, focused: Bool) -> some View {
        switch tab {
        case .terminal(let term):
            // 收起时所有终端都不在屏上：降刷新节拍，Agent 也不自动执行。
            TerminalSessionBody(tab: term, isActive: front && visible, isFocused: focused,
                                onInteract: { workspace.activate(term.id) },
                                onClose: { requestClose(term.id) })
        case .files(let files):
            FilesSessionBody(tab: files, onClose: { closeTab(files.id) })
        case .preview(let preview):
            FilePreviewSessionBody(tab: preview, onClose: { closeTab(preview.id) })
        case .history(let history):
            ClaudeHistorySessionBody(tab: history, isActive: front && visible,
                                     onFailure: { resumeError = $0 }) { command, directory in
                runInNewTerminal(history, command: command, directory: directory)
            }
        }
    }

    /// 刚拆出、还没开标签的空格。
    private func emptyPane(_ pane: MPane) -> some View {
        VStack(spacing: 14) {
            MIcon(name: "split", size: 30, color: M.text4, weight: .light)
            Text("在这一侧打开").font(M.sans(14, weight: .semibold)).foregroundStyle(M.text2)
            HStack(spacing: 10) {
                MBtn(title: String(localized: "新建终端"), icon: "term", kind: .tinted, height: 40) {
                    requestNew(.terminal, in: pane)
                }.fixedSize()
                MBtn(title: String(localized: "浏览文件"), icon: "folder", kind: .secondary, height: 40) {
                    requestNew(.sftp, in: pane)
                }.fixedSize()
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 新建会话

    private func newTabSheet(_ kind: MConnectKind) -> some View {
        let candidates = kind == .terminal ? hosts.filter { !$0.sftpOnly } : hosts
        // Mac 的本机终端只有终端能开；文件浏览没有对应的远控通道。
        let macs = kind == .terminal ? remoteMacs : nil
        return NavigationStack {
            ScrollView {
                MCardList {
                    if let macs {
                        MacTerminalRows(directory: macs) { client, sessionID in
                            // 同主机行：等抽屉收起再盖连接中页。
                            connectAfterSheet { store.takeOver(client, focus: sessionID) }
                        }
                    }
                    if candidates.isEmpty {
                        if macs?.pairedMacs.isEmpty ?? true {
                            Text("没有可连接的主机").font(M.sans(14)).foregroundStyle(M.text3)
                                .frame(maxWidth: .infinity).padding(.top, 40)
                        }
                    } else {
                        ForEach(candidates) { host in
                            // 新建会话也走连接中页（强制新开一个，即便已有同主机同类型的标签）。
                            hostRow(host, kind: kind) {
                                connectAfterSheet { store.requestConnect(host, kind: kind, allowDuplicate: true) }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(M.canvas)
            .navigationTitle(kind == .terminal ? "新建终端" : "浏览文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { newKind = nil } } }
        }
        // 中继在线查询只在有界面看着时才轮询（RemoteMacDirectory.keepLiveStatusFresh）。
        // 抽屉里一台在线 Mac 都没有时 MacTerminalRows 不出行、登记不上，在这里兜一次，
        // 期间刚连上中继的 Mac 才能照旧在 15 秒内出现。
        .task { await macs?.keepLiveStatusFresh() }
        .presentationDetents([.medium, .large])
    }

    private func runAfterNewTabSheet() {
        let action = afterNewTabSheet.take()
        action?()
    }

    /// 收起新建抽屉，收完再发起连接（盖连接中页）。
    private func connectAfterSheet(_ connect: @escaping () -> Void) {
        awaitingConnect = true
        afterNewTabSheet.schedule {
            connect()
            awaitingConnect = false
        }
        newKind = nil
    }

    private func hostRow(_ host: ServerProfile, kind: MConnectKind,
                         open: @escaping () -> Void) -> some View {
        let tint = kind == .terminal ? accent : M.folder2
        return Button(action: open) {
            HStack(spacing: 12) {
                MIcon(name: kind == .terminal ? "server" : "folder", size: 18, color: tint)
                    .frame(width: 38, height: 38)
                    .background(tint.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: MRadius.md))
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.name).font(M.sans(15.5, weight: .semibold)).foregroundStyle(M.text)
                    Text(host.displayEndpoint).font(M.mono(12)).foregroundStyle(M.text3)
                }
                Spacer()
                MIcon(name: kind == .terminal ? "run" : "chev", size: 14,
                      color: kind == .terminal ? accent : M.text4, weight: .semibold)
            }
            .padding(14)
            .background(M.card)
            .clipShape(RoundedRectangle(cornerRadius: MRadius.card))
        }
        .buttonStyle(MPressStyle())
    }
}

/// 「Code」的选主机抽屉、「继续这个会话」失败的提示、Code 标签页里键盘换主（单独成一层：工作区屏的修饰链已经长到类型检查超时）。
private struct ClaudeHistoryOverlays<Sheet: View>: ViewModifier {
    @Binding var picking: Bool
    @Binding var resumeError: CodeActionFailure?
    /// 前台 Code 标签页此刻露着的终端：换了看的会话、在终端与记录之间切换、连接中页撤下时，键盘跟着换主。
    var codeKeyboardTerminal: UUID?
    /// 键盘归属要重新裁决（选主机抽屉开关、Code 标签页露着的终端变了）。
    var onPickingChanged: () -> Void
    @ViewBuilder var sheet: () -> Sheet

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $picking) { sheet() }
            .onChange(of: picking) { _, _ in onPickingChanged() }
            .onChange(of: codeKeyboardTerminal) { _, _ in onPickingChanged() }
            .alert(resumeError?.title ?? "", item: $resumeError) { _ in
                Button("好", role: .cancel) { resumeError = nil }
            } message: { error in
                Text(verbatim: error.message)
            }
    }
}

extension MConnectKind: Identifiable {
    var id: Self { self }
}

/// 每一格里标签主体该占的区域（标签条高度随状态栏变化，只有格自己知道）。
private struct WorkspacePaneBodySlots: PreferenceKey {
    static let defaultValue: [UUID: Anchor<CGRect>] = [:]
    static func reduce(value: inout [UUID: Anchor<CGRect>], nextValue: () -> [UUID: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}
