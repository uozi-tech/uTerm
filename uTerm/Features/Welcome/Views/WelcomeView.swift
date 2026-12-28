import AppKit
import SwiftData
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers

/// Welcome 窗口的内容分区：主机列表、快捷命令库、「我的 Mac」（去控制别的 Mac），或前置 VPN。
nonisolated enum WelcomePane: Hashable, Sendable {
    case hosts
    case quickCommands
    case remoteMacs
    case providers
    case vpns
}

/// 欢迎窗口：顶上标题栏和工具栏，左边侧栏，右边按侧栏选中的那一项换。
struct WelcomeView: View {
    let startupBehaviorGate: StartupBehaviorGate
    /// 只给界面画廊（`UICatalog`）摆初始状态用；App 里走默认值。
    var initialPane = WelcomePane.hosts
    var initialSelection: UUID?

    @Environment(\.modelContext) private var context

    var body: some View {
        WelcomeContent(startupBehaviorGate: startupBehaviorGate,
                       model: { WelcomeModel(context: context, pane: initialPane, selectedID: initialSelection) })
    }
}

/// SwiftUI 只留弹窗、启动时的动作和还没迁的几页，界面本身都在各个 `NSView` 里。
private struct WelcomeContent: View {
    let startupBehaviorGate: StartupBehaviorGate
    @State private var model: WelcomeModel

    private let openWindow = AppWindowOpener()
    @Environment(\.closeWindow) private var closeWindow
    @Environment(HostKeyChallengeRelay.self) private var launchRelay
    @Environment(RemoteMacDirectory.self) private var remoteMacs
    @Environment(ProviderEnrollment.self) private var providerEnrollment: ProviderEnrollment?
    /// 画廊与测试里没有注入时不显示数量。
    @Environment(ProviderDirectory.self) private var providers: ProviderDirectory?

    @AppStorage(DefaultsKey.startupBehavior)
    private var startupBehaviorRaw: String = StartupBehavior.welcome.rawValue

    @State private var didReconcileGroups = false
    @State private var isDropTargeted = false

    init(startupBehaviorGate: StartupBehaviorGate, model: () -> WelcomeModel) {
        self.startupBehaviorGate = startupBehaviorGate
        _model = State(initialValue: model())
    }

