import AppKit
import SwiftUI
import UDesignKit
import UPaneGroups

/// 终端窗格的内容：有设备接管时，窗格顶上多一条接管状态条。
///
/// 状态条占窗格自己的高度、不盖在终端上：接管期间终端钉在手机的行列数，
/// 能显示多少就显示多少，浮层只会再挡掉一块本来就可能显示不全的内容。
/// 右上角浮着查找栏和真彩提示，不占高度：高度一变就是一次重排。
final class TerminalSurfacePage: SettingsSectionView {
    private let session: TerminalSession
    private let container: GhosttyContainerView
    private let isMirror: Bool
    private weak var findBar: TerminalFindBar?

    /// - Parameters:
    ///   - gate: 分屏时只有活动组的前台标签算活动。没有这个门的宿主只挂活动标签，挂着就是活动。
    ///   - isMirror: 镜像另一台 Mac 的终端：不画接管状态条和真彩提示。
    init(session: TerminalSession, gate: ActivePaneGate? = nil, isMirror: Bool = false, store: UserDefaults = .standard) {
        self.session = session
        self.isMirror = isMirror
        container = GhosttyContainerView(surface: session.ghostty.view)
        super.init()
        // 终端永远从左到右。
        userInterfaceLayoutDirection = .leftToRight
        container.identifier = .utermTerminalRegion
        container.setContentHuggingPriority(.init(1), for: .vertical)
        let controlled = SlotView(), find = SlotView(), offer = SlotView()
        fill(with: UDDialogStack.group([controlled, container], spacing: 0))
        let floats = NSStackView(views: [find, offer])
        floats.orientation = .vertical
        floats.alignment = .trailing
        floats.spacing = 0
        floats.translatesAutoresizingMaskIntoConstraints = false
        addSubview(floats)
        NSLayoutConstraint.activate([floats.topAnchor.constraint(equalTo: container.topAnchor), floats.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                                     floats.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor)])

        let shape = Preference(DefaultsKey.terminalCursorShape, default: TerminalCursorPreference.defaultShape.rawValue, store: store)
        let blink = Preference(DefaultsKey.terminalCursorBlink, default: TerminalCursorPreference.defaultBlink, store: store)
        let scrollback = Preference(DefaultsKey.terminalScrollback, default: TerminalSettings.defaultScrollback, store: store)
        let copyOnSelect = Preference(DefaultsKey.terminalCopyOnSelect, default: false, store: store)
        observe {
            GhosttyTerminalBridge.apply(settings: TerminalSettings(cursorShape: TerminalCursorPreference.shape(rawValue: shape.value), cursorBlink: blink.value,
                                                                   scrollback: scrollback.value, copyOnSelect: copyOnSelect.value))
        }
        observe { [container] in container.isActive = gate?.isActive ?? true }
        observe(distinct: { session.link.search.isPresented }, apply: { [weak self] isShown in
            let bar = isShown ? TerminalFindBar(search: session.link.search) { session.ghostty.view.window?.makeFirstResponder(session.ghostty.view) } : nil
            self?.findBar = bar
            find.show(bar)
        })
        guard !isMirror else { return }
        observe(distinct: { session.remoteController.map { [$0, session.remoteControllerSymbol] } }, apply: { device in
            controlled.show(device.map { RemoteControlBanner.make(deviceName: $0[0], deviceSymbol: $0[1]) { session.remoteDisconnect?() } })
        })
        observe({ session.trueColorOffer }, apply: { [weak self] in offer.show($0.map { self?.trueColorBanner($0) ?? NSView() }) })
    }

    isolated deinit { container.detachSurface() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        guard window != nil else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        session.updateShadowColors(dark: isDark)
        GhosttyTerminalBridge.applyAppearance(dark: isDark)
    }

    // MARK: - 真彩提示

    /// 「这台主机的 Agent 只能显示 256 色」。
    private func trueColorBanner(_ offer: TrueColorOffer) -> NSView {
        let text = switch offer {
        case .available: String(localized: "这台主机上的 Agent 只能显示 256 色")
        case .enabled(let file): String(localized: "已写入 \(file)，新开的终端生效")
        case .failed(let reason): String(localized: "没有写入：\(reason)")
        }
        let buttons: [NSView] = if case .available(let file) = offer {
            [UDButtonView(String(localized: "启用真彩…"), style: .link, height: 22) { [weak self, session] in
                self?.confirm(String(localized: "在这台主机启用真彩？"), String(localized: "将往 \(file) 添加一行，只影响从 uTerm 连入的会话：\n\n\(RemoteTrueColor.rcLine(forFile: file))"),
                              action: String(localized: "写入")) { session.enableTrueColor() }
            }, UDButtonView(String(localized: "不再询问"), style: .ghost, height: 22) { [session] in session.dismissTrueColorOfferForHost() }]
        } else {
            [UDButtonView(String(localized: "好"), style: .link, height: 22) { [session] in session.closeTrueColorOffer() }]
        }
        return TerminalFloatingBanner([UDLabel(text, style: .note, lines: 2, yieldsWidth: true)] + buttons)
    }
}

