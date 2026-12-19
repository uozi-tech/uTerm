import SwiftUI
import SwiftData

/// 底部标签栏里的「Code」页：一台主机（或一台配对过的 Mac）上编码工具（Claude Code、Codex、Antigravity）的会话。
///
/// 一台主机一份（`ClaudeHistoryTab`），由根视图持有的 `MobileWorkspace.codes` 管着（横竖屏、外壳重建不丢，键盘归属、
/// 实时活动、归档、接管镜像和工作区的终端标签一起算）；这里只是画面。还没开过任何主机时整页就是选主机；开过之后是当前主机的
/// 会话列表 / 记录 / 终端，页头一个菜单切换主机（已开的、「其他主机…」、「关闭这台主机」）。
///
/// 键盘不在这里交：工作区屏是唯一的仲裁者（`WorkspaceScreen.keyboardOwner`），Code 页在前时它把键盘交给这里露着的终端。
/// 窄屏上进到一份记录、一个终端、一个控制台时导航栏和底部标签栏一起让开（终端要占满，键盘条才放得下）。
struct CodeScreen: View {
    @Environment(MobileStore.self) private var store
    @Environment(MobileWorkspace.self) private var workspace
    @Environment(\.modelContext) private var context
    @Environment(TerminalActivityCenter.self) private var activityCenter: TerminalActivityCenter?
    /// 选主机抽屉要列的那些（同主机页）。
    @Query(sort: [SortDescriptor(\ServerProfile.sortOrder)]) private var hosts: [ServerProfile]
    /// 「继续这个会话」等没做成（那台 Mac 不能新建终端等）。
    @State private var actionError: CodeActionFailure?
    /// 「关闭这台主机」前的确认（里面有在这边起的会话还在跑）。
    @State private var closeFlow = MTabCloseFlow()
    /// 菜单里点了「离开后继续运行」，系统没让。
    @State private var keepAliveRefused = false
    /// 当前主机在窄屏上露着详情、列表让开了（`CodeDetailCoversList`）：导航栏、底部标签栏一起收起。
    @State private var detailCoversList = false

