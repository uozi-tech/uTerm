import AppKit
import Observation
import SwiftUI
import UDesignKit

/// 远程 Mac 文件窗口的身份：一台 Mac 最多一个（同一个值再开会带出已有的那个）。
nonisolated struct RemoteMacFilesWindowID: Codable, Hashable, Sendable {
    /// `RemoteMacDirectory.Mac.id`。
    let macID: String
}

/// 文件窗口的状态：连那台 Mac（与它的终端、屏幕窗口共用一条连接），连上后从主目录开始浏览。
///
/// 浏览器本体是 SFTP 窗口的那一套（`FileBrowserModel` + `SFTPBrowserView`），只是文件通道换成了远控链路上的
/// `RemoteMacFileProvider`：那台 Mac 不用开 SSH。
@MainActor
@Observable
final class RemoteMacFilesWindowModel {
    enum Phase: Equatable {
        case opening
        /// 那台 Mac 上的 uTerm 没有文件通道。
        case unsupported
        case failed(String)
        case browsing
    }

    let client: RemoteMacClient
    private(set) var phase: Phase = .opening
    private(set) var browser: FileBrowserModel?
    @ObservationIgnored private let provider: RemoteMacFileProvider
    @ObservationIgnored private var isOpening = false
    /// 窗口关了（`dispose()` 跑过）。`open()` 等主目录时关窗，回来就不能再建浏览器：
    /// 那个浏览器没人再 `dispose`，会一直拖着 provider 和客户端。
    @ObservationIgnored private(set) var isDisposed = false

    init(client: RemoteMacClient) {
        self.client = client
        self.provider = RemoteMacFileProvider(client: client)
    }

    /// 连上之后调：问到主目录就开始浏览。已经在浏览（断线重连上）什么也不做，目录留在原地。
    func open() async {
        guard !isDisposed, browser == nil, !isOpening, client.state == .connected else { return }
        guard client.supportsFiles else {
            phase = .unsupported
            return
        }
        isOpening = true
        defer { isOpening = false }
        phase = .opening
        do {
            // 那台 Mac 关着「允许打开本机终端」时这一步就被拒，原因原样显示。
            let home = try await provider.realPath("~")
            guard !isDisposed else { return }
            let browser = FileBrowserModel(provider: provider, startPath: home)
            self.browser = browser
            phase = .browsing
            await browser.load(home)
        } catch {
            guard !isDisposed else { return }
            phase = .failed(error.localizedDescription)
        }
    }

    func dispose() {
        isDisposed = true
        browser?.dispose()
        browser = nil
    }
}

/// 一台远程 Mac 的文件窗口。关窗口只是不再浏览，那台 Mac 上什么也不变。
struct RemoteMacFilesWindowView: View {
    let windowID: RemoteMacFilesWindowID?

    @Environment(RemoteMacDirectory.self) private var directory
    @Environment(\.closeWindow) private var closeWindow
    @State private var model: RemoteMacFilesWindowModel?
    @State private var missing = false

    var body: some View {
        RemoteFilesWindowFrame(title: title, contentID: missing ? "missing" : model == nil ? "" : "files") { content }
            .task { await start() }
            .onDisappear {
                model?.dispose()
                if model != nil, let windowID { directory.releaseClient(macID: windowID.macID) }
            }
    }

    private var title: String {
        guard let name = model?.client.macName else { return String(localized: "远程 Mac 的文件") }
        return String(localized: "\(name) 的文件")
    }

    private var content: NSView {
        if missing {
            return StatusMessage.view(symbol: "questionmark.circle", title: String(localized: "找不到这台 Mac"), detail: String(localized: "它可能已被忘记。在「我的 Mac」里重新配对。"))
        }
        return model.map { RemoteMacFilesPage(model: $0, macID: windowID?.macID ?? "") } ?? NSView()
    }

    private func start() async {
        guard let windowID else {
            closeWindow()
            return
        }
        guard model == nil else { return }
        if !directory.isActivated { directory.activate() }
        guard let mac = directory.mac(id: windowID.macID) else {
            missing = true
            return
        }
        let model = RemoteMacFilesWindowModel(client: directory.acquireClient(for: mac))
        self.model = model
        await model.client.connectInteractively()
    }
}

