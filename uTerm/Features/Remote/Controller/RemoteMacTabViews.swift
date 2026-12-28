import AppKit
import SwiftUI
import UDesignKit
import UPaneGroups
import UPaneTree

// 配对的 Mac 的终端在终端窗口里是一种标签（`TerminalWindowModel.remotes`，一台 Mac 一个 `RemoteMacWindowModel`，
// 和 SSH、本机的标签混排在同一条标签条上）。这里是这种标签的各个部件：标签的样子与右键菜单、标签里画什么、
// 连接断了的提示、跟着那台 Mac 走的接线、「新建终端」的进行状态。

/// 「新建终端」的进行状态：标题栏的「＋」、⌘T、⌘D 和空态的按钮共用（同手机：那台 Mac 有最近的工作区就先问开在哪）。
@MainActor
@Observable
final class RemoteMacNewShellState {
    /// 正在问那台 Mac 最近的工作区（问完再决定弹不弹目录选择）。
    var preparing = false
    /// 要用户选开在哪个目录；nil = 不问。
    var choices: RemoteLocalWorkspaces?
    var error: String?

    func canOpen(_ model: RemoteMacWindowModel) -> Bool {
        model.client.supportsLocalShell && model.client.state == .connected && !preparing
    }

    /// 那台 Mac 有最近的工作区就先问开在哪，没有就直接开在主目录。
    /// （接管时那台 Mac 一个终端都没有而自动开的第一个，照旧直接开在主目录，不问。）
    func start(_ model: RemoteMacWindowModel) {
        guard canOpen(model) else { return }
        preparing = true
        Task {
            let plan = await model.client.newShellPlan()
            preparing = false
            switch plan {
            case .ask(let workspaces): choices = workspaces
            case .openDirectly: open(model, in: nil)
            }
        }
    }

    func open(_ model: RemoteMacWindowModel, in directory: String?) {
        Task {
            do { try await model.openNewShell(directory: directory) } catch { self.error = error.localizedDescription }
        }
    }

    /// 分屏：在那台 Mac 上新开一个终端放在当前这一格旁边（开在主目录，不问）。
    func split(_ model: RemoteMacWindowModel, direction: SplitDirection) {
        guard canOpen(model) else { return }
        Task {
            do { try await model.splitActivePane(direction: direction) } catch { self.error = error.localizedDescription }
        }
    }
}

/// 一种标签的样子与入口（标题栏、右键菜单用）。
@MainActor
enum RemoteMacTabs {
    /// 标签的样子：终端标签带显示器图标（和 SSH、本机的标签一眼分得清），悬停写 Mac 的名字；占位标签是 Mac 的名字，
    /// 圆点按连接状态。
    static func descriptor(for pane: RemoteTerminalPane, model: RemoteMacWindowModel) -> UPaneTabDescriptor {
        let macName = model.client.macName
        if pane.isStatus {
            let (dot, help): (SwiftUI.Color, String) = switch model.client.state {
            case .connected: (UD.text4, macName)
            case .awaitingApproval: (UD.warning, String(localized: "\(macName) · 等待在那台 Mac 上输入数字",
                                                          comment: "远程 Mac 占位标签的提示：配对中"))
            case .failed: (UD.caution, String(localized: "\(macName) · 无法连接", comment: "远程 Mac 占位标签的提示"))
            default: (UD.warning, String(localized: "\(macName) · 正在连接", comment: "远程 Mac 占位标签的提示"))
            }
            return UPaneTabDescriptor(title: macName, icon: .system("desktopcomputer"), leadingDot: dot, help: help)
        }
        let session = pane.session
        let title = pane.title(in: model.client.sessions)
        // 镜像不自己解析程序状态（那台 Mac 答查询、推状态），读连接上记着的。
        let status = model.client.programStatus(for: pane.id)
        return UPaneTabDescriptor(
            title: title,
            icon: .system("desktopcomputer"),
            leadingDot: status?.tabDot ?? (session.connectionState == .connected ? UD.success : UD.text4),
            help: "\(status?.tabHelp ?? title) · \(macName)")
    }
}

/// 远程 Mac 标签的右键菜单：拷贝标题、关闭标签页（只断开，那台 Mac 上照常运行）。
struct RemoteMacTabMenu: View {
    let model: RemoteMacWindowModel
    let macID: String
    let windowTabID: UUID
    /// 「移到新窗口」。这台 Mac 的标签整台一起搬，所以只在它只有这一个标签时给（否则名不副实）。
    var onMoveToNewWindow: (() -> Void)? = nil

