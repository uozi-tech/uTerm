import AppKit
import Observation
import SwiftData
import SwiftUI
import UDesignKit
import UPaneGroups

/// 「历史会话」窗口的身份：哪台主机、打开时终端在哪个目录。同一台主机同一个目录再开带出已有的那个。
nonisolated struct ClaudeHistoryWindowID: Codable, Hashable, Sendable {
    nonisolated enum Host: Codable, Hashable, Sendable {
        /// 这台 Mac（经辅助程序读文件）。
        case local
        /// 一台已保存的 SSH 主机（`ServerProfile.id`）。
        case server(UUID)
        /// 一台配对过的 Mac（`RemoteMacDirectory.Mac.id`），经远控链路读它的文件，不走 SSH。
        case pairedMac(String)
    }

    let host: Host
    /// 打开时终端的当前目录，nil = 不知道（列全部项目）。
    var directory: String?
    /// 旧版从哪个窗口打开的（那时「继续这个会话」开回原窗口）。现在不再填，留着字段：系统恢复的旧窗口身份照样解得开。
    var origin: UUID?

    nonisolated static func == (lhs: ClaudeHistoryWindowID, rhs: ClaudeHistoryWindowID) -> Bool {
        lhs.host == rhs.host && lhs.directory == rhs.directory
    }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(host)
        hasher.combine(directory)
    }
}

extension OpenWindowAction {
    /// 从远程 Mac 窗口里的终端标签打开：读那台 Mac 上的 `~/.claude`。远控协议里没有终端的当前目录，所以列全部项目。
    /// （SSH 主机与本机用各自的 Code 窗口，不再开这个窗口。）
    @MainActor
    func openClaudeHistory(pairedMac macID: String) {
        self(value: ClaudeHistoryWindowID(host: .pairedMac(macID), directory: nil))
    }
}

/// 窗口的连接：按窗口身份建文件通道（SSH 主机走 SFTP、本机走辅助程序、配对的 Mac 走远控链路），
/// 之后的状态都在共享的 `AgentHistoryConnection` 里。
@MainActor
@Observable
final class ClaudeHistoryWindowModel {
    let windowID: ClaudeHistoryWindowID
    private(set) var hostName: String
    private(set) var connection: AgentHistoryConnection?
    /// 那台 SSH 主机标成了只许 SFTP（不能跑命令，搜不了）。
    @ObservationIgnored private var sftpOnly = false
    /// 向 `RemoteMacDirectory` 借的那台 Mac 的连接（关窗口时还回去）。
    @ObservationIgnored private var borrowedMac: (id: String, directory: RemoteMacDirectory)?
    /// 配对的 Mac 的连接（握手后才知道它的设备 ID，置顶按它记）。
    @ObservationIgnored private weak var pairedClient: RemoteMacClient?

    /// 置顶按哪台主机记（同 Code：本机、SSH 主机、配对的 Mac 的设备 ID）。
    private var pinHost: AgentHistoryPinHost? {
        switch windowID.host {
        case .local: return .local
        case .server(let id): return .server(id)
        case .pairedMac: return pairedClient?.macDeviceID.map(AgentHistoryPinHost.pairedMac)
        }
    }

    init(windowID: ClaudeHistoryWindowID) {
        self.windowID = windowID
        hostName = windowID.host == .local ? String(localized: "本机") : ""
    }

    /// 界面画廊用：直接给一个已经接好假数据的模型。
    init(windowID: ClaudeHistoryWindowID, hostName: String, history: AgentHistoryModel) {
        self.windowID = windowID
        self.hostName = hostName
        connection = AgentHistoryConnection(history: history)
    }

    var history: AgentHistoryModel? { connection?.history }

    func open(container: ModelContainer, macs: RemoteMacDirectory) async {
        if connection == nil {
            // 列表按项目分组、一直列全部项目（打开时终端所在的那一组由列表定位过去）；几种编码工具的记录都读。
            connection = AgentHistoryConnection(preferredDirectory: windowID.directory,
                                                allowsCommands: { [weak self] in self?.sftpOnly != true },
                                                tools: AgentHistoryTool.allCases, followsCurrentProject: false,
                                                pinHost: { [weak self] in self?.pinHost },
                                                hostName: { [weak self] in self.flatMap { $0.hostName.isEmpty ? nil : $0.hostName } },
                                                connect: makeConnect(container: container, macs: macs))
        }
        await connection?.open()
    }