/// 还挂在 SwiftUI 里的地方（测试、画廊）用它。
struct RemoteControlledTerminal: View {
    let session: TerminalSession
    @Environment(\.activePaneGate) private var gate

    var body: some View { AppKitHost { TerminalSurfacePage(session: session, gate: gate) }.id(ObjectIdentifier(session)) }
}

/// 浮在终端右上角的一条提示。
final class TerminalFloatingBanner: NSView {
    init(_ views: [NSView]) {
        super.init(frame: .zero)
        let card = FloatingCard(UDDialogStack.row(views, spacing: 8), radius: 8, insets: NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12))
        fill(with: card, insets: NSEdgeInsets(top: 6, left: 14, bottom: 8, right: 14))
        widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// 自己重连的终端（Provider 的目标）断了之后那条提示：正在重新连接（带上上一次没连上的原因），或停下来等用户处理
/// （带「重试」）。
final class TerminalReconnectBanner: SettingsSectionView {
    init(status: TerminalReconnectStatus) {
        super.init()
        let slot = SlotView()
        fill(with: slot)
        observe({ (status.attention, status.isReconnecting, status.failure) }, apply: { attention, isReconnecting, failure in
            if let attention {
                slot.show(TerminalFloatingBanner([UDSymbolView("exclamationmark.triangle.fill", size: 12, color: UDNSColor.caution), UDLabel(attention, style: .note, lines: 2, yieldsWidth: true),
                                                  UDButtonView(String(localized: "重试"), style: .link, height: 22) { status.retry() }]))
            } else if isReconnecting {
                let spinner = NSProgressIndicator()
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.startAnimation(nil)
                let reason = failure.map { UDLabel($0, style: .label, color: UDNSColor.text3, yieldsWidth: true) }
                slot.show(TerminalFloatingBanner([spinner, UDDialogStack.group([UDLabel(String(localized: "连接已断开，正在重新连接…"), style: .note, lines: 2, yieldsWidth: true), reason].compactMap { $0 }, spacing: 2)]))
            } else {
                slot.show(nil)
            }
        })
    }
}

/// 「正在被接管」状态条：说明终端为什么按别的尺寸显示，并能就地断开。
@MainActor
enum RemoteControlBanner {
    /// - Parameter deviceSymbol: 接管设备的图标（`RemoteDevicePlatform.symbol`）：Mac 接管画电脑，不画手机。
    static func make(deviceName: String, deviceSymbol: String, onDisconnect: @escaping () -> Void) -> NSView {
        // 手机有带电波的版本，别的设备没有，用设备本身的图标。
        let symbol = deviceSymbol == "iphone" ? "iphone.radiowaves.left.and.right" : deviceSymbol
        let bar = TintBox(UDDialogStack.row([
            UDSymbolView(symbol, size: 12, weight: .medium, color: UDNSColor.accentInk),
            UDLabel(String(localized: "\(deviceName) 正在接管"), style: UDTextStyle(size: 12, line: 16, weight: .medium), lines: 1, yieldsWidth: true),
            UDButtonView(String(localized: "断开"), style: .link, height: 22, onPress: onDisconnect),
        ], spacing: 8), NSColor(UD.accentSoft), radius: 0, insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        bar.toolTip = String(localized: "终端按 \(deviceName) 的尺寸运行，断开后恢复。")
        return bar.pinned(height: 28)
    }
}
