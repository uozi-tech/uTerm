import UDesignKit
import UPaneGroups
import AppKit
import SwiftUI
import SwiftData

/// 一个 SFTP 独立窗口：绑定单台服务器（由 `SFTPWindowID` 指定）。纯文件浏览，
/// 无终端 / 无 Agent。复用 `FileBrowserModel` 作为 SFTP 引擎。
///
/// 视觉：自绘扁平窗口，外观随主题（`WorkspaceWindowChrome` 透明标题栏 + full-size content + 去玻璃），
/// **不出现任何系统 Liquid Glass**。标签条在标题栏里，同终端窗口（`TerminalWindowTabBar`，同浏览器）：红绿灯右边
/// 一条标签条、「＋」紧跟最后一个标签，右端是主机与连接状态。
struct SFTPWindowView: View {
    let windowID: SFTPWindowID?

    @Query private var profiles: [ServerProfile]
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    /// 该窗口的所有 SFTP 标签 —— 每个标签 = 一个独立 `FileBrowserModel`（独立路径历史 /
    /// 选中 / 排序 / 检视器宽度）。全部挂载、按激活态显隐以保留各自状态（对齐设计稿
    /// `pages/sftp.jsx`）。同一窗口的标签共用一台服务器（由 `SFTPWindowID` 指定）。
    @State private var tabs: [SFTPBrowserTab]
    /// 标签的先后与当前标签（标题栏的标签条画它，拖动排序改它）。
    @State private var strip = TerminalTabStrip()
    /// 标签条的身份（拖拽状态按它认「同一条标签条」）。
    @State private var stripID = UUID()
    /// 界面画廊注入的现成标签（假 SFTP 已接好）：不去连主机，关窗时也不释放。
    private let isCatalog: Bool

    init(windowID: SFTPWindowID?, catalogTabs: [SFTPBrowserTab]? = nil) {
        self.windowID = windowID
        self.isCatalog = catalogTabs != nil
        let tabs = catalogTabs ?? [SFTPBrowserTab()]
        _tabs = State(initialValue: tabs)
        let strip = TerminalTabStrip()
        for tab in tabs { strip.append(tab.id) }
        _strip = State(initialValue: strip)
    }

    private var server: ServerProfile? {
        guard let id = windowID?.serverID else { return nil }
        return profiles.first { $0.id == id }
    }

    /// 当前标签 id（标签条上当前的那个，失效时回落到第一个）。
    private var effectiveActiveID: UUID? { strip.activeID ?? strip.order.first }
    /// 激活标签的 model —— 供标题栏状态胶囊读取当前连接状态。
    private var activeModel: FileBrowserModel? { activeTab?.model }
    private var activeTab: SFTPBrowserTab? {
        tabs.first { $0.id == effectiveActiveID } ?? tabs.first
    }

    var body: some View {
        content
            .frame(minWidth: 900, minHeight: 560)
            // 不要开屏自动聚焦路径栏的搜索框：连接中窗口里只有这一个文本框，macOS 会在窗口
            // 成为 key 时把焦点自动交给它（实机反馈「连接中搜索框自动 focus」）。
            .disablesInitialAutoFocus()
            .onDisappear { if !isCatalog { disposeAll() } }
    }