    private func makeConnect(container: ModelContainer, macs: RemoteMacDirectory) -> AgentHistoryAccess.Connect {
        switch windowID.host {
        case .local:
            return { _ in RemoteMacFileProvider.localShellAgent() }
        case .server(let id):
            return AgentHistoryAccess.server(id: id, container: container) { [weak self] profile in
                self?.hostName = profile.name
                self?.sftpOnly = profile.sftpOnly
            }
        case .pairedMac(let macID):
            return { [weak self] gate in
                if !macs.isActivated { macs.activate() }
                guard let mac = macs.mac(id: macID) else {
                    throw AgentHistoryAccess.Failure(message: String(localized: "找不到这台 Mac"))
                }
                let client = macs.acquireClient(for: mac)
                if let self {
                    if self.borrowedMac == nil { self.borrowedMac = (macID, macs) } else { macs.releaseClient(macID: macID) }
                    self.hostName = client.macName
                    self.pairedClient = client
                }
                return try await AgentHistoryAccess.pairedMac(client)(gate)
            }
        }
    }

    func close() {
        connection?.close()
        if let borrowedMac { borrowedMac.directory.releaseClient(macID: borrowedMac.id) }
        borrowedMac = nil
    }
}

/// 「历史会话」窗口：左边会话列表（可分组），右边只读的对话内容。
/// 只剩老版本配对的 Mac（不报 Code）还开它：终端窗口里那台 Mac 的标签右键或标题栏的 Code 入口；别的主机都用 Code 窗口（同一套列表与对话组件）。
/// 只看：那台 Mac 更新之后才能接着聊。本机与 SSH 主机这两种身份留着给系统恢复的旧窗口。
struct ClaudeHistoryWindowView: View {
    let windowID: ClaudeHistoryWindowID?

    @Environment(\.modelContext) private var modelContext
    @Environment(RemoteMacDirectory.self) private var macs
    @Environment(\.dismiss) private var dismiss
    @State private var model: ClaudeHistoryWindowModel?
    private let isCatalog: Bool

    init(windowID: ClaudeHistoryWindowID?, catalogModel: ClaudeHistoryWindowModel? = nil) {
        self.windowID = windowID
        isCatalog = catalogModel != nil
        _model = State(initialValue: catalogModel)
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
        .background { WorkspaceWindowChrome(serverName: "", background: WS.canvasNSColor) }
        .background { WindowTitleBinding(title: title) }
        .frame(minWidth: 820, minHeight: 480)
        .disablesInitialAutoFocus()
        .task { await start() }
        .onDisappear {
            guard !isCatalog else { return }
            model?.close()
        }
    }

    private var title: String {
        guard let name = model?.hostName, !name.isEmpty else { return String(localized: "历史会话") }
        return String(localized: "历史会话 · \(name)")
    }

    private var titleBar: some View {
        Text(title)
            .font(UD.mono(13))
            .windowTitleForeground()
            .allowsHitTesting(false)
            .frame(height: 38)
            .frame(maxWidth: .infinity)
            .background { WindowDragHandle(fill: WS.canvasNSColor) }
    }

    @ViewBuilder private var content: some View {
        if let model, let connection = model.connection {
            switch connection.phase {
            case .connecting:
                RemoteMacProgressView(text: String(localized: "正在连接…"))
            case .failed(let message):
                RemoteMacStateView(systemImage: "exclamationmark.triangle", title: String(localized: "无法读取历史会话"),
                                   detail: message) {
                    UDButton(title: String(localized: "重试")) {
                        Task { await model.open(container: modelContext.container, macs: macs) }
                    }
                }
            case .ready(let history):
                AgentHistoryBrowser(history: history,
                                    reveal: windowID?.directory.map { AgentHistoryReveal(directory: $0, generation: 0) })
            }
        } else if model != nil {
            RemoteMacProgressView(text: String(localized: "正在连接…"))
        } else {
            Color.clear
        }
    }

    private func start() async {
        guard let windowID else {
            dismiss()
            return
        }
        guard model == nil else { return }
        let model = ClaudeHistoryWindowModel(windowID: windowID)
        self.model = model
        await model.open(container: modelContext.container, macs: macs)
    }
}
