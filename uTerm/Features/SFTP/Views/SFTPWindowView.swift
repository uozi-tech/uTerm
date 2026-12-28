import AppKit
import SwiftData
import SwiftUI
import UDesignKit
import UPaneGroups

/// SFTP 窗口的外壳：从环境里取几样东西交给 `SFTPWindowPage`。
struct SFTPWindowView: View {
    let windowID: SFTPWindowID?
    /// 界面画廊注入的现成标签（假 SFTP 已接好）：不去连主机，关窗时也不释放。
    var catalogTabs: [SFTPBrowserTab]?

    @Environment(\.modelContext) private var context
    @Environment(\.closeWindow) private var closeWindow

    var body: some View {
        AppKitHost { SFTPWindowPage(windowID: windowID, context: context, catalogTabs: catalogTabs, close: { closeWindow() }) }
            .windowPageFrame(minWidth: 900, minHeight: 560)
    }
}

/// 一个 SFTP 标签：独立的 `FileBrowserModel`（路径历史、选中、排序各归各的）。
struct SFTPBrowserTab: Identifiable {
    let id = UUID()
    let model: FileBrowserModel
    /// 本标签的「打开」（下载到本地交外部应用、保存自动回传；数据库交 uTable）。
    let externalOpen: ExternalOpenCoordinator

    init(model: FileBrowserModel = FileBrowserModel()) {
        self.model = model
        externalOpen = ExternalOpenCoordinator(provider: { [weak model] in model?.sftpProvider }, host: { [weak model] in model?.connectedHost })
    }
}

/// 独立的 SFTP 窗口：绑定一台主机，只浏览文件。标签条在标题栏里，同终端窗口：红绿灯右边一条标签条、「＋」紧跟最后一个
/// 标签，右端是主机与连接状态。
final class SFTPWindowPage: WindowPage {
    @MainActor @Observable
    final class State {
        /// 每个标签各连各的，窗口关了一起释放。
        var tabs: [SFTPBrowserTab]
        init(_ tabs: [SFTPBrowserTab]) { self.tabs = tabs }
    }

    private enum Shown: Equatable { case restoring, missing, server(UUID) }

    private let windowID: SFTPWindowID?
    private let context: ModelContext
    private let isCatalog: Bool
    private let close: () -> Void
    private let state: State
    /// 标签的先后与当前标签（标题栏的标签条画它，拖动排序改它）。
    private let strip = TerminalTabStrip()
    private let profiles: ModelQuery<ServerProfile>
    private let openWindow = AppWindowOpener()

    init(windowID: SFTPWindowID?, context: ModelContext, catalogTabs: [SFTPBrowserTab]?, close: @escaping () -> Void) {
        self.windowID = windowID
        self.context = context
        self.close = close
        isCatalog = catalogTabs != nil
        state = State(catalogTabs ?? [SFTPBrowserTab()])
        profiles = ModelQuery(context)
        super.init()
        for tab in state.tabs { strip.append(tab.id) }
        let slot = PageSlot(), state = state
        fill(with: slot)
        observe(distinct: { [weak self] in self?.shown ?? .restoring }, apply: { [weak self] in slot.show(self?.view($0)) })
        // 「打开」的提示跟着当前标签；关窗时检查所有标签没上传的改动。
        fill(with: ExternalOpenLayer(target: { [weak self] in self?.activeTab.map { ExternalOpenLayer.Target(coordinator: $0.externalOpen, files: $0.model) } }, all: { state.tabs.map(\.externalOpen) }))
        wire([WorkspaceWindowChrome.ChromeView(background: WS.canvasNSColor)])
        bindTitle { [weak self] in self?.server.map { ServerChromeTitle.sftpWindowTitle(serverName: $0.name, groupName: $0.group) } ?? "SFTP" }
    }

    override func closed() { if !isCatalog { disposeAll() } }

    private var server: ServerProfile? { windowID.flatMap { id in profiles.items.first { $0.id == id.serverID } } }
    private var activeTab: SFTPBrowserTab? { strip.activeID.flatMap(tab) ?? state.tabs.first }
    private func tab(_ id: UUID) -> SFTPBrowserTab? { state.tabs.first { $0.id == id } }

    private var shown: Shown {
        if windowID == nil { return .restoring }
        return server.map { .server($0.id) } ?? .missing
    }

    private func view(_ shown: Shown) -> NSView {
        switch shown {
        case .restoring: StatusMessage.view(symbol: "clock", title: String(localized: "正在恢复…"))
        case .missing: StatusMessage.view(symbol: "server.rack", title: String(localized: "主机已删除"))
        case .server: content()
        }
    }

    // MARK: - 内容

    private func content() -> NSView {
        let page = WindowPage(), browsers = SFTPBrowserStack(state: state, active: { [weak self] in self?.activeTab?.id }) { [weak self] in self?.browser($0) ?? NSView() }
        page.layOut(titleBar: titleBar(), content: browsers)
        return page
    }

