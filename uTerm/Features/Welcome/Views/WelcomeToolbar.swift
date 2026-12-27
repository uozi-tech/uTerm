import AppKit
import SwiftUI
import UDesignKit

/// 欢迎窗口顶上两条：自绘标题栏（名字、全局转发入口，空白处拖动窗口）和工具栏（搜索、密钥、Code、本机终端、新建）。
///
/// 和整窗同底，只在最下面画一条线。
final class WelcomeHeader: SettingsSectionView {
    static let height = WindowTitleBarView.height + 40

    init(model: WelcomeModel) {
        super.init()
        let openWindow = AppWindowOpener()
        let forwarding = UDIconButtonView(systemImage: "arrow.left.arrow.right", accessibilityName: String(localized: "全局端口转发")) {
            openWindow(id: "global-forwarding")
        }
        forwarding.toolTip = String(localized: "全局端口转发")
        // 纯展示，不接鼠标：否则会截走标题栏上的双击（缩放）和拖动。
        let name = PassthroughView()
        name.fill(with: UDLabel("uTerm", style: UDTextStyle(size: 13, line: 18, weight: .medium), color: UDNSColor.text2, lines: 1))
        let titleBar = NSView().pinned(height: WindowTitleBarView.height)
        titleBar.fill(with: WindowDragHandle.DragView(fill: WS.panelNSColor))
        for view in [name, forwarding] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            titleBar.addSubview(view)
            view.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            // 左边让给红绿灯。
            name.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 84),
            forwarding.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -8),
        ])

        let search = UDSearchFieldView(text: model.filter.query) { model.filter.query = $0 }
        observe { [weak search] in
            if search?.text != model.filter.query { search?.text = model.filter.query }
        }
        let keys = UDButtonView(String(localized: "密钥", comment: "工具栏按钮：打开密钥管理"), style: .secondary, systemImage: "key") {
            openWindow(id: "keys")
        }
        // 「Code」是名字，各语言都不翻译。
        let code = UDButtonView("Code", style: .secondary, systemImage: CodeTabButton.icon) { CodeWindowRouter.shared.showCode(.local) }
        code.toolTip = String(localized: "打开这台 Mac 的 Code")
        let shell = UDButtonView(String(localized: "本机终端"), style: .secondary, systemImage: "terminal") { openWindow.newLocalShellAskingFirst() }
        shell.toolTip = String(localized: "新建本机终端（⇧⌘N）")
        let add = UDButtonView(String(localized: "新建", comment: "工具栏按钮：新建主机"), systemImage: "plus") { model.formRoute = .new }
        search.setContentHuggingPriority(.init(1), for: .horizontal)
        let toolbar = NSView()
        toolbar.fill(with: UDDialogStack.row([search, keys, code, shell, add], spacing: 10), insets: NSEdgeInsets(top: 0, left: 12, bottom: 7, right: 8))
        fill(with: UDDialogStack.group([titleBar, toolbar.pinned(height: 39), FillView.hairline()], spacing: 0))
    }
}

// MARK: - 阻止开屏自动聚焦

/// 阻止宿主窗口在出现时把键盘焦点自动交给第一个文本框（欢迎页搜索框）。
///
/// macOS 在窗口成为 key 时会自动选中第一个可成为第一响应者的文本框，导致搜索框
/// 「开屏即高亮聚焦」。此修饰器在窗口初次挂载时把 `initialFirstResponder` 抢占给一个
/// 零尺寸占位视图，使 AppKit 根本不会去聚焦搜索框那个文本框——搜索框只在用户主动
/// 点按时才聚焦（⌘K 现在打开命令面板，不再聚焦搜索框）。仅初次生效，之后不再干预
/// （不会抢走用户后续主动选中的焦点）。
///
/// 之所以「抢占」而非「先聚焦再退掉」：一旦文本框成为第一响应者，AppKit 会安装窗口共享
/// 的字段编辑器（`NSTextView`）；之后用 `makeFirstResponder(nil)` 退掉它会拆除
/// `NSTextInputContext`，该过程在主线程（user-interactive QoS）上同步等待更低 QoS 的
/// 文本输入服务，触发 Thread Performance Checker 的优先级反转「Hang Risk」告警。从源头
/// 不让它聚焦，就没有这次拆除、也就没有告警，同时省掉脆弱的 0.1s 延迟兜底。
private struct DisableInitialAutoFocus: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ResignView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    /// 零尺寸、可成为第一响应者但不接收任何文本输入的占位视图。窗口初次挂载时抢占
    /// `initialFirstResponder`，把初次焦点引到自己身上，AppKit 便不会自动聚焦搜索框。
    private final class ResignView: NSView {
        private var didClaim = false

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !didClaim else { return }
            didClaim = true
            // 指向自己，而不是留空：留空（nil）等于让 AppKit 自动挑第一个文本框。
            window.initialFirstResponder = self
            // 若窗口已是 key，initialFirstResponder 不会再被读取，这里直接抢占；仅当
            // 当前还没有有意义的焦点（首响应者仍是窗口自身）时才抢，避免误伤已聚焦项。
            if window.firstResponder === window {
                window.makeFirstResponder(self)
            }
        }
    }
}

extension View {
    /// 阻止窗口开屏时自动聚焦第一个控件（见 `DisableInitialAutoFocus`）。
    func disablesInitialAutoFocus() -> some View {
        // 放在左上角：按 Tab 从占位视图往后找，才会落到第一个控件上；居中的话会从窗口中间开始。
        background(alignment: .topLeading) {
            DisableInitialAutoFocus().frame(width: 0, height: 0).allowsHitTesting(false)
        }
    }
}