    var body: some View {
        if let pane = model.tabs.tab(windowTabID)?.groups.activeTab?.payload {
            TerminalTabContextMenu(
                title: pane.isStatus ? model.client.macName : pane.title(in: model.client.sessions),
                onMoveToNewWindow: model.tabs.tabs.count == 1 ? onMoveToNewWindow : nil,
                onClose: { model.closeTab(windowTabID) })
        }
    }
}

/// 当前标签是一台远程 Mac 的：连接断了的提示 + 它的分屏树。目录选择、新建失败的提示也挂在这里。
struct RemoteMacTabArea: View {
    let model: RemoteMacWindowModel
    let macID: String

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let background = SwiftUI.Color(
            nsColor: TerminalColorScheme.resolve(dark: colorScheme == .dark).backgroundColor)
        let newShell = model.newShell
        VStack(spacing: 0) {
            if model.active?.isStatus != true { RemoteMacConnectionNotice(client: model.client) }
            TerminalTabsArea(
                tabs: model.tabs,
                background: background,
                content: { tab, _ in RemoteMacPaneContent(model: model, macID: macID, pane: tab.payload, background: background) },
                onRequestClose: { tab in model.close(tab.id) },
                placeholder: { background })
        }
        .macWorkspaceDialog(Binding(get: { newShell.choices }, set: { newShell.choices = $0 })) {
            newShell.open(model, in: $0)
        }
        .alert("无法新建终端", isPresented: Binding(get: { newShell.error != nil }, set: { if !$0 { newShell.error = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(newShell.error ?? "")
        }
    }
}

/// 一格里画什么：占位标签（连接中 / 核对配对数字 / 连不上 / 没有终端）、终端。
struct RemoteMacPaneContent: View {
    let model: RemoteMacWindowModel
    let macID: String
    let pane: RemoteTerminalPane
    let background: SwiftUI.Color

    var body: some View {
        if pane.isStatus {
            RemoteMacStatusView(model: model, macID: macID)
        } else {
            RemoteTerminalPaneView(pane: pane, background: background)
        }
    }
}

/// 占位标签里：按连接状态显示连接中 / 核对配对数字 / 失败；连上之后是「正在打开终端」或「没有打开的终端」的空态。
struct RemoteMacStatusView: View {
    let model: RemoteMacWindowModel
    let macID: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let client = model.client
        let newShell = model.newShell
        switch client.state {
        case .awaitingApproval(let code):
            RemoteMacPairingCodeView(macName: client.macName, code: code)
        case .failed(let message) where !client.isAutoRetrying:
            RemoteMacStateView(systemImage: "exclamationmark.triangle", title: String(localized: "无法连接"),
                               detail: [message, client.failureContext].compactMap { $0 }.joined(separator: "\n")) {
                HStack(spacing: 8) {
                    UDButton(title: String(localized: "重试")) { Task { await client.connectInteractively() } }
                    UDButton(title: String(localized: "网络诊断"), style: .secondary) {
                        openWindow(value: RemoteDiagnosticsWindowID(macID: macID))
                    }
                }
            }
        case .connected where model.isPreparingFirstShell:
            RemoteMacProgressView(text: String(localized: "正在打开终端…"))
        case .connected:
            RemoteMacStateView(systemImage: "terminal", title: String(localized: "这台 Mac 上没有打开的终端"),
                               detail: String(localized: "新建后，那台 Mac 上会打开对应的终端窗口。")) {
                HStack(spacing: 8) {
                    UDButton(title: newShell.preparing ? String(localized: "正在打开…") : String(localized: "新建终端")) {
                        newShell.start(model)
                    }
                    .disabled(!newShell.canOpen(model))
                    if client.supportsDesktop {
                        UDButton(title: String(localized: "查看屏幕"), style: .secondary) {
                            openWindow(value: RemoteDesktopWindowID(macID: macID))
                        }
                    }
                    if client.supportsFiles {
                        UDButton(title: String(localized: "浏览文件"), style: .secondary) {
                            openWindow(value: RemoteMacFilesWindowID(macID: macID))
                        }
                    }
                }
            }
        default:
            RemoteMacProgressView(text: client.connectProgress?.title ?? "", detail: client.connectProgress?.detail)
        }
    }
}

/// 连着的过程中断了：标签留着（各自在后台重连），顶上一行说一声。
struct RemoteMacConnectionNotice: View {
    let client: RemoteMacClient

