import AppKit
import SwiftData
import SwiftUI
import UDesignKit
import UniformTypeIdentifiers
import UPaneGroups
import UPaneTree

/// 终端区的内容：当前标签的分屏树（`TerminalTabsAreaView`，一格一个窗格）。标签条另画（`TerminalTabBar`）：
/// 终端窗口画在标题栏里，工作区窗口画在终端区卡片的顶上。这个外壳给测试、画廊用，窗口直接用 `TerminalAreaPage`。
struct TerminalArea: View {
    /// 新建标签 / 空态按钮默认连的那台：SSH 主机，或 Provider 的目标（编号是 `ProviderHostID`）。
    struct Host: Equatable {
        let id: UUID
        let name: String
    }

    let workspace: WorkspaceModel
    let host: Host
    @Environment(\.modelContext) private var modelContext

    init(workspace: WorkspaceModel, server: ServerProfile) {
        self.workspace = workspace
        host = Host(id: server.id, name: server.name)
    }

    var body: some View {
        AppKitHost { TerminalAreaPage(workspace: workspace, host: { host }, context: TerminalPaneContext(context: modelContext, profiles: ModelQuery(modelContext))) }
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
}

final class TerminalAreaPage: SettingsSectionView {
    private let workspace: WorkspaceModel
    private let context: TerminalPaneContext

    /// - Parameter host: 工作区窗口是它绑定的那台；终端窗口是活动标签那台。
    init(workspace: WorkspaceModel, host: @escaping () -> TerminalArea.Host?, context: TerminalPaneContext) {
        self.workspace = workspace
        self.context = context
        super.init()
        fill(with: TerminalTabsAreaView(tabs: workspace.terminalTabs, content: { [weak self] tab, gate in self?.content(tab, gate) ?? NSView() },
                                        // 组件只发「请求关闭」，真关由 app 做：前台还有程序在跑时先确认。会话的释放走模型的 `onPaneRemoved`。
                                        onRequestClose: { workspace.requestCloseTerminalTab($0.id) },
                                        // Code 标签页铺满卡片：侧栏的分隔线接到底边（同本机终端窗口）。
                                        usesWells: { $0.allSatisfy { $0.codeTab == nil } },
                                        // 预览标签拖进终端区的某一格 —— 组件不认识的载荷转给 app。
                                        foreignDropTypes: [.utermFileBufferID], onForeignDrop: { workspace.dropForeignPayload($0, ontoGroup: $1, zone: $2) }, placeholder: { Self.emptyState { if let host = host() { workspace.openServer(profileID: host.id, title: host.name) } } }))
        // 区域空掉时，新会话连本窗口绑定的这台服务器。
        observe(distinct: host, apply: { if let host = $0 { workspace.bindDefaultServer(id: host.id, title: host.name) } })
    }

    private func content(_ tab: TerminalTab, _ gate: ActivePaneGate) -> NSView {
        let pane = tab.payload, id = tab.id
        if let code = pane.codeTab { return codeTab(code, tabID: id, serverID: pane.serverProfileID) }
        if let buffer = pane.fileBuffer { return FilePane.view(buffer, files: workspace.filePreviewModel) { [workspace] in workspace.requestCloseTerminalTab(id) } }
        return TerminalPanePage(pane: pane, gate: gate, context: context)
    }

    /// Code（SSH 主机的 Code 窗口里）：右边的终端就是普通的终端面板（连接中 / 失败 / 主机密钥确认都照旧）。
    private func codeTab(_ code: CodeTabModel, tabID: UUID, serverID: UUID) -> NSView {
        let context = context, workspace = workspace
        return CodeTabPage(code: code, makeConnection: {
            // 列表按项目分组、一直列全部项目；几种编码工具的记录都读。主机密钥不弹确认（终端已经连过）。
            AgentHistoryConnection(preferredDirectory: code.newSessionDirectory, allowsCommands: { context.profile(serverID)?.sftpOnly != true }, tools: AgentHistoryTool.allCases,
                                   followsCurrentProject: false, pinHost: { .server(serverID) }, hostName: { context.profile(serverID)?.installPromptName },
                                   connect: AgentHistoryAccess.server(id: serverID, container: context.context.container) { _ in })
        }, actions: CodeTabActions(terminal: { terminal, isEnded in
            guard let pane = terminal as? PaneModel else { return NSView() }
            // 程序已经退出、留着最后的画面：只画终端本身（shell 也退出了的，面板会换成「连接已断开」那一页）。
            return isEnded ? TerminalBackgroundView(TerminalSurfacePage(session: pane.session, store: context.store)) : TerminalPanePage(pane: pane, gate: nil, context: context)
        }, moveToTab: { workspace.moveCodeRunToTab($0, fromCodeTab: tabID) },
        end: { runID in TerminalCloseGuard.requestEndSession(runID, in: code) { ($0 as? PaneModel)?.session } }, consoles: nil), store: context.store, onSessionShown: { workspace.codeTabShowsSession(code, codePane: tabID) })
    }

    /// 一个标签都没有。高度不够时先不画图标，再不够连文字也不画，按钮留到最后。
    private static func emptyState(_ open: @escaping () -> Void) -> NSView {
        TerminalBackgroundView(EmptyTerminalArea(button: UDButtonView(String(localized: "新建终端标签页"), systemImage: "plus", onPress: open)))
    }