/// 别的机器的文件窗口的外壳（配对的 Mac、Provider 的目标）：标题栏写「某某的文件」，内容是一张卡片。
struct RemoteFilesWindowFrame: View {
    let title: String
    /// 标题右边的一个小标记（只读）。
    var badge: String? = nil
    /// 换了内容就换一个。
    let contentID: AnyHashable
    let content: @MainActor () -> NSView

    var body: some View {
        VStack(spacing: 0) {
            AppKitHost { RemoteFilesTitleBar(title: title, badge: badge) }.id([title, badge]).frame(height: WindowTitleBarView.height)
            AppKitHost {
                let inset = UD.Layout.cardInset, page = NSView()
                page.fill(with: CardView(content()), insets: NSEdgeInsets(top: 0, left: inset, bottom: inset, right: inset))
                return page
            }
            .id(contentID)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(UD.pageBg)
        .background { WorkspaceWindowChrome(serverName: "", background: WS.canvasNSColor) }
        .background { WindowTitleBinding(title: title) }
        .frame(minWidth: 760, minHeight: 460)
        .disablesInitialAutoFocus()
    }
}

private final class RemoteFilesTitleBar: NSView {
    init(title: String, badge: String?) {
        super.init(frame: .zero)
        fill(with: WindowDragHandle.DragView(fill: WS.canvasNSColor))
        let label = UDLabel(title, style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        let row = PassthroughView()
        row.fill(with: UDDialogStack.row([label] + (badge.map { [UDBadgeView(chip: $0, tint: nil)] } ?? []), spacing: 8))
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        // 左右让开红绿灯，名字长时不压上去。
        NSLayoutConstraint.activate([row.centerXAnchor.constraint(equalTo: centerXAnchor), row.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     row.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -160)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// 窗口内容：按连接状态显示连接中 / 核对配对数字 / 失败，连上后是文件浏览器。浏览过程中断了目录留着，顶上一行说一声，
/// 重连上之后接着用。
private final class RemoteMacFilesPage: SettingsSectionView {
    private enum Content: Equatable { case browser, status(RemoteMacStatus) }

    init(model: RemoteMacFilesWindowModel, macID: String) {
        super.init()
        let client = model.client, openWindow = AppWindowOpener()
        let slot = PageSlot()
        fill(with: slot)
        var shown: Content?
        observe({ Self.content(model) }, apply: { content in
            guard content != shown else { return }
            shown = content
            switch content {
            case .browser:
                guard let browser = model.browser else { return }
                let page = SFTPBrowserPage(model: browser, externalOpen: nil, openWorkspace: nil, openTerminal: nil)
                page.setContentHuggingPriority(.init(1), for: .vertical)
                slot.show(UDDialogStack.group([RemoteMacConnectionNoticeView(client: client), page], spacing: 0))
            case .status(let status):
                slot.show(status.view(macName: client.macName) { button in
                    if button == .diagnose { return openWindow(value: RemoteDiagnosticsWindowID(macID: macID)) }
                    Task { if client.state == .connected { await model.open() } else { await client.connectInteractively() } }
                })
            }
        })
        observe({ client.state }, apply: { if $0 == .connected { Task { await model.open() } } })
    }

    private static func content(_ model: RemoteMacFilesWindowModel) -> Content {
        let client = model.client
        if model.browser != nil, case .browsing = model.phase { return .browser }
        switch client.state {
        case .awaitingApproval(let code): return .status(.pairing(code))
        case .failed(let message) where !client.isAutoRetrying: return .status(.unreachable(message, client))
        case .idle, .connecting, .failed: return .status(.connecting(client))
        case .connected: break
        }
        switch model.phase {
        case .opening, .browsing: return .status(.working(String(localized: "正在读取主目录…"), detail: nil))
        case .unsupported:
            return .status(.message(symbol: "arrow.up.circle", title: String(localized: "那台 Mac 上的 uTerm 版本太旧"), detail: String(localized: "请将那台 Mac 上的 uTerm 更新到最新版。"), buttons: []))
        case .failed(let message):
            return .status(.message(symbol: "exclamationmark.triangle", title: String(localized: "无法读取文件"), detail: message, buttons: [.retry]))
        }
    }
}
