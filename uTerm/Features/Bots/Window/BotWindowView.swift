import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// bot 窗口的外壳：从环境里取几样东西交给 `BotWindowPage`。
struct BotWindowView: View {
    let windowID: BotWindowID?
    private let isCatalog: Bool
    @State private var model: TerminalWindowModel

    @Environment(\.modelContext) private var context
    @Environment(\.closeWindow) private var closeWindow
    @Environment(\.preferencesStore) private var store
    @Environment(ForwardingCoordinator.self) private var forwarding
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
    }

    var body: some View {
        AppKitHost {
            BotWindowPage(windowID: windowID, model: model,
                          services: WindowServices(context: context, forwarding: forwarding, registry: registry, store: store, close: { closeWindow() }), isCatalog: isCatalog)
        }
        .windowPageFrame(minWidth: Self.minimumWidth, minHeight: Self.minimumHeight)
    }
}

/// bot 窗口：只有一扇，里面整块是这台 Mac 上的 bot，没有标签条。模型是 `.bots` 角色的 `TerminalWindowModel`
///（`TerminalWindowModel+Bots`），路由见 `BotWindowRouter`。
///
/// 自绘标题栏只写「Bot」。关窗口不影响 bot：它由 `agentd` 跑着。
final class BotWindowPage: WindowPage {
    private let windowID: BotWindowID?
    private let model: TerminalWindowModel
    private let services: WindowServices
    private let isCatalog: Bool
    private var didOpen = false

    init(windowID: BotWindowID?, model: TerminalWindowModel, services: WindowServices, isCatalog: Bool) {
        self.windowID = windowID
        self.model = model
        self.services = services
        self.isCatalog = isCatalog
        super.init()
        didOpen = isCatalog
        let content = PageSlot()
        layOut(titleBar: Self.titleBar(BotWindowView.title), content: content)
        observe(distinct: { model.botPaneID != nil }, apply: { isOpen in
            content.show(isOpen ? LocalShellAreaPage(model: model.local, store: services.store) : CenteredView(RemoteMacProgress(String(localized: "正在打开…"))))
        })
        wire([WorkspaceWindowChrome.ChromeView(background: WS.canvasNSColor),
              CloseShortcutMonitor { window in model.handleCloseShortcut(window: window) { window.performClose(nil) } },
              HeldWindowTrackerProbe(tracker: model.local.windowTracker),
              // 关窗前先存旁边文件格里改了没存的。
              EditorCloseGuardView { [model.local.filePreviewModel] },
              HostWindowProbe { [weak model] window in
                  model?.hostWindow = window
                  if let windowID, !isCatalog { BotWindowRouter.shared.update(windowID: windowID.id, window: window) }
              }])
        // 新开的本机 shell 不送进来。
        if let windowID, !isCatalog { addSubview(LocalShellWindowRouterProbe(windowID: windowID.id, model: model.local, acceptsNewTabs: false)) }
        bindTitle { BotWindowView.title }
        observe(changes: { model.focusedSessionID }, apply: { _ in model.syncFocus() })
        // 窗格没了（关窗口之外不会发生）就关窗口。
        observe(changes: { model.isEmpty }, apply: { [weak self] in if $0, self?.didOpen == true, !isCatalog { services.close() } })
    }

    /// 仅首次：接进注册表，开出窗格，登记进路由，做等着它的那些事。
    override func appeared() {
        guard !didOpen else { return }
        guard let windowID else { return services.close() }
        didOpen = true
        model.attach(registry: services.registry, windowID: windowID.id)
        model.openBots()
        for step in BotWindowRouter.shared.register(windowID: windowID.id, window: model.hostWindow, model: model) { step(model) }
    }

    override func closed() {
        guard !isCatalog, let windowID else { return }
        BotWindowRouter.shared.unregister(windowID: windowID.id)
        model.dispose(registry: services.registry, windowID: windowID.id)
    }

    override func keyChanged() {
        guard let windowID, !isCatalog else { return }
        services.registry.setKeyWindow(windowID: windowID.id, isKey: isKey)
        if isKey { LocalShellWindowRouter.shared.markActive(windowID: windowID.id) }
    }
}
