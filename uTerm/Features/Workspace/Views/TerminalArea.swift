import UDesignKit
import UPaneGroups
import UPaneTree
import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// 终端区的内容：当前标签的分屏树（`TerminalTabsArea`，一格一个窗格）。标签条另画（`TerminalAreaTabBar`）：
/// 终端窗口画在标题栏里，工作区窗口画在终端区卡片的顶上。
///
/// 分屏树摊平定位、按下即激活的 NSEvent 探针、拖放与投放高亮，全部在组件里（uAppKit `UPaneGroups`）。
struct TerminalArea: View {
    /// 新建标签 / 空态按钮默认连的那台：SSH 主机，或 Provider 的目标（编号是 `ProviderHostID`）。
    struct Host: Equatable {
        let id: UUID
        let name: String
    }

    let workspace: WorkspaceModel
    /// 工作区窗口是它绑定的那台；终端窗口是活动标签那台。
    let host: Host
    /// 标签条的「＋」是否能挑**别的**主机开新标签。终端窗口的标签可连不同主机；工作区窗口
    /// 的 SFTP 侧栏 / 预览 / Agent 都绑在一台服务器上，保持只开同一台。
    var allowsOtherHosts = false

    init(workspace: WorkspaceModel, host: Host, allowsOtherHosts: Bool = false) {
        self.workspace = workspace
        self.host = host
        self.allowsOtherHosts = allowsOtherHosts
    }

    init(workspace: WorkspaceModel, server: ServerProfile, allowsOtherHosts: Bool = false) {
        self.init(workspace: workspace, host: Host(id: server.id, name: server.name), allowsOtherHosts: allowsOtherHosts)
    }

    @Environment(\.colorScheme) private var appColorScheme
    @Environment(\.modelContext) private var modelContext
    @Query private var profiles: [ServerProfile]

    private var terminalAreaBG: Color {
        Color(nsColor: TerminalColorScheme.resolve(dark: appColorScheme == .dark).backgroundColor)
    }

    var body: some View {
        // **服务器配置在区域这一层解析一次、捕获进闭包。** 让每个面板自己在 body 里
        // 扫 `@Query` 数组，就等于把所有面板挂到那个数组上——开 / 关任意一个标签都
        // 要付全体重算（设计文档 §3.1）。
        let profilesByID = Dictionary(profiles.map { ($0.id, $0) },
                                      uniquingKeysWith: { first, _ in first })
        let profileCount = profiles.count
        let background = terminalAreaBG
        TerminalTabsArea(
            tabs: workspace.terminalTabs,
            background: background,
            content: { tab, _ in
                if let code = tab.payload.codeTab {
                    codeTab(code, tabID: tab.id, serverID: tab.payload.serverProfileID,
                            profiles: profilesByID, profileCount: profileCount, background: background)
                } else {
                    paneView(tab.payload, profiles: profilesByID, profileCount: profileCount, background: background)
                        // 开在终端旁边的文件：组标签条藏着，这一格自己带关闭（`PreviewPaneClose`）。
                        .environment(\.previewPaneClose, tab.payload.fileBuffer == nil ? nil
                            : PreviewPaneClose { workspace.requestCloseTerminalTab(tab.id) })
                }
            },
            onRequestClose: { tab in
                // 组件只发「请求关闭」，真关由 app 做：前台还有程序在跑时先确认。会话的释放走模型的 `onPaneRemoved`。
                workspace.requestCloseTerminalTab(tab.id)
            },
            // Code 标签页铺满卡片：侧栏的分隔线接到底边（同本机终端窗口）。
            usesWells: { panes in panes.allSatisfy { $0.codeTab == nil } },
            // 预览标签拖进终端区的某一格 —— 组件不认识的载荷转给 app。
            foreignDropTypes: [.utermFileBufferID],
            onForeignDrop: { providers, groupID, zone in
                workspace.dropForeignPayload(providers, ontoGroup: groupID, zone: zone)
            },
            placeholder: { emptyState })
        // 区域空掉时，新会话连本窗口绑定的这台服务器。
        .task(id: host) { workspace.bindDefaultServer(id: host.id, title: host.name) }
    }

    private func paneView(_ pane: PaneModel, profiles: [UUID: ServerProfile], profileCount: Int,
                          background: Color) -> some View {
        PaneView(pane: pane,
                 profile: profiles[pane.serverProfileID],
                 profileCount: profileCount,
                 background: background,
                 onLoadMarkdownImage: { source, buffer in
                     try await workspace.filePreviewModel.loadMarkdownImage(source: source, referencedBy: buffer)
                 })
    }

