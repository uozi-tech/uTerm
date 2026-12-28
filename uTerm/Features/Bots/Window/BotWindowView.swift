import AppKit
import SwiftUI
import UDesignKit
import UPaneGroups

/// bot 窗口：只有一扇，里面整块是这台 Mac 上的 bot，没有标签条。模型是 `.bots` 角色的 `TerminalWindowModel`
///（`TerminalWindowModel+Bots`），路由见 `BotWindowRouter`。
///
/// 自绘标题栏只写「Bot」（纯展示，不挡拖动与双击）。关窗口不影响 bot：它由 `agentd` 跑着。
struct BotWindowView: View {
    let windowID: BotWindowID?

    @State private var model: TerminalWindowModel
    @State private var didOpen = false
    private let isCatalog: Bool

    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.dismiss) private var dismiss
    @Environment(TerminalSessionRegistry.self) private var registry

    /// 最小要放得下侧栏加右边的对话。
    static let minimumWidth = CodeTabModel.defaultSidebarWidth + CodeTabLayout.minimumDetailWidth + 40
    static let minimumHeight = 420.0
    /// 「Bot」是名字，各语言都不翻译。
    static let title = "Bot"

    /// `catalogModel`：界面画廊注入搭好的模型（窗格、假后端都已接好）：不登记、关时不释放。
    init(windowID: BotWindowID?, catalogModel: TerminalWindowModel? = nil) {
        self.windowID = windowID
        isCatalog = catalogModel != nil
        _model = State(initialValue: catalogModel ?? TerminalWindowModel(role: .bots))
        if isCatalog { _didOpen = State(initialValue: true) }
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .udCard()
                .padding(.horizontal, UD.Layout.cardInset)
                .padding(.bottom, UD.Layout.cardInset)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(UD.pageBg)
        .uPaneSharedDragState(TerminalTabDrag.state)
        .frame(minWidth: Self.minimumWidth, minHeight: Self.minimumHeight)
        .modifier(BotWindowChromeBindings(model: model, windowID: windowID, isCatalog: isCatalog))
        .task { open() }
        .onChange(of: controlActiveState, initial: true) { _, state in
            guard let windowID, !isCatalog else { return }
            registry.setKeyWindow(windowID: windowID.id, isKey: state == .key)
            if state == .key { LocalShellWindowRouter.shared.markActive(windowID: windowID.id) }
        }
        .onChange(of: model.focusedSessionID) { _, _ in model.syncFocus() }
        // 窗格没了（关窗口之外不会发生）就关窗口。
        .onChange(of: model.isEmpty) { _, empty in
            if empty, didOpen, !isCatalog { dismiss() }
        }
        .onDisappear {
            guard !isCatalog, let windowID else { return }
            BotWindowRouter.shared.unregister(windowID: windowID.id)
            model.dispose(registry: registry, windowID: windowID.id)
        }
    }

    private var titleBar: some View {
        Text(verbatim: Self.title)
            .font(UD.mono(13))
            .windowTitleForeground()
            .allowsHitTesting(false)
            .frame(height: 38)
            .frame(maxWidth: .infinity)
            .background { WindowDragHandle(fill: WS.canvasNSColor) }
    }

    @ViewBuilder
    private var content: some View {
        if model.botPaneID != nil {
            LocalShellTerminalArea(model: model.local)
        } else {
            RemoteMacProgressView(text: String(localized: "正在打开…"))
        }
    }

    /// 仅首次：接进注册表，开出窗格，登记进路由，做等着它的那些事。
    private func open() {
        guard !didOpen else { return }
        guard let windowID else {
            // 系统恢复的空窗口（值还没到就关）。
            dismiss()
            return
        }
        didOpen = true
        model.attach(registry: registry, windowID: windowID.id)
        model.openBots()
        for step in BotWindowRouter.shared.register(windowID: windowID.id, window: model.hostWindow, model: model) { step(model) }
    }
}

/// bot 窗口外壳的接线（自绘标题栏、⌘W、关窗前存文件、路由登记、窗口标题）。同终端窗口的 `TerminalWindowChromeBindings`，
/// 只是不登记成「开标签」的落点。
private struct BotWindowChromeBindings: ViewModifier {
    let model: TerminalWindowModel
    let windowID: BotWindowID?
    let isCatalog: Bool

    func body(content: Content) -> some View {
        content
            .background(WorkspaceWindowChrome(serverName: "", background: WS.canvasNSColor))
            .background(WindowTitleBinding(title: BotWindowView.title))
            .background(WorkspaceCloseShortcutInstaller { window in
                model.handleCloseShortcut(window: window) { window.performClose(nil) }
            })
            .background(HeldWindowTrackerBinding(tracker: model.local.windowTracker))
            // 关窗前先存旁边文件格里改了没存的。
            .background(EditorWindowCloseGuardInstaller(models: { [model.local.filePreviewModel] }))
            .background(HostWindowProbe { [weak model] window in
                model?.hostWindow = window
                if let windowID, !isCatalog { BotWindowRouter.shared.update(windowID: windowID.id, window: window) }
            })
            .background {
                // 新开的本机 shell 不送进来。
                if let windowID, !isCatalog {
                    LocalShellWindowRouterBinding(windowID: windowID.id, model: model.local, acceptsNewTabs: false)
                }
            }
    }
}