    private final class EmptyTerminalArea: NSView {
        private let icon = UDSymbolView("terminal", size: 28, weight: .light, color: UDNSColor.text3)
        private let label = UDLabel(String(localized: "没有打开的终端标签页"), color: UDNSColor.text2, lines: 1)

        init(button: NSView) {
            super.init(frame: .zero)
            clipsToBounds = true
            let stack = NSStackView(views: [icon, label, button])
            stack.orientation = .vertical
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor)])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            icon.isHidden = bounds.height < 120
            label.isHidden = bounds.height < 70
            super.layout()
        }
    }
}

/// 标签条后面那个「＋」。
@MainActor
enum NewTabButton {
    /// 点一下出菜单。
    static func menu(help: String, _ items: @escaping () -> NSMenu) -> NSView {
        let button = make(help)
        button.onPress = { [weak button] in if let button { items().popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button) } }
        return button
    }

    static func make(_ help: String, onPress: (() -> Void)? = nil) -> UDIconButtonView {
        let button = UDIconButtonView(systemImage: "plus", side: 26, accessibilityName: String(localized: "新建终端标签页"), onPress: onPress)
        button.toolTip = help
        return button
    }
}

/// 终端标签的右键菜单，SSH、本机、配对的 Mac 的标签共用。
@MainActor
enum TerminalTabMenu {
    /// - Parameters:
    ///   - directory: shell 当前所在的目录；不知道（SSH 会话）时不出这一项。
    ///   - onOpenHistory: 打开这台主机上的历史会话（Claude Code、Codex 等编码工具）；nil = 不出这一项。
    ///   - onMoveToNewWindow: 把标签拖出成新窗口；nil = 不出这一项（窗口里只有这一个标签）。
    static func make(title: String, directory: String? = nil, onOpenHistory: (() -> Void)? = nil, onMoveToNewWindow: (() -> Void)? = nil, onClose: @escaping () -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(.run(String(localized: "拷贝标题"), symbol: "doc.on.clipboard") { Pasteboard.copy(title) })
        if let directory { menu.addItem(.run(String(localized: "拷贝当前目录"), symbol: "folder") { Pasteboard.copy(directory) }) }
        if let onOpenHistory { menu.items += [.separator(), .run(String(localized: "历史会话…"), symbol: "clock.arrow.circlepath") { onOpenHistory() }] }
        menu.addItem(.separator())
        if let onMoveToNewWindow { menu.addItem(.run(String(localized: "移到新窗口"), symbol: "macwindow.badge.plus") { onMoveToNewWindow() }) }
        menu.addItem(.run(String(localized: "关闭标签页"), symbol: "xmark") { onClose() })
        return menu
    }

    static func ssh(_ workspace: WorkspaceModel, _ tabID: UUID, profiles: [UUID: ServerProfile], onMoveToNewWindow: (() -> Void)? = nil) -> NSMenu? {
        guard let tab = workspace.terminalTabs.tab(tabID)?.groups.activeTab else { return nil }
        let pane = tab.payload
        // 「历史会话…」打开这台主机的 Code 窗口，列表定位到这个终端所在的目录。文件标签没有；Provider 的目标没有 SSH，读不了记录。
        let history: (() -> Void)? = !pane.isTerminal || pane.isProviderTerminal ? nil : {
            CodeWindowRouter.shared.showCode(.server(pane.serverProfileID), directory: WorkspaceModel.codeDirectory(of: pane), hostName: profiles[pane.serverProfileID]?.name ?? pane.tabTitle ?? "")
        }
        return make(title: TerminalArea.copyableTitle(for: tab, profiles: profiles), onOpenHistory: history, onMoveToNewWindow: onMoveToNewWindow) { workspace.requestCloseWindowTab(tabID) }
    }

    static func local(_ model: LocalShellWindowModel, _ tabID: UUID, onMoveToNewWindow: (() -> Void)? = nil) -> NSMenu? {
        guard let pane = model.tabs.tab(tabID)?.groups.activeTab?.payload else { return nil }
        return make(title: pane.isTerminal ? pane.session.shellTitle ?? pane.defaultTitle : pane.defaultTitle, directory: pane.isTerminal ? pane.workingDirectory : nil,
                    onOpenHistory: pane.isTerminal ? { CodeWindowRouter.shared.showCode(.local, directory: LocalShellWindowModel.codeDirectory(pane)) } : nil,
                    onMoveToNewWindow: onMoveToNewWindow) { model.requestCloseTab(tabID) }
    }

    /// 关闭只断开，那台 Mac 上照常运行。这台 Mac 的标签整台一起搬，所以「移到新窗口」只在它只有这一个标签时给。
    static func remote(_ model: RemoteMacWindowModel, macID: String, _ tabID: UUID, onMoveToNewWindow: (() -> Void)? = nil) -> NSMenu? {
        guard let pane = model.tabs.tab(tabID)?.groups.activeTab?.payload else { return nil }
        return make(title: pane.isStatus ? model.client.macName : pane.title(in: model.client.sessions),
                    onOpenHistory: RemoteMacTabs.historyAction(for: pane, model: model, macID: macID, openWindow: AppWindowOpener()),
                    onMoveToNewWindow: model.tabs.tabs.count == 1 ? onMoveToNewWindow : nil) { model.closeTab(tabID) }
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