    /// Code（SSH 主机的 Code 窗口里）：右边的终端就是普通的终端面板（连接中 / 失败 / 主机密钥确认都照旧）。
    private func codeTab(_ code: CodeTabModel, tabID: UUID, serverID: UUID, profiles: [UUID: ServerProfile],
                         profileCount: Int, background: Color) -> some View {
        let container = modelContext.container
        let sftpOnly = profiles[serverID]?.sftpOnly == true
        return CodeTabView(
            code: code,
            makeConnection: {
                // 列表按项目分组、一直列全部项目；几种编码工具的记录都读。主机密钥不弹确认（终端已经连过）。
                AgentHistoryConnection(preferredDirectory: code.newSessionDirectory, allowsCommands: { !sftpOnly },
                                       tools: AgentHistoryTool.allCases, followsCurrentProject: false,
                                       pinHost: { .server(serverID) },
                                       hostName: { profiles[serverID]?.installPromptName },
                                       connect: AgentHistoryAccess.server(id: serverID, container: container) { _ in })
            },
            terminal: { terminal, ended in
                codeTabTerminal(terminal, ended: ended, profiles: profiles, profileCount: profileCount,
                                background: background)
            },
            onMoveToTab: { runID in workspace.moveCodeRunToTab(runID, fromCodeTab: tabID) },
            onEndRun: { runID in TerminalCloseGuard.requestEndSession(runID, in: code) { ($0 as? PaneModel)?.session } })
        // 终端旁边开着的文件跟着右边显示的会话换，不跨会话。
        .onChange(of: code.displayedSessionID, initial: true) { _, _ in
            workspace.codeTabShowsSession(code, codePane: tabID)
        }
    }

    /// Code 右边的终端面板。
    @ViewBuilder
    private func codeTabTerminal(_ terminal: any CodeTabTerminal, ended: Bool, profiles: [UUID: ServerProfile],
                                 profileCount: Int, background: Color) -> some View {
        if let pane = terminal as? PaneModel {
            if ended {
                // 程序已经退出、留着最后的画面：只画终端本身（shell 也退出了的，面板会换成「连接已断开」那一页）。
                RemoteControlledTerminal(session: pane.session).background(background)
            } else {
                paneView(pane, profiles: profiles, profileCount: profileCount, background: background)
            }
        }
    }

    /// Code 的名字。「Code」是名字，五种语言都不翻译。
    static let codeTabBaseTitle = "Code"

    /// 带主机名的「Code · 主机」（Code 窗口的标题）。
    static func codeTabTitle(hostName: String?, showsHost: Bool) -> String {
        guard showsHost, let hostName, !hostName.isEmpty else { return codeTabBaseTitle }
        return "\(codeTabBaseTitle) · \(hostName)"
    }

    /// 一枚 chip 怎么画。**在每个 chip 自己的 body 里求值**（组件保证），所以
    /// `session.connectionState` 这个 `@Observable` 属性只让它自己那一枚 chip 失效，
    /// 不牵动整条标签条。
    ///
    /// 连接状态点的语义比旧版更准：旧 `TerminalTabBar` 取的是
    /// `tab.focusedPane?.session`，一个标签里四个窗格连四台机器时点只反映聚焦那个；
    /// 现在每枚 chip 用**它自己**那条会话。
    ///
    /// 终端标签不放图标：终端是常态，图标只是噪音。连接和程序状态都由这一个圆点说，文字在悬停提示里。
    ///
    /// 标题读 `session.shellTitle`，同样只让这一枚失效。不能走 `UPaneTab.customTitle`：
    /// 那是组树里的状态，写一次整个区域都跟着失效，而程序可能每秒改很多次标题。
    static func descriptor(for tab: TerminalTab, profiles: [UUID: ServerProfile],
                           showsHost: Bool = false) -> UPaneTabDescriptor {
        let pane = tab.payload
        if let code = pane.codeTab {
            // Code 窗口不画标签条，这一枚只在窗口标题之类的地方用到名字。
            let hostName = profiles[pane.serverProfileID]?.name ?? code.hostName
            return UPaneTabDescriptor(title: codeTabTitle(hostName: hostName, showsHost: showsHost), leadingDot: UD.success)
        }
        if let buffer = pane.fileBuffer {
            return UPaneTabDescriptor(title: buffer.displayName,
                                      icon: .system("doc.text"),
                                      isDirty: buffer.isDirty)
        }
        let name = pane.tabTitle ?? profiles[pane.serverProfileID]?.name
            ?? String(localized: "终端", comment: "终端标签页的默认标题")
        let shellTitle = pane.session.shellTitle
        let display = ConnectionStatusDisplay(state: pane.session.connectionState)
        let context = "\(name) · \(display.label)"
        let status = pane.session.programStatus
        let baseHelp = shellTitle.map { "\($0)\n\(context)" } ?? context
        return UPaneTabDescriptor(title: shellTitle.map(clippedTabTitle) ?? name,
                                  leadingDot: status?.tabDot ?? display.tint.color,
                                  help: status.map { "\($0.tabHelp)\n\(baseHelp)" } ?? baseHelp)
    }

