import AppKit
import SwiftUI
import UDesignKit

// 授权引导窗口（`PermissionGuideView`）的零件：分组、行、就地展开的步骤、标题栏与窗口定高。

enum PermissionGuideMetrics {
    static let windowWidth: CGFloat = 780
    /// 卡内左右边距。
    static let inset: CGFloat = 20
    static let columnSpacing: CGFloat = 32
    /// 总开关的下级项往里缩这么多。
    static let nestedInset: CGFloat = 14
    /// 行内按钮比标准 32 矮一档，行高由文字决定，不被按钮撑高。
    static let buttonHeight: CGFloat = 26
}

/// 一行：名称、可选的一句说明，右侧是开关、按钮或状态。没有自己名字的控件借这一行的。
final class PermissionGuideRow: NSView {
    var hint: String? {
        didSet {
            hintLabel.text = hint ?? ""
            hintLabel.isHidden = hint == nil
        }
    }

    private let hintLabel = UDLabel(style: .note, color: UDNSColor.text3, yieldsWidth: true)

    init(_ title: String, hint: String? = nil, nested: Bool = false, trailing: NSView) {
        self.hint = hint
        super.init(frame: .zero)
        hintLabel.text = hint ?? ""
        hintLabel.isHidden = hint == nil
        let text = UDDialogStack.group([UDLabel(title, yieldsWidth: true), hintLabel], spacing: 2)
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = UDDialogStack.row([text, trailing], spacing: 12)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: PermissionGuideMetrics.buttonHeight).isActive = true
        fill(with: row, insets: NSEdgeInsets(top: 6, left: nested ? PermissionGuideMetrics.nestedInset : 0, bottom: 6, right: 0))
        if trailing is NSControl { trailing.setAccessibilityLabel(title) }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// 某一行下面就地展开的说明与操作。要留意的用淡黄底，普通说明只描细边。
final class PermissionGuideNote: NSView {
    init(_ content: [NSView], isWarning: Bool = false) {
        super.init(frame: .zero)
        let box = isWarning ? FillView(UDNSColor.caution.withAlphaComponent(0.1)) : BorderedBox(NSView())
        box.wantsLayer = true
        box.layer?.cornerRadius = 8
        box.fill(with: UDDialogStack.group(content, spacing: 8), insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
        fill(with: box, insets: NSEdgeInsets(top: 0, left: PermissionGuideMetrics.nestedInset, bottom: 6, right: 0))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

extension PermissionKind {
    var title: String {
        switch self {
        case .notifications: String(localized: "通知", comment: "系统权限名称")
        case .localNetwork: String(localized: "本地网络", comment: "系统权限名称")
        case .screenCapture: String(localized: "屏幕录制", comment: "系统权限名称")
        case .control: String(localized: "键盘与鼠标", comment: "授权引导：允许远程操作这台 Mac 的键盘和鼠标")
        }
    }
}

extension View {
    /// 自绘标题栏、窗口高度随内容（`.windowResizability(.contentSize)`）时代替 `.ignoresSafeArea(.container, edges: .top)`。
    ///
    /// 窗口按「内容 + 顶部安全区」定高，内容却顶进了安全区，底下就会空出一条安全区高的白边（实测 32pt）。
    /// 把这段高度从底部扣回来，窗口正好等于内容。
    func contentSizedUnderTitleBar() -> some View {
        modifier(ContentSizedUnderTitleBar())
    }
}

/// 窗口底边低于可用区域时该挪到的 y；不用挪时为 nil。比可用区域还高时保住标题栏，不再往上顶。
nonisolated func contentSizedWindowOriginY(frame: NSRect, visible: NSRect) -> CGFloat? {
    guard frame.minY < visible.minY else { return nil }
    let y = min(visible.minY, visible.maxY - frame.height)
    return y > frame.minY ? y : nil
}

private struct ContentSizedUnderTitleBar: ViewModifier {
    @State private var topInset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .padding(.bottom, -topInset)
            .ignoresSafeArea(.container, edges: .top)
            .background { TitleBarHeightReader { topInset = $0 } }
    }
}

/// 从窗口读标题栏高度（`frame` 减 `contentLayoutRect`），不从 SwiftUI 几何量。
///
/// 在这个视图上量 `safeAreaInsets.top` 是自指的：底部扣回 t 之后量到的是 (标题栏 + t) / 2，
/// 每轮只把误差减半，要约 55 轮才收敛到 32；窗口一改尺寸读数又归零重来。真窗口里它一直收敛不完，
/// 主线程 100% 卡在 SwiftUI 更新里（授权引导窗口启动即弹，整个 app 卡死）。窗口的标题栏高度与内容无关，
/// 读一次就是终值。
private struct TitleBarHeightReader: NSViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView(onChange: onChange) }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: (CGFloat) -> Void
        private var reported: CGFloat?
        private var observers: [NSObjectProtocol] = []

        init(onChange: @escaping (CGFloat) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            guard let window else { return }
            let names: [Notification.Name] = [
                NSWindow.didResizeNotification,
                NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
            ]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                }
            }
            report()
        }

        /// 内容变高（展开步骤、打开总开关）时窗口往下长，小屏上底栏会伸到程序坞下面：整窗上移到刚好露全。
        private func keepBottomVisible(_ window: NSWindow) {
            guard let visible = window.screen?.visibleFrame,
                  let y = contentSizedWindowOriginY(frame: window.frame, visible: visible) else { return }
            window.setFrameOrigin(NSPoint(x: window.frame.minX, y: y))
        }

        private func report() {
            guard let window else { return }
            if window.isVisible { DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window else { return }
                self.keepBottomVisible(window)
            } }
            let height = window.frame.height - window.contentLayoutRect.height
            guard height != reported else { return }
            reported = height
            // 不在 AppKit / SwiftUI 布局过程中改 SwiftUI 状态。
            DispatchQueue.main.async { [onChange] in onChange(height) }
        }
    }
}