    /// Code 页在屏上：底部标签选在 Code、工作区没盖着。
    private var pageVisible: Bool { store.tab == .code && !store.showWorkspace }

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            if let active = workspace.activeCode {
                hostPage(active)
            } else {
                MScreen(title: "Code", embedsNavigationStack: false) {
                    CodeHostPicker(hosts: hosts, onPick: open)
                        .padding(.horizontal, 16)
                }
            }
        }
        .sheet(isPresented: $store.codeHostPickerShown) { otherHostSheet.mSheetContentMargins() }
        .alert(actionError?.title ?? "", item: $actionError) { _ in
            Button("好", role: .cancel) { actionError = nil }
        } message: { error in
            Text(verbatim: error.message)
        }
    }

    // MARK: - 一台主机

    private func hostPage(_ active: ClaudeHistoryTab) -> some View {
        ZStack {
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
        .onPreferenceChange(CodeDetailCoversList.self) { covers in detailCoversList = covers }
        // 铺到状态栏、导航栏后面：不铺就透出系统的底（深色是纯黑），和下面的列表、记录分成两截。
        .background { M.surface.ignoresSafeArea() }
        .navigationTitle(Text(verbatim: active.displayHostName))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { hostMenu(active) }
        }
        .toolbarVisibility(detailCoversList ? .hidden : .automatic, for: .navigationBar, .tabBar)
        .animation(.easeOut(duration: 0.2), value: detailCoversList)
    }

    /// 页头的主机切换：已开的主机（当前那台打勾）、「其他主机…」、「关闭这台主机」。
    private func hostMenu(_ active: ClaudeHistoryTab) -> some View {
        MMenu {
            ForEach(workspace.codes) { code in
                Button { workspace.activateCode(code.id) } label: {
                    Label {
                        Text(verbatim: code.displayHostName)
                    } icon: {
                        Image(systemName: code.id == active.id ? "checkmark" : MGlyph.symbol(code.remoteMac != nil ? "mac" : "server"))
                    }
                }
            }
            Divider()
            // 同工作区标签条长按菜单里那一项（同一份逻辑）：这台主机里有会话在跑才给。
            TerminalKeepAliveMenuItem(keepAlive: activityCenter?.keepAlive, hasTerminals: active.offersKeepAlive,
                                      onRefused: { keepAliveRefused = true })
            Button { store.codeHostPickerShown = true } label: {
                Label("其他主机…", systemImage: MGlyph.symbol("plus"))
            }
            Button(role: .destructive) { requestClose(active) } label: {
                Label("关闭这台主机", systemImage: MGlyph.symbol("x"))
            }
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: active.displayHostName)
                    .font(M.sans(16, weight: .semibold, upTo: M.barTextLimit))
                    .foregroundStyle(M.text)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(M.text3)
            }
            .frame(minHeight: M.minTarget)
            .contentShape(Rectangle())
        }
        .terminalKeepAliveRefusedAlert(isPresented: $keepAliveRefused)
        .accessibilityLabel(Text("切换主机"))
        .accessibilityValue(Text(verbatim: active.displayHostName))
        // 挂在页头的按钮上：宽屏下确认框从这里弹出。
        .modifier(TabCloseDialog(tabID: active.id, prompt: $closeFlow.pending, busyActionTitle: "关闭这台主机") { _ in
            workspace.closeCodeByUser(active.id)
        })
    }

    /// 「关闭这台主机」：里面有在这边起的会话还在跑就先问（同关终端标签页），镜像那台 Mac 的不问（关掉只断开镜像）。
    private func requestClose(_ code: ClaudeHistoryTab) {
        closeFlow.request(code: code) { id in workspace.closeCodeByUser(id) }
    }

    // MARK: - 选主机

    private func open(_ code: ClaudeHistoryTab) {
        store.codeHostPickerShown = false
        workspace.openHistory(code)
    }

    /// 「其他主机…」：选一台主机（或一台配对过的 Mac）。
    private var otherHostSheet: some View {
        NavigationStack {
            ScrollView {
                CodeHostPicker(hosts: hosts, onPick: open)
                    .padding(16)
            }
            .background(M.canvas)
            .navigationTitle(Text(verbatim: "Code"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { store.codeHostPickerShown = false } }
            }
        }
        .presentationDetents([.medium, .large])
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

/// 选一台主机看它的 Code：配对过的 Mac 在前，已保存的主机在后（体验主机没有）。没有一台可选时说一句。
/// Code 页还没开过主机时整页就是它，开过之后在「其他主机…」的抽屉里。
struct CodeHostPicker: View {
    let hosts: [ServerProfile]
    let onPick: (ClaudeHistoryTab) -> Void
    @Environment(RemoteMacDirectory.self) private var remoteMacs: RemoteMacDirectory?
    @Environment(\.modelContext) private var context
    @Environment(\.mAccent) private var accent

    var body: some View {
        let candidates = hosts.filter { !DemoHostProfile.isDemo($0) }
        MCardList {
            if let macs = remoteMacs {
                ForEach(macs.pairedMacs) { mac in
                    row(icon: "mac", title: mac.name, subtitle: String(localized: "本机")) {
                        onPick(ClaudeHistoryTab(pairedMac: macs.client(for: mac)))
                    }
                }
            }
            ForEach(candidates) { host in
                row(icon: "server", title: host.name, subtitle: host.displayEndpoint) {
                    onPick(ClaudeHistoryTab(server: host, directory: nil, container: context.container))
                }
            }
            if candidates.isEmpty && (remoteMacs?.pairedMacs.isEmpty ?? true) {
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
}

/// Code 的列表与详情在窄屏上只露详情（看着一份记录、一个跑着的会话、一个控制台）：Code 页据此收起导航栏和底部标签栏。
/// 由 `ClaudeHistoryBrowser` 报。宽屏并排、宽屏上收起列表都不算（底部标签栏不挡什么）。
struct CodeDetailCoversList: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}