    @ViewBuilder
    private var content: some View {
        if windowID != nil, let server {
            sftpBody(server: server)
        } else {
            placeholder(windowID == nil ? String(localized: "正在恢复…") : String(localized: "主机已删除"),
                        systemImage: windowID == nil ? "clock" : "server.rack")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .top)
                .background(UD.bg)
                .background { WorkspaceWindowChrome(serverName: "SFTP") }
        }
    }

    /// 主体：自绘标题栏 + 浏览器。窗口 chrome / 去顶部安全区 / 深色 / 连接钩子都挂在
    /// 这个**稳定的 VStack** 上（而非外层 Group）—— 否则 `.ignoresSafeArea(.top)` 不能
    /// 把自绘标题栏顶进系统标题栏区，macOS 会继续在上面画自带（Liquid Glass）标题栏，
    /// 把自绘 header 整条盖住（即之前「header 被遮挡」的根因）。与 WorkspaceWindowView
    /// 的结构保持一致。
    @ViewBuilder
    private func sftpBody(server: ServerProfile) -> some View {
        let chromeTitle = ServerChromeTitle.serverTitle(serverName: server.name, groupName: server.group)
        VStack(spacing: 0) {
            TerminalWindowTabBar(
                windowID: stripID,
                strip: strip,
                descriptor: { id in descriptor(id, serverHost: server.host) },
                onRequestCloseTab: { closeTab($0) },
                newTab: {
                    WSIconButton(systemName: "plus", help: String(localized: "新建 SFTP 标签页")) { newTab() }
                        .accessibilityLabel(Text("新建 SFTP 标签页"))
                },
                trailing: {
                    SFTPTitleInfo(server: server, serverTitle: chromeTitle, state: activeModel?.state ?? .idle)
                },
                tabMenu: { id in
                    Button { NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(tab(id)?.model.currentPath ?? "", forType: .string)
                    } label: {
                        Label("拷贝路径", systemImage: "doc.on.clipboard")
                    }
                    Divider()
                    Button { closeTab(id) } label: { Label("关闭标签页", systemImage: "xmark") }
                })
            // 全部标签同时挂载、按激活态显隐 —— 各浏览器保留自己的导航 / 选中 / 检视器宽度
            // @State；切换标签不重建 model（对齐设计稿「全部挂载 + 显隐」实现）。
            // 分区方案 v3：浏览器整体是一张内容卡（距窗口左右 / 下 8pt），标签条在画布上。
            // 同一时刻只露一个标签，卡外框套在 ZStack 上一份即可。
            ZStack {
                ForEach(tabs) { tab in
                    SFTPBrowserContainer(
                        tab: tab, server: server, connects: !isCatalog,
                        openWorkspace: { openWorkspace(for: server) },
                        openTerminal: { openTerminal(for: server) })
                        .opacity(tab.id == effectiveActiveID ? 1 : 0)
                        .allowsHitTesting(tab.id == effectiveActiveID)
                        .zIndex(tab.id == effectiveActiveID ? 1 : 0)
                }
            }
            .udCard()
            .padding(.horizontal, UD.Layout.cardInset)
            .padding(.bottom, UD.Layout.cardInset)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(UD.pageBg)
        // 「打开」的 toast / 同步芯片跟着活动标签；关窗时检查所有标签没上传的改动。
        .modifier(OptionalExternalOpenBinding(tab: activeTab, allTabs: tabs))
        .background {
            WorkspaceWindowChrome(
                serverName: ServerChromeTitle.sftpWindowTitle(serverName: server.name,
                                                             groupName: server.group),
                background: WS.canvasNSColor)
        }
    }

    private func tab(_ id: UUID) -> SFTPBrowserTab? { tabs.first { $0.id == id } }

    /// 标签的样子：文件夹图标 + 当前目录名（根目录回退主机名，好区分各标签），悬停是完整路径。
    private func descriptor(_ id: UUID, serverHost: String) -> UPaneTabDescriptor {
        guard let tab = tab(id) else { return UPaneTabDescriptor(title: "") }
        let path = tab.model.currentPath
        let title = path.split(separator: "/").last.map(String.init) ?? serverHost
        return UPaneTabDescriptor(title: title, icon: .system("folder"), help: path.isEmpty ? serverHost : path)
    }

    private func placeholder(_ title: String, systemImage: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 30)).foregroundStyle(UD.text3)
            Text(title).font(.system(size: 14)).foregroundStyle(UD.text2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openWorkspace(for server: ServerProfile) {
        openWindow(value: WorkspaceWindowID(serverID: server.id))
    }

    /// 终端窗口（只有终端 ⇄ Agent，无 SFTP 侧栏 / 预览）：有终端窗口就作为新标签送进去，
    /// 没有才新开一个。
    private func openTerminal(for server: ServerProfile) {
        if TerminalWindowRouter.shared.openInExistingWindow(serverID: server.id) { return }
        openWindow(value: TerminalWindowID(id: UUID(), serverID: server.id))
    }

    // MARK: - 标签管理

    /// 新建标签 —— 追加一个独立 `FileBrowserModel` 并激活。连接 / host-key sheet 由
    /// `SFTPBrowserContainer` 挂载时按 tab.id 自启。
    private func newTab() {
        let tab = SFTPBrowserTab()
        tabs.append(tab)
        strip.insert(tab.id, after: strip.activeID)
        strip.activeID = tab.id
    }

    /// 关闭标签：释放其 model，激活相邻标签。关闭最后一个标签 = 关窗（不留空窗口）。
    private func closeTab(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        if tabs.count <= 1 { closeWindow(); return }
        ExternalEditCloseGuard.confirmThenClose([tabs[idx].externalOpen]) {
            removeTab(id)
        }
    }

    /// 关掉的是当前标签时切到它右边那个（没有就左边），同浏览器（`TerminalTabStrip.remove`）。
    private func removeTab(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].externalOpen.dispose()
        tabs[idx].model.dispose()
        tabs.remove(at: idx)
        strip.remove(id)
    }

    /// 关最后一个标签：不走 `windowShouldClose`，自己先问一遍
    /// 没上传的外部编辑改动。
    private func closeWindow() {
        ExternalEditCloseGuard.confirmThenClose(tabs.map(\.externalOpen)) {
            disposeAll()
            dismiss()
        }
    }

    private func disposeAll() {
        for tab in tabs {
            tab.externalOpen.dispose()
            tab.model.dispose()
        }
    }
}