    var body: some View {
        VStack(spacing: 0) {
            AppKitHost { WelcomeHeader(model: model) }.frame(height: WelcomeHeader.height)
            HStack(spacing: 0) {
                AppKitHost { WelcomeSidebar(model: model, providers: providers) }.frame(width: 224)
                    .overlay(alignment: .trailing) { Rectangle().fill(UD.border).frame(width: 1) }
                pane.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 720, minHeight: 480)
        // 自绘标题栏顶进系统标题栏区。整窗一个底色，区块只用 1pt 线分。
        .ignoresSafeArea(.container, edges: .top)
        .background(UD.panel)
        .background { WorkspaceWindowChrome(serverName: "uTerm", background: WS.panelNSColor) }
        .background { AppKitHost { WelcomeKeyMonitor { model.handleKey($0) } }.frame(width: 0, height: 0) }
        .disablesInitialAutoFocus()
        .background { paletteHotKey }
        .overlay { if model.palette.isPresented { AppKitHost { [palette = model.palette] in CommandPaletteOverlay(model: palette) }.ignoresSafeArea() } }
        .sheet(item: $model.formRoute) { route in
            switch route {
            case .new: ServerFormView(editing: nil)
            case .edit(let profile): ServerFormView(editing: profile)
            case .duplicate(let profile): ServerFormView(editing: nil, duplicating: profile)
            }
        }
        .sheet(item: $model.newGroupHost) { profile in
            NewGroupPromptSheet(profileName: profile.name) { name in
                model.perform(.moveToGroup(name), on: profile)
                model.newGroupHost = nil
            }
        }
        .confirmationDialog("删除主机？", item: $model.pendingDelete) { profile in
            Button("删除", role: .destructive) {
                model.pendingDelete = nil
                model.delete(profile)
            }
            Button("取消", role: .cancel) {}
        } message: { profile in
            Text("「\(profile.name)」将被删除。此操作无法撤销。")
        }
        .task {
            // 启动时开的第一扇窗口就是它；「恢复窗口」「上次的主机」两种启动方式下它闪一下就关掉自己。
            guard startupBehaviorGate.claim() else { return }
            await applyStartupBehavior()
        }
        .task {
            guard !didReconcileGroups else { return }
            didReconcileGroups = true
            GroupStore(context: model.context).reconcile()
            model.groups.reload()
        }
        // 自启的隧道首连未知主机要弹信任确认，启动期只有这扇窗口稳定可见。
        .hostKeySheet(launchRelay)
        // 打开了 uterm://pair 邀请链接：切到「我的 Mac」，由那一页接走邀请弹出确认框。
        .onChange(of: remoteMacs.pendingInvitation, initial: true) { _, invitation in
            if invitation != nil { model.pane = .remoteMacs }
        }
        // 从链接或命令行添加 Provider：切到「Provider」，由它打开管理面板确认、显示核对码。
        .onChange(of: providerEnrollment?.needsAttention, initial: true) { _, needed in
            if needed == true { model.pane = .providers }
        }
        .appKitDrop(of: [.fileURL], isTargeted: $isDropTargeted) { handleConfigDrop($0) }
        .overlay { if isDropTargeted { dropHint } }
        .animation(.easeOut(duration: 0.12), value: isDropTargeted)
    }

    @ViewBuilder
    private var pane: some View {
        switch model.pane {
        case .hosts:
            if model.hosts.isEmpty {
                AppKitHost { EmptyServersState { model.formRoute = .new } }
            } else {
                AppKitHost { ServerList(model: model) }
            }
        case .quickCommands: AppKitHost { QuickCommandList(model: model) }
        case .remoteMacs: RemoteMacsPane()
        case .providers: ProviderPane()
        case .vpns: VPNPane()
        }
    }

    private var dropHint: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(UD.accentLine, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            .padding(8)
            .overlay(alignment: .bottom) {
                Text("松开以导入 SSH 配置")
                    .font(UD.caption).foregroundStyle(UD.accentInk)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(UD.panel, in: Capsule())
                    .padding(.bottom, 24)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    @MainActor
    private func applyStartupBehavior() async {
        let behavior = StartupBehavior(rawValue: startupBehaviorRaw) ?? .welcome
        switch behavior {
        case .welcome:
            break  // 保留 Welcome 窗
        case .restore:
            // 冷启动是打开邀请链接带起来的：欢迎窗口要留着给它确认。
            guard remoteMacs.pendingInvitation == nil else { return }
            closeWindow()
        case .lastHost:
            if let id = fetchLastHostWindowID() {
                openWindow(value: id)
            }
            closeWindow()
        }
    }

    private func fetchLastHostWindowID() -> WorkspaceWindowID? {
        var descriptor = FetchDescriptor<ServerProfile>(
            predicate: #Predicate { $0.lastConnectedAt != nil },
            sortBy: [SortDescriptor(\.lastConnectedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        guard let profile = try? model.context.fetch(descriptor).first else { return nil }
        return WorkspaceWindowID(serverID: profile.id)
    }

    // MARK: - 命令面板

    private var paletteHotKey: some View {
        Button("") { model.palette.isPresented ? model.palette.close() : model.palette.open(items: commandItems()) }
            .keyboardShortcut("k", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }

    /// Welcome 窗口的命令项：主机（连接=开工作区窗）/ 新建主机 / 新建本机终端 / 设置深链。
    @MainActor
    private func commandItems() -> [CommandPaletteItem] {
        var items: [CommandPaletteItem] = []
        for p in model.profiles.items {
            let id = p.id
            let name = p.name.isEmpty ? p.host : p.name
            items.append(CommandPaletteItem(
                id: "host.\(id.uuidString)", kind: .host,
                title: name, detail: "\(p.username)@\(p.host)",
                hint: String(localized: "连接", comment: "命令面板：主机条目的动作提示"), group: p.group) {
                    model.perform(.connect, on: p)
                })
        }
        items.append(CommandPaletteItem(
            id: "cmd.newHost", kind: .command,
            title: String(localized: "新建主机…"), detail: String(localized: "添加一台主机"), hint: "⌘N", group: nil) {
                model.formRoute = .new
            })
        items.append(CommandPaletteItem(
            id: "cmd.newLocalShell", kind: .command,
            title: String(localized: "新建本机终端"), detail: String(localized: "在这台 Mac 上开一个 shell"), hint: "⇧⌘N", group: nil) {
                openWindow.newLocalShellAskingFirst()
            })
        items.append(CommandPaletteItem(
            id: "cmd.manageGroups", kind: .command,
            title: String(localized: "管理分组…"), detail: String(localized: "新建 / 重命名 / 删除分组"), hint: "↵", group: nil) {
                openWindow(id: "groups")
            })
        items.append(CommandPaletteItem(
            id: "cmd.importConfig", kind: .command,
            title: String(localized: "导入 ~/.ssh/config"), detail: String(localized: "从本地 SSH config 批量导入"), hint: "↵", group: nil) {
                openWindow(id: "import")
            })
        items.append(CommandPaletteItem(
            id: "cmd.globalForwarding", kind: .command,
            title: String(localized: "全局端口转发…"), detail: String(localized: "跨主机管理端口转发，可随 uTerm 启动"), hint: "↵", group: nil) {
                openWindow(id: "global-forwarding")
            })
        items.append(contentsOf: commandPaletteSettingsItems(openSettings: { openWindow(id: SettingsWindow.id) }))
        items.append(contentsOf: commandPaletteAccentItems())
        return items
    }

    // MARK: - 拖进 SSH 配置

    /// 拖入 config 文件或 ~/.ssh 目录 → 拷进容器 staging → 解析 → 经 ImportInbox 打开向导到 review。
    /// 受理返回 true（实际处理异步）。沙箱：在源 URL 安全作用域内拷贝，之后只读容器内拷贝件。
    private func handleConfigDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }) else { return false }

        // 主线程先快照现有名字 + openWindow 动作，避免在后台回调里碰主线程的模型。
        let existingNames = Set(model.profiles.items.map(\.name))
        let open = openWindow

        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let url = Self.fileURL(from: item) else { Self.failDrop("loadItem 未解出 fileURL"); return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("uTerm-ssh-import", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                let staged = try SSHConfigDropStaging.stage(source: url, intoRoot: root)
                guard let located = SSHConfigDropStaging.locateConfig(in: staged) else {
                    try? FileManager.default.removeItem(at: root); Self.failDrop("locateConfig 失败/无 config"); return
                }
                let text = try String(contentsOf: located.config, encoding: .utf8)
                let hosts = parseSSHConfig(text)
                guard !hosts.isEmpty else {
                    try? FileManager.default.removeItem(at: root); Self.failDrop("config 未解析出 Host"); return
                }
                let dir = located.dir
                Task { @MainActor in
                    let rows = SSHConfigImporter.plan(hosts, existingNames: existingNames)
                    ImportInbox.shared.enqueue(.init(rows: rows, dir: dir, stagingRoot: root))
                    open(id: "import")
                }
            } catch {
                try? FileManager.default.removeItem(at: root)
                Self.failDrop("\(error)")
            }
        }
        return true
    }

    /// loadItem 回调里把 item 解成 fileURL：可能是 URL，或 URL 的 dataRepresentation（非 bookmark）。
    /// nonisolated：在 loadItem 的后台线程上调用，不能跨进主 actor。
    nonisolated private static func fileURL(from item: NSSecureCoding?) -> URL? {
        if let url = item as? URL { return url }
        if let data = item as? Data { return URL(dataRepresentation: data, relativeTo: nil) }
        return nil
    }

    /// 拖放导入失败：记日志 + 提示音（在后台线程调用，故 nonisolated）。
    nonisolated private static func failDrop(_ reason: String) {
        // 包进 Task { @MainActor in }：日志与 NSSound.beep() 都要在主线程执行。
        Task { @MainActor in
            AppLogger.error("SSH config 拖放导入失败：\(reason)", category: "import")
            NSSound.beep()
        }
    }
}

private struct NewGroupPromptSheet: View {
    @Environment(\.dismiss) private var dismiss
    let profileName: String
    let onSubmit: (String) -> Void

    @State private var name = ""

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        !trimmedName.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("新分组")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(UD.text)
                Text("为「\(profileName)」指定一个新分组名：")
                    .font(UD.caption)
                    .foregroundStyle(UD.text3)
            }

            UDTextField(placeholder: String(localized: "分组名"), text: $name)
                .onSubmit(submit)

            HStack(spacing: 8) {
                Spacer()
                UDButton(title: String(localized: "取消"), style: .secondary) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                UDButton(title: String(localized: "确定"), style: .primary, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(22)
        .frame(width: 360)
        .background(UD.bg)
        .onExitCommand {
            dismiss()
        }
    }

    private func submit() {
        guard canSubmit else { return }
        onSubmit(trimmedName)
    }
}
