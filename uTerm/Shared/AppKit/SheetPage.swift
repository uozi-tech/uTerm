import AppKit
import UDesignKit

/// 从窗口顶上滑下来的一张单子，或独立小面板的内容：宽度固定，高度跟着内容走。
///
/// 按钮的回车、Esc 用 `keyEquivalent` 接。
class SheetPage: SettingsSectionView {
    /// 收起后调一次，不论怎么收起的。
    var onDismiss: (() -> Void)?

    init(width: CGFloat) {
        super.init()
        fill(with: FillView(UDNSColor.panel))
        _ = pinned(width: width)
    }

    final func setContent(_ rows: [NSView], spacing: CGFloat = 14, padding: CGFloat = 20) {
        fill(with: UDDialogStack.group(rows, spacing: spacing), insets: NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding))
    }

    final func present(on window: NSWindow?) {
        guard let window else { return }
        layoutSubtreeIfNeeded()
        let sheet = NSWindow(contentRect: NSRect(origin: .zero, size: fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.contentView = self
        window.beginSheet(sheet) { [self] _ in onDismiss?() }
    }

    final func dismiss() {
        guard let window else { return }
        window.sheetParent?.endSheet(window)
    }

    /// 内容长高、变矮（出错说明、换了一步）时窗口跟着变，顶边不动。
    override func layout() {
        super.layout()
        guard let window, window.contentView === self else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, window.contentView === self else { return }
            let height = fittingSize.height
            guard height > 0, abs(height - window.frame.height) > 0.5 else { return }
            var frame = window.frame
            frame.origin.y += frame.height - height
            frame.size.height = height
            window.setFrame(frame, display: true)
        }
    }

    /// 标题一行；`buttons` 靠右的按钮行。
    static func title(_ text: String) -> UDLabel { UDLabel(text, style: UDTextStyle(size: 15, line: 20, weight: .semibold), yieldsWidth: true) }
    static func buttons(_ buttons: [NSView]) -> NSView { UDDialogStack.row([UDDialogStack.spacer()] + buttons, spacing: 8) }

    final func cancelButton(_ title: String = String(localized: "取消"), _ action: (() -> Void)? = nil) -> UDButtonView {
        let button = UDButtonView(title, style: .secondary, onPress: action ?? { [weak self] in self?.dismiss() })
        button.keyEquivalent = "\u{1b}"
        return button
    }

    final func defaultButton(_ title: String, _ action: (() -> Void)? = nil) -> UDButtonView {
        let button = UDButtonView(title, onPress: action ?? { [weak self] in self?.dismiss() })
        button.keyEquivalent = "\r"
        return button
    }
}

/// 独立浮在最上面、不把 App 带到前台的小面板（配对、加入设备组的核对码）。没开任何窗口也能弹。
@MainActor
final class FloatingPromptPanel {
    private let panel: NSPanel

    init(_ page: SheetPage) {
        page.layoutSubtreeIfNeeded()
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: page.fittingSize), styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = page
        panel.center()
        // 弹出即成为 key 窗口，输码格子直接收键、第一位高亮，不用先点一下。`makeKey` 不激活 App。
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    /// 系统验证框（另一个进程的窗口）关掉之后，key 窗口不一定回到这里：重新要回来，接着打字就能重输。
    func refocus() { if panel.isVisible { panel.makeKey() } }

    func close() { panel.orderOut(nil) }
}