    /// 右键「拷贝标题」拷的那一串：程序设的标题拷**完整的**（标签上显示的是截短的），
    /// 没设就拷标签上那个名字。
    static func copyableTitle(for tab: TerminalTab, profiles: [UUID: ServerProfile]) -> String {
        let pane = tab.payload
        if let buffer = pane.fileBuffer { return buffer.displayName }
        if let code = pane.codeTab {
            return codeTabTitle(hostName: profiles[pane.serverProfileID]?.name ?? code.hostName, showsHost: true)
        }
        return pane.session.shellTitle ?? pane.tabTitle ?? profiles[pane.serverProfileID]?.name ?? String(localized: "终端")
    }

    /// 见 `TerminalTitle.clippedForTab`（两端共用）。
    static func clippedTabTitle(_ title: String) -> String { TerminalTitle.clippedForTab(title) }

    /// 终端区的空态（一个标签都没有）。
    ///
    /// 空间不够时逐级退化（图标 → 文案），按钮留到最后；`minHeight: 0` 让它肯被压扁，
    /// 否则组外壳装不下会整体居中溢出、把标签条顶出终端区上沿（同 `EmptyBody`）。
    private var emptyState: some View {
        ViewThatFits(in: .vertical) {
            emptyStateStack(showsIcon: true, showsText: true)
            emptyStateStack(showsIcon: false, showsText: true)
            emptyStateStack(showsIcon: false, showsText: false)
            Color.clear.frame(height: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .clipped()
        .background(terminalAreaBG)
    }

    private func emptyStateStack(showsIcon: Bool, showsText: Bool) -> some View {
        VStack(spacing: 8) {
            if showsIcon {
                Image(systemName: "terminal")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(UD.text3)
            }
            if showsText {
                Text("没有打开的终端标签页")
                    .font(.callout)
                    .foregroundStyle(UD.text2)
            }
            UDButton(title: String(localized: "新建终端标签页"), systemImage: "plus") {
                workspace.openServer(profileID: host.id, title: host.name)
            }
        }
    }
}

/// 工作区窗口终端区卡片顶上的标签条：每个标签取它活动窗格的样子；后面是「＋」（点一下开同一台主机，按住出「打开 Code」），
/// 右端是分屏按钮。终端窗口的标签条在标题栏里，见 `TerminalWindowTitleBar`。
struct TerminalAreaTabBar: View {
    let windowID: UUID
    let workspace: WorkspaceModel
    /// 新建标签连的主机：工作区窗口绑定的那台（侧栏 / 预览 / Agent 都绑在它上面）。
    let server: ServerProfile

    @Query private var profiles: [ServerProfile]

    var body: some View {
        let profilesByID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        TerminalWindowTabBar(
            placement: .card,
            windowID: windowID,
            strip: workspace.terminalTabs.strip,
            descriptor: { id in
                workspace.terminalTabs.stripDescriptor(id) { TerminalArea.descriptor(for: $0, profiles: profilesByID) }
                    ?? UPaneTabDescriptor(title: "")
            },
            onRequestCloseTab: { workspace.requestCloseWindowTab($0) },
            newTab: {
                // 点一下开同一台；按住出「打开 Code」。
                Menu {
                    Button { openCode() } label: {
                        Label(CodeTabButton.title, systemImage: CodeTabButton.icon)
                    }
                } label: {
                    Image(systemName: "plus")
                } primaryAction: {
                    workspace.openServer(profileID: server.id, title: server.name)
                }
                .terminalNewTabMenuStyle(help: "新建终端标签页（⌘T）· 按住打开 Code")
            },
            trailing: {
                WSIconButton(systemName: CodeTabButton.icon, help: CodeTabButton.title) { openCode() }
                WSIconButton(systemName: "rectangle.split.2x1", help: String(localized: "向右分屏")) {
                    workspace.splitActivePane(direction: .horizontal)
                }
            },
            tabMenu: { tabID in
                SSHTerminalTabMenu(workspace: workspace, windowTabID: tabID, profiles: profilesByID)
            })
    }

    /// 开当前窗格所在主机的 Code 窗口（一个窗格都没有就是本窗口绑定的那台）。
    private func openCode() {
        WorkspaceCodeEntry.open(workspace: workspace, fallback: server, profiles: profiles)
    }
}

/// SSH 标签的右键菜单：拷贝标题、历史会话…（终端标签）、关闭标签页。
struct SSHTerminalTabMenu: View {
    let workspace: WorkspaceModel
    let windowTabID: UUID
    let profiles: [UUID: ServerProfile]
    var onMoveToNewWindow: (() -> Void)? = nil

    var body: some View {
        if let tab = workspace.terminalTabs.tab(windowTabID)?.groups.activeTab {
            TerminalTabContextMenu(
                title: TerminalArea.copyableTitle(for: tab, profiles: profiles),
                onOpenClaudeHistory: claudeHistoryAction(tab),
                onMoveToNewWindow: onMoveToNewWindow,
                onClose: { workspace.requestCloseWindowTab(windowTabID) })
        }
    }

    /// 「历史会话…」：打开（已经开着就带到前台）这台主机的 Code 窗口，列表定位到这个终端所在的目录。文件标签没有。
    private func claudeHistoryAction(_ tab: TerminalTab) -> (() -> Void)? {
        let pane = tab.payload
        // Provider 的目标没有 SSH，读不了编码工具的记录。
        guard pane.isTerminal, !pane.isProviderTerminal else { return nil }
        let hostName = profiles[pane.serverProfileID]?.name ?? pane.tabTitle ?? ""
        return {
            CodeWindowRouter.shared.showCode(.server(pane.serverProfileID),
                                             directory: WorkspaceModel.codeDirectory(of: pane), hostName: hostName)
        }
    }
}

extension View {
    /// 标签条后面那个「＋」菜单的外观（终端窗口、工作区终端区、本机终端共用）。
    func terminalNewTabMenuStyle(help: LocalizedStringKey) -> some View {
        menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
            .iconButtonHover(cornerRadius: 6)
            .help(help)
            .accessibilityLabel(Text("新建终端标签页"))
    }
}

/// 终端标签的右键菜单，SSH 终端窗口与本机终端窗口共用。
///
/// 在 chip 自己的 body 里求值（组件保证），读到的标题跟着那一枚 chip 一起更新。
struct TerminalTabContextMenu: View {
    let title: String
    /// shell 当前所在的目录；不知道（SSH 会话）时不出这一项。
    var directory: String? = nil
    /// 打开这台主机上的历史会话（Claude Code、Codex 等编码工具）；nil = 不出这一项。
    var onOpenClaudeHistory: (() -> Void)? = nil
    /// 把标签拖出成新窗口；nil = 不出这一项（窗口里只有这一个标签）。
    var onMoveToNewWindow: (() -> Void)? = nil
    let onClose: () -> Void

    var body: some View {
        Button { Self.copy(title) } label: {
            Label("拷贝标题", systemImage: "doc.on.clipboard")
        }
        if let directory {
            Button { Self.copy(directory) } label: {
                Label("拷贝当前目录", systemImage: "folder")
            }
        }
        if let onOpenClaudeHistory {
            Divider()
            Button(action: onOpenClaudeHistory) {
                Label("历史会话…", systemImage: "clock.arrow.circlepath")
            }
        }
        Divider()
        if let onMoveToNewWindow {
            Button(action: onMoveToNewWindow) {
                Label("移到新窗口", systemImage: "macwindow.badge.plus")
            }
        }
        Button(action: onClose) {
            Label("关闭标签页", systemImage: "xmark")
        }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// 「打开 Code」这一项的标题与图标：「＋」菜单、命令面板、欢迎窗口共用。每台主机只有一扇 Code 窗口：
/// 还没有就新开，已经开着就带到前台，所以叫「打开」不叫「新建」。
enum CodeTabButton {
    static let icon = "chevron.left.forwardslash.chevron.right"
    static var title: String { String(localized: "打开 Code") }
}

/// 工作区窗口里「打开 Code」：开当前终端所在主机的 Code 窗口，「新会话」的目录、列表定位到那个终端的当前目录。
@MainActor
enum WorkspaceCodeEntry {
    static func open(workspace: WorkspaceModel, fallback server: ServerProfile, profiles: [ServerProfile]) {
        let front = workspace.terminalTabs.activePane?.payload
        let serverID = front?.serverProfileID ?? server.id
        let name = profiles.first { $0.id == serverID }?.name ?? server.name
        CodeWindowRouter.shared.showCode(.server(serverID), directory: front.flatMap(WorkspaceModel.codeDirectory(of:)),
                                         hostName: name)
    }
}
