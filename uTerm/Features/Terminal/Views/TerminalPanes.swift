import AppKit
import SwiftData
import SwiftUI
import UDesignKit
import UPaneGroups

/// 终端窗口的页面从外壳拿到的几样。
@MainActor
struct TerminalPaneContext {
    let context: ModelContext
    let profiles: ModelQuery<ServerProfile>
    /// Provider 目标的终端按主机编号查它（工作区窗口里没有 Provider 的终端）。
    var providers: ProviderDirectory?
    var store: UserDefaults = .standard

    func profile(_ id: UUID) -> ServerProfile? { profiles.items.first { $0.id == id } }
}

/// 终端配色的底色，跟着外观变。
final class TerminalBackgroundView: NSView {
    init(_ content: NSView? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        if let content { fill(with: content) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// 只设图层底色：用 `draw` 的话整块终端大小的位图每拉伸一帧就重画、重传一遍。
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = TerminalColorScheme.resolve(dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua).backgroundColor.cgColor
    }
}

/// 居中的符号、标题、说明（可选中）和一排按钮：连不上、已结束这类状态。
@MainActor
enum StatusMessage {
    static func view(symbol: String, title: String, detail: String = "", buttons: [NSView] = []) -> NSView {
        let heading = UDLabel(title, style: .emphasis, yieldsWidth: true)
        var views: [NSView] = [UDSymbolView(symbol, size: 28, weight: .light, color: UDNSColor.text3), heading]
        if !detail.isEmpty {
            let label = UDLabel(detail, style: .note, color: UDNSColor.text2, yieldsWidth: true)
            label.isSelectable = true
            views.append(label)
        }
        for case let label as UDLabel in views { label.alignment = .center }
        if !buttons.isEmpty { views.append(UDDialogStack.row(buttons, spacing: 8)) }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = 10
        if !buttons.isEmpty, let last = views.dropLast().last { stack.setCustomSpacing(16, after: last) }
        return CenteredView(stack)
    }
}

/// 一格里的文件预览。编辑器、Markdown、图片还是 SwiftUI 包着的 AppKit 视图，两端共用。
@MainActor
enum FilePane {
    /// - Parameter onClose: 组标签条藏着时，这一格自己带关闭（改过没存的先存，同 ⌘W）。
    static func view(_ buffer: FileBuffer, files: FilePreviewModel, onClose: @escaping @MainActor () -> Void) -> NSView {
        let body = PreviewBufferBody(buffer: buffer, onLoadMarkdownImage: { [files] in try await files.loadMarkdownImage(source: $0, referencedBy: $1) })
        let host = NSHostingView(rootView: body.environment(\.previewPaneClose, PreviewPaneClose(action: onClose)))
        host.sizingOptions = []
        return host
    }
}

/// SSH（或 Provider 目标）的一个终端窗格：连接中、终端、连不上、断开。标题、关闭、分屏、拖拽都在标签条和组件里。
final class TerminalPanePage: SettingsSectionView {
    private let pane: PaneModel
    private let context: TerminalPaneContext
    private var connecting: Task<Void, Never>?

    init(pane: PaneModel, gate: ActivePaneGate?, context: TerminalPaneContext) {
        self.pane = pane
        self.context = context
        super.init()
        let slot = PageSlot()
        fill(with: TerminalBackgroundView(slot))
        observe(distinct: { pane.session.connectionState }, apply: { [weak self] state in
            guard let self else { return }
            slot.show(content(state, gate))
        })
        // 主机列表迟到（store 刚打开、CloudKit 导入中）：到齐后补连一次，免得永远停在「未连接」。
        observe(distinct: { context.profiles.items.count }, apply: { [weak self] _ in
            if self?.window != nil, pane.session.connectionState == .idle { self?.connect() }
        })
        addSubview(HostKeySheetPresenter(relay: pane.hostKeyRelay))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        connecting?.cancel()
        if window != nil { connect() }
    }

