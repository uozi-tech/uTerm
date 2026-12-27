import UDesignKit
import SwiftUI
import SwiftData

/// 并行执行窗口：把一条快捷命令在它绑定的几台主机上同时跑。界面在 `ParallelRunPage`，执行在 `ParallelRunModel`。
struct ParallelRunWindowView: View {
    let windowID: ParallelRunWindowID?

    /// 界面画廊（`UICatalog`）注入的模型（带假执行器）。App 里恒为 nil。
    init(windowID: ParallelRunWindowID?, catalogModel: ParallelRunModel? = nil) {
        self.windowID = windowID
        _model = State(initialValue: catalogModel)
    }

    @Query private var commands: [QuickCommand]
    @Query private var profiles: [ServerProfile]
    @Query(sort: \AIProvider.sortOrder) private var providers: [AIProvider]
    @Environment(\.modelContext) private var modelContext
    @Environment(\.closeWindow) private var closeWindow

    @AppStorage(DefaultsKey.activeProviderID) private var activeProviderIDString: String = ""
    @AppStorage(DefaultsKey.agentSafety) private var agentSafetyRaw: String = AgentSafety.readAuto.rawValue

    @State private var model: ParallelRunModel?

    private var command: QuickCommand? {
        guard let id = windowID?.commandID else { return nil }
        return commands.first { $0.id == id }
    }

    /// 命令绑定且仍可执行（剔除 sftpOnly）的目标，按 serverIDs 顺序。
    private var targets: [ServerProfile] {
        guard let command else { return [] }
        return command.serverIDs
            .compactMap { id in profiles.first { $0.id == id } }
            .filter { !$0.sftpOnly }
    }

    var body: some View {
        content
            .frame(minWidth: 760, minHeight: 540)
            .ignoresSafeArea(.container, edges: .top)
            .background(UD.bg)
            .background { WorkspaceWindowChrome(serverName: chromeTitle) }
            .task(id: windowID?.commandID) { buildModelIfNeeded() }
            // 新 Mac 第一次启动时 CloudKit 还在导入，命令 / 主机晚到：到了再建，不然一直停在「没有可执行的目标主机」。
            .onChange(of: targets.map(\.id)) { buildModelIfNeeded() }
    }

    private var chromeTitle: String {
        ServerChromeTitle.parallelRunWindowTitle(commandName: command?.name)
    }

    @ViewBuilder
    private var content: some View {
        if let model {
            AppKitHost { ParallelRunPage(model: model, onClose: { closeWindow() }) }.id(ObjectIdentifier(model))
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        AppKitHost {
            UDDialogStack.group([
                WindowTitleBarView(title: String(localized: "并行执行"), fill: UDNSColor.panel).pinned(height: WindowTitleBarView.height),
                EmptyStateView(symbol: windowID == nil ? "clock" : "exclamationmark.triangle", title: placeholderText),
            ], spacing: 0)
        }
        .id(placeholderText)
    }

    private var placeholderText: String {
        if windowID == nil { return String(localized: "正在恢复…") }
        if command == nil { return String(localized: "命令已删除") }
        return String(localized: "没有可执行的目标主机")
    }

    // MARK: - 构建模型

    private func buildModelIfNeeded() {
        guard model == nil, let command, !targets.isEmpty else { return }
        let store = QuickCommandStore(context: modelContext)
        let m = ParallelRunModel(commandID: command.id,
                                 commandName: command.name,
                                 command: command.command,
                                 intent: command.intent,
                                 aiAssisted: command.aiAssisted,
                                 targets: targets,
                                 doctor: command.aiAssisted ? makeDoctor() : nil,
                                 approval: .safety(AgentSafety(rawValue: agentSafetyRaw) ?? .readAuto),
                                 hostLabel: "macOS 原生 SSH 终端",
                                 store: store,
                                 container: modelContext.container)
        model = m
        m.start()
    }

    /// 按当前活动 provider 造模型后端（与 iOS 共用 `ParallelAIDoctor.make`）；
    /// 缺 provider / key / 地址 / 模型则返回 nil（退回模板叙述）。
    private func makeDoctor() -> ParallelAIDoctor? {
        ParallelAIDoctor.make(providers: providers,
                              activeProviderID: UUID(uuidString: activeProviderIDString))
    }
}
