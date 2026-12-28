import SwiftData
import SwiftUI

/// 终端窗口的外壳：从环境里取几样东西交给 `TerminalWindowPage`，界面和接线都在那里。
struct TerminalWindowView: View {
    let windowID: TerminalWindowID?
    /// 界面画廊注入的现成模型（标签、假后端都已接好）：不恢复会话、不开新标签、不接真执行器、关时不释放。
    private let isCatalog: Bool
    private let mode: TerminalWindowContentMode
    @State private var model: TerminalWindowModel

    @Environment(\.modelContext) private var context
    @Environment(\.closeWindow) private var closeWindow
    @Environment(\.preferencesStore) private var store
    @Environment(ForwardingCoordinator.self) private var forwarding
    @Environment(TerminalSessionRegistry.self) private var registry
    @Environment(RemoteMacDirectory.self) private var remoteMacs
    @Environment(ProviderDirectory.self) private var providers: ProviderDirectory?

    /// `catalogWindow`：界面画廊注入搭好的整个窗口模型（SSH 与本机标签混排）；`catalogConfigure`：窗口模型建好之后
    /// 再往里加东西（例如配对的 Mac 的标签）。
    init(windowID: TerminalWindowID?, catalogModel: WorkspaceModel? = nil, catalogLocal: LocalShellWindowModel? = nil, catalogWindow: TerminalWindowModel? = nil,
         catalogMode: TerminalWindowContentMode = .terminal, catalogConfigure: ((TerminalWindowModel) -> Void)? = nil) {
        self.windowID = windowID
        isCatalog = catalogModel != nil || catalogLocal != nil || catalogWindow != nil || catalogConfigure != nil
        mode = catalogMode
        let model = catalogWindow ?? TerminalWindowModel(ssh: catalogModel, local: catalogLocal)
        catalogConfigure?(model)
        _model = State(initialValue: model)
    }

    var body: some View {
        AppKitHost {
            TerminalWindowPage(windowID: windowID, model: model,
                               services: WindowServices(context: context, forwarding: forwarding, registry: registry, remoteMacs: remoteMacs, providers: providers, store: store, close: { closeWindow() }),
                               isCatalog: isCatalog, mode: mode)
        }
        .windowPageFrame(minWidth: 560, minHeight: 360)
    }
}
