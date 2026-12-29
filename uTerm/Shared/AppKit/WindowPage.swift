import AppKit
import SwiftData
import UDesignKit

/// 窗口页面从外壳拿到的几样。
@MainActor
struct WindowServices {
    let context: ModelContext
    let forwarding: ForwardingCoordinator
    let registry: TerminalSessionRegistry
    var remoteMacs: RemoteMacDirectory?
    var providers: ProviderDirectory?
    var store: UserDefaults = .standard
    let close: () -> Void
}

/// 占一整扇窗口的页面：上屏、关掉各一次，成为 / 不再是前台窗口时调一次。
class WindowPage: SettingsSectionView {
    private(set) var isKey = false
    private var hasAppeared = false

    override init() {
        super.init()
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] { on(name) { [weak self] in self?.updateKey() } }
    }

    func appeared() {}
    /// 窗口关了。
    func closed() {}
    func keyChanged() {}

    private func updateKey() {
        let isKey = window?.isKeyWindow == true
        guard isKey != self.isKey else { return }
        self.isKey = isKey
        keyChanged()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, !hasAppeared {
            hasAppeared = true
            appeared()
            keyChanged()
        } else if window == nil, hasAppeared {
            hasAppeared = false
            closed()
        }
        updateKey()
    }

    /// 全局菜单命令（⌘S、⌘T、⌘D……）广播到所有窗口，只让前台窗口响应。
    final func onCommand(_ name: Notification.Name, _ action: @escaping @MainActor () -> Void) {
        on(name) { [weak self] in if self?.isKey == true { action() } }
    }

    /// 命令通知里带着的内容要在通知送到的那一下取。
    final func onKeyNotification(_ name: Notification.Name, _ action: @escaping @MainActor ([AnyHashable: Any]) -> Void) {
        on(name, userInfo: { [weak self] info in if self?.isKey == true { action(info) } })
    }

    /// 窗口里看不见的接线（⌘W、关窗确认、标题栏外形）。
    final func wire(_ views: [NSView]) { views.forEach(addSubview) }

    /// 窗口标题跟着内容变（Dock 菜单、「窗口」菜单、调度中心里看到的）。
    final func bindTitle(_ read: @escaping @MainActor () -> String) {
        let title = WindowTitleView()
        addSubview(title)
        observe { title.title = read() }
    }

    /// 标题栏、内容卡、状态栏从上到下；没有状态栏时卡片下面留边。
    final func layOut(titleBar: NSView, content: NSView, footer: NSView? = nil, hostsExtension: Bool = false) {
        let card = CardView(content, hostsExtension: hostsExtension), box = NSView()
        box.setContentHuggingPriority(.init(1), for: .vertical)
        box.fill(with: card, insets: NSEdgeInsets(top: 0, left: UD.Layout.cardInset, bottom: 0, right: UD.Layout.cardInset))
        let bottom = NSView().pinned(height: UD.Layout.cardInset)
        fill(with: FillView(UDNSColor.pageBg))
        fill(with: UDDialogStack.group([titleBar, box, bottom] + [footer].compactMap { $0 }, spacing: 0))
        if let footer { observe(distinct: { [weak self] in self?.showsFooter ?? false }, apply: { isShown in
            footer.isHidden = !isShown
            bottom.isHidden = isShown
        }) }
    }

    var showsFooter: Bool { true }

    /// 只写一行标题的标题栏（纯展示，不挡拖动与双击），左右让开红绿灯。
    /// `badge`：标题右边的一个小标记。
    static func titleBar(_ text: String, badge: String? = nil) -> NSView {
        let title = WindowTitleLabel(monospaced: true), bar = NSView().pinned(height: WindowTitleBarView.height)
        title.text = text
        bar.fill(with: WindowDragHandle.DragView(fill: WS.canvasNSColor))
        guard let badge else {
            bar.fill(with: title, insets: NSEdgeInsets(top: 0, left: 80, bottom: 0, right: 80))
            return bar
        }
        let row = PassthroughView()
        let label = UDLabel(text, style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        row.fill(with: UDDialogStack.row([label, UDBadgeView(chip: badge, tint: nil)], spacing: 8))
        row.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(row)
        NSLayoutConstraint.activate([row.centerXAnchor.constraint(equalTo: bar.centerXAnchor), row.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
                                     row.widthAnchor.constraint(lessThanOrEqualTo: bar.widthAnchor, constant: -160)])
        return bar
    }
}