    private func titleBar() -> NSView {
        let info = SFTPTitleInfo(server: { [weak self] in self?.server }, state: { [weak self] in self?.activeTab?.model.state ?? .idle })
        let new = NewTabButton.make(String(localized: "新建 SFTP 标签页")) { [weak self] in self?.newTab() }
        new.accessibilityName = String(localized: "新建 SFTP 标签页")
        return TerminalTabBar(windowID: UUID(), strip: strip, descriptor: { [weak self] in self?.descriptor($0) ?? UPaneTabDescriptor(title: "") }, onRequestCloseTab: { [weak self] in self?.closeTab($0) },
                              newTab: new, trailing: info, tabMenu: { [weak self] id in
            let menu = NSMenu()
            menu.items = [.run(String(localized: "拷贝路径"), symbol: "doc.on.clipboard") { Pasteboard.copy(self?.tab(id)?.model.currentPath ?? "") }, .separator(),
                          .run(String(localized: "关闭标签页"), symbol: "xmark") { self?.closeTab(id) }]
            return menu
        })
    }

    /// 文件夹图标 + 当前目录名（根目录写主机名，好区分各标签），悬停是完整路径。
    private func descriptor(_ id: UUID) -> UPaneTabDescriptor {
        guard let tab = tab(id) else { return UPaneTabDescriptor(title: "") }
        let path = tab.model.currentPath, host = server?.host ?? ""
        return UPaneTabDescriptor(title: path.split(separator: "/").last.map(String.init) ?? host, icon: .system("folder"), help: path.isEmpty ? host : path)
    }

    private func browser(_ tab: SFTPBrowserTab) -> NSView {
        let openWindow = openWindow, id = windowID?.serverID
        let page = SFTPBrowserPage(model: tab.model, externalOpen: tab.externalOpen, openWorkspace: { if let id { openWindow(value: WorkspaceWindowID(serverID: id)) } },
                                   // 有终端窗口就作为新标签送进去，没有才新开一个。
                                   openTerminal: { if let id { TerminalWindowRouter.shared.openTab(serverID: id) { openWindow(value: $0) } } })
        page.addSubview(HostKeySheetPresenter(relay: tab.model.hostKeyRelay))
        if !isCatalog, let server { Task { [context] in await tab.model.connect(profile: server, modelContainer: context.container) } }
        return page
    }

    // MARK: - 标签管理

    private func newTab() {
        let tab = SFTPBrowserTab()
        state.tabs.append(tab)
        strip.insert(tab.id, after: strip.activeID)
        strip.activeID = tab.id
    }

    /// 没上传的外部编辑改动先问一遍。关最后一个标签就是关窗，不留空窗口。
    private func closeTab(_ id: UUID) {
        guard let tab = tab(id) else { return }
        if state.tabs.count <= 1 {
            ExternalEditCloseGuard.confirmThenClose([tab.externalOpen]) { [weak self] in
                self?.disposeAll()
                self?.close()
            }
            return
        }
        ExternalEditCloseGuard.confirmThenClose([tab.externalOpen]) { [weak self] in
            tab.externalOpen.dispose()
            tab.model.dispose()
            self?.state.tabs.removeAll { $0.id == id }
            // 关掉的是当前标签时切到它右边那个（没有就左边），同浏览器。
            self?.strip.remove(id)
        }
    }

    private func disposeAll() {
        for tab in state.tabs {
            tab.externalOpen.dispose()
            tab.model.dispose()
        }
    }
}

/// 全部标签的文件浏览同时挂着，只露当前那个：各自留着滚动位置、选中和详情栏宽度。
private final class SFTPBrowserStack: SettingsSectionView {
    private var pages: [UUID: NSView] = [:]

    init(state: SFTPWindowPage.State, active: @escaping () -> UUID?, make: @escaping (SFTPBrowserTab) -> NSView) {
        super.init()
        observe(distinct: { state.tabs.map(\.id) }, apply: { [weak self] ids in
            guard let self else { return }
            for (id, page) in pages where !ids.contains(id) {
                page.removeFromSuperview()
                pages[id] = nil
            }
            for tab in state.tabs where pages[tab.id] == nil {
                let page = make(tab)
                pages[tab.id] = page
                fill(with: page)
            }
            show(active())
        })
        observe(distinct: active, apply: { [weak self] in self?.show($0) })
    }

    private func show(_ active: UUID?) {
        for (id, page) in pages { page.isHidden = id != active }
    }
}

/// 标题栏右端：主机名、`user@host`、连接状态（跟着当前标签）。纯展示，鼠标穿过去，不挡拖动窗口。
private final class SFTPTitleInfo: SettingsSectionView {
    init(server: @escaping () -> ServerProfile?, state: @escaping () -> FileBrowserModel.State) {
        super.init()
        let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium), color: UDNSColor.text2, lines: 1), endpoint = UDLabel(style: UDTextStyle(size: 12, line: 16, isMonospaced: true), color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle)
        for label in [name, endpoint] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let status = StatusPill()
        fill(with: UDDialogStack.row([name, endpoint, status], spacing: 9))
        observe {
            guard let server = server() else { return }
            name.text = ServerChromeTitle.serverTitle(serverName: server.name, groupName: server.group)
            endpoint.text = "\(server.username)@\(server.host)"
            let (text, color): (String, NSColor) = switch state() {
            case .browsing: (String(localized: "已连接"), UDNSColor.success)
            case .connecting, .idle: (String(localized: "连接中"), UDNSColor.warning)
            case .failed: (String(localized: "连接失败"), UDNSColor.danger)
            }
            status.show(text, dot: color, text: UDNSColor.text2, fill: NSColor(UD.fillFaint), pulses: state() == .browsing)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