    var body: some View {
        switch client.state {
        case .connecting:
            bar { SettingsInlineNote(tone: .neutral, text: String(localized: "连接断开，正在重新连接…")) }
        case .failed(let message):
            bar {
                HStack(spacing: 8) {
                    SettingsInlineNote(tone: .warning, text: message)
                    UDButton(title: String(localized: "重试"), style: .secondary) { Task { await client.connectInteractively() } }
                        .padding(.trailing, 10)
                }
            }
        default:
            EmptyView()
        }
    }

    private func bar(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }
    }
}

/// 跟着那台 Mac 走：连上就接管它的全部终端，之后它的终端列表变了就跟着增减、排序；用户在这边拖过标签
/// 就让那台 Mac 跟着排。看不见，挂在窗口上。
struct RemoteMacFollower: View {
    let model: RemoteMacWindowModel
    let macID: String

    var body: some View {
        let client = model.client
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: client.state, initial: true) { _, state in
                guard state == .connected else { return }
                model.takeOver()
            }
            .onChange(of: client.listedSessionIDs) { _, ids in model.follow(ids, order: client.sessions.macTabOrder) }
            // 用户拖过标签就马上让那台 Mac 跟着排（只看布局变没变，拖动排序没有单独的回调）。
            .onChange(of: model.layout) { _, _ in model.layoutChanged() }
    }
}

/// 一个远程终端标签的内容。
struct RemoteTerminalPaneView: View {
    let pane: RemoteTerminalPane
    let background: SwiftUI.Color
    @Environment(\.activePaneGate) private var activePaneGate

    var body: some View {
        Group {
            switch pane.session.connectionState {
            case .idle, .connecting:
                RemoteMacProgressView(text: String(localized: "正在接入…"))
            case .connected:
                GhosttyHostView(session: pane.session, isActive: activePaneGate?.isActive ?? true)
                    .overlay(alignment: .topTrailing) { TerminalFindBarSlot(session: pane.session) }
            case .failed(let message):
                RemoteMacStateView(systemImage: "exclamationmark.triangle", title: String(localized: "无法接入这个终端"),
                                   detail: message) {
                    UDButton(title: String(localized: "重试")) { Task { await pane.start() } }
                }
            case .disconnected:
                RemoteMacStateView(systemImage: "checkmark.circle", title: String(localized: "终端已结束"), detail: "")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(background)
    }
}

/// 第一次连：本机显示 6 位数，在那台 Mac 弹出的输入框里输入。
struct RemoteMacPairingCodeView: View {
    let macName: String
    let code: String

    var body: some View {
        VStack(spacing: 14) {
            Text(RemotePairingCopy.controllerTitle(macName)).font(.system(size: 17, weight: .semibold)).foregroundStyle(UD.text)
            Text(RemotePairingCode.grouped(code))
                .font(.system(size: 40, weight: .semibold, design: .monospaced))
                .foregroundStyle(UD.text)
                .textSelection(.enabled)
            Text(RemotePairingCopy.controllerDetail)
                .font(.system(size: 12.5)).foregroundStyle(UD.text3)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            UDIndeterminateBar().frame(width: 140).padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

struct RemoteMacProgressView: View {
    let text: String
    var detail: String? = nil

    var body: some View {
        VStack(spacing: 10) {
            UDIndeterminateBar().frame(width: 140)
            Text(text).font(UD.caption).foregroundStyle(UD.text3)
            if let detail, !detail.isEmpty {
                Text(detail).font(.system(size: 11.5)).foregroundStyle(UD.text4)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct RemoteMacStateView<Actions: View>: View {
    let systemImage: String
    let title: String
    let detail: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage).font(.largeTitle).foregroundStyle(UD.text3)
            Text(title).font(.headline).foregroundStyle(UD.text)
            if !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(UD.text3)
                    .multilineTextAlignment(.center).textSelection(.enabled)
                    .frame(maxWidth: 420)
            }
            actions()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

extension RemoteMacStateView where Actions == EmptyView {
    init(systemImage: String, title: String, detail: String) {
        self.init(systemImage: systemImage, title: title, detail: detail) { EmptyView() }
    }
}