    private func content(_ state: TerminalSession.ConnectionState, _ gate: ActivePaneGate?) -> NSView {
        switch state {
        case .idle, .connecting:
            // 经前置 VPN 的主机先说一句在连哪个 VPN（建隧道要多一两秒）。
            let vpn = context.profile(pane.serverProfileID).flatMap(VPNSnapshot.forHost)
            return RemoteMacProgress(vpn.map { String(localized: "正在经 VPN「\($0.name)」连接…") } ?? String(localized: "正在连接…"))
        case .connected:
            let area = NSView(), banner = TerminalReconnectBanner(status: pane.reconnect)
            area.fill(with: TerminalSurfacePage(session: pane.session, gate: gate, store: context.store))
            banner.translatesAutoresizingMaskIntoConstraints = false
            area.addSubview(banner)
            NSLayoutConstraint.activate([banner.topAnchor.constraint(equalTo: area.topAnchor), banner.trailingAnchor.constraint(equalTo: area.trailingAnchor)])
            return area
        case .failed(let message):
            return StatusMessage.view(symbol: "exclamationmark.triangle", title: String(localized: "连接失败"), detail: message, buttons: retry(String(localized: "重试")))
        case .disconnected:
            return StatusMessage.view(symbol: "bolt.horizontal.circle", title: String(localized: "连接已断开"), buttons: retry(String(localized: "重新连接")))
        }
    }

    private func retry(_ title: String) -> [NSView] {
        guard context.profile(pane.serverProfileID) != nil || pane.isProviderTerminal else { return [] }
        return [UDButtonView(title) { [weak self] in self?.connect() }]
    }

    private func connect() {
        connecting = Task { [pane, context] in
            if pane.isProviderTerminal {
                await pane.connect(provider: context.providers)
            } else if let profile = context.profile(pane.serverProfileID) {
                await pane.connect(profile: profile, modelContainer: context.context.container)
            } else if !context.profiles.items.isEmpty {
                // 一台主机都没读到时不判「已被删除」：那是个终态，再也不重试；等列表到齐。
                pane.markServerMissing()
            }
        }
    }
}

/// 本机 shell 的一个窗格。
final class LocalShellPanePage: SettingsSectionView {
    init(pane: LocalShellPane, gate: ActivePaneGate?, store: UserDefaults = .standard, onClose: @escaping () -> Void) {
        super.init()
        let slot = PageSlot()
        fill(with: TerminalBackgroundView(slot))
        func buttons() -> [NSView] {
            [UDButtonView(String(localized: "重新启动")) { Task { await pane.start() } }, UDButtonView(String(localized: "关闭标签页"), style: .secondary, onPress: onClose)]
        }
        observe(distinct: { pane.session.connectionState }, apply: { state in
            let view: NSView = switch state {
            case .idle, .connecting: RemoteMacProgress(String(localized: "正在启动本机 shell…"))
            case .connected: TerminalSurfacePage(session: pane.session, gate: gate, store: store)
            case .failed(let message): StatusMessage.view(symbol: "exclamationmark.triangle", title: String(localized: "本机终端未能启动"), detail: message, buttons: buttons())
            case .disconnected: StatusMessage.view(symbol: "checkmark.circle", title: String(localized: "shell 已退出"), buttons: buttons())
            }
            slot.show(view)
        })
    }
}

/// 镜像另一台 Mac 的一个终端窗格。
final class RemoteTerminalPanePage: SettingsSectionView {
    init(pane: RemoteTerminalPane, gate: ActivePaneGate?, store: UserDefaults = .standard) {
        super.init()
        let slot = PageSlot()
        fill(with: TerminalBackgroundView(slot))
        observe(distinct: { pane.session.connectionState }, apply: { state in
            let view: NSView = switch state {
            case .idle, .connecting: RemoteMacProgress(String(localized: "正在接入…"))
            case .connected: TerminalSurfacePage(session: pane.session, gate: gate, isMirror: true, store: store)
            case .failed(let message):
                StatusMessage.view(symbol: "exclamationmark.triangle", title: String(localized: "无法接入这个终端"), detail: message, buttons: [UDButtonView(String(localized: "重试")) { Task { await pane.start() } }])
            case .disconnected: StatusMessage.view(symbol: "checkmark.circle", title: String(localized: "终端已结束"))
            }
            slot.show(view)
        })
    }
}