// MARK: - 标签数据 / 容器

/// 一个 SFTP 标签：持有该标签独立的 `FileBrowserModel`（引用类型，跨重渲染存活）。
struct SFTPBrowserTab: Identifiable {
    let id = UUID()
    let model: FileBrowserModel
    /// 本标签的「打开」（下载到本地交外部应用、保存自动回传；数据库交 uTable）。
    let externalOpen: ExternalOpenCoordinator

    init(model: FileBrowserModel = FileBrowserModel()) {
        self.model = model
        self.externalOpen = ExternalOpenCoordinator(
            provider: { [weak model] in model?.sftpProvider },
            host: { [weak model] in model?.connectedHost })
    }
}

/// 活动标签还没定下来（理论上不会，标签至少一个）时不挂。
private struct OptionalExternalOpenBinding: ViewModifier {
    let tab: SFTPBrowserTab?
    let allTabs: [SFTPBrowserTab]

    func body(content: Content) -> some View {
        if let tab {
            content.modifier(ExternalOpenWindowBinding(
                coordinator: tab.externalOpen,
                fileBrowserModel: tab.model,
                allCoordinators: { allTabs.map(\.externalOpen) }))
        } else {
            content
        }
    }
}

/// 单个标签的浏览器容器：挂 host-key sheet + 按 tab.id 自启连接。所有标签同时挂载，
/// 各标签的连接随其创建建立、随窗口关闭统一释放。
private struct SFTPBrowserContainer: View {
    let tab: SFTPBrowserTab
    let server: ServerProfile
    /// 画廊里标签已经接好假 SFTP，不连。
    var connects = true
    let openWorkspace: () -> Void
    let openTerminal: () -> Void
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        SFTPBrowserView(model: tab.model, externalOpen: tab.externalOpen,
                        server: server, openWorkspace: openWorkspace,
                        openTerminal: openTerminal)
            .hostKeySheet(tab.model.hostKeyRelay)
            .task(id: tab.id) {
                guard connects else { return }
                await tab.model.connect(profile: server, modelContainer: modelContext.container)
            }
    }
}

// MARK: - 标题栏右端

/// 标题栏右端：主机名 · `user@host`(mono) · 连接状态胶囊（跟着当前标签）。纯展示，不参与命中测试：
/// 否则会截走标题栏空白处的双击（缩放）/ 拖动（见 `WindowDragHandle`）。
struct SFTPTitleInfo: View {
    let server: ServerProfile
    let serverTitle: String
    let state: FileBrowserModel.State

    var body: some View {
        HStack(spacing: 9) {
            Text(serverTitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(UD.text2)
                .lineLimit(1)
                .truncationMode(.tail)
            Text("\(server.username)@\(server.host)")
                .font(UD.mono(12))
                .foregroundStyle(UD.text3)
                .lineLimit(1)
                .truncationMode(.middle)
            SFTPStatusPill(state: state)
        }
        .allowsHitTesting(false)
    }
}

/// 标题栏连接状态胶囊：圆点（连接时脉冲）+ 文案，外裹细描边 capsule。映射
/// `FileBrowserModel.State`。
///
/// 脉冲走 CA 驱动的 `PulseDot`，不再用 SwiftUI `.repeatForever` —— 后者会把整个窗口
/// 钉在每帧重绘上（详见 `PulseDot` 的注释）。同时省掉了原来的 `@State pulse` +
/// `onAppear` / `onChange` 启动仪式：`pulse:` 直接由 `state` 推导，连上就动、断开就停。
struct SFTPStatusPill: View {
    let state: FileBrowserModel.State

    private var info: (text: String, color: Color) {
        switch state {
        case .browsing:          return (String(localized: "已连接"), UD.success)
        case .connecting, .idle: return (String(localized: "连接中"), UD.warning)
        case .failed:            return (String(localized: "连接失败"), UD.danger)
        }
    }

    private var isBrowsing: Bool {
        if case .browsing = state { return true }
        return false
    }

    var body: some View {
        let i = info
        return HStack(spacing: 6) {
            PulseDot(
                color: i.color,
                coreSize: 7,
                haloSize: 9,
                // 雷达式：单向扩散到 1.8× 后瞬回，不往复（与原实现一致）。
                scale: 1...1.8,
                peakOpacity: 0.35,
                duration: 1.4,
                autoreverses: false,
                pulse: isBrowsing
            )
            Text(i.text)
                .font(.system(size: 11))
                .foregroundStyle(UD.text2)
        }
        .padding(.leading, 7).padding(.trailing, 8).padding(.vertical, 2)
        .background { Capsule().fill(UD.fillFaint) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("连接状态")
        .accessibilityValue(i.text)
    }
}
