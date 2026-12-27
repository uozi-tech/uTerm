import SwiftUI
import AppKit

extension NSUserInterfaceItemIdentifier {
    /// 终端容器视图标记；⌘W 焦点判定用（见 `WorkspaceCloseShortcut.focusRegion`）。
    static let utermTerminalRegion = NSUserInterfaceItemIdentifier("uterm.region.terminal")
    /// 编辑器 / 预览容器视图标记。
    static let utermPreviewRegion  = NSUserInterfaceItemIdentifier("uterm.region.preview")
}

enum WorkspaceCloseShortcut {
    /// 沿 firstResponder 的 superview 链找带标记的容器，归类焦点区。纯遍历，便于单测。
    static func focusRegion(forFirstResponder fr: NSView?) -> FocusRegion {
        var v = fr
        while let cur = v {
            if cur.identifier == .utermTerminalRegion { return .terminal }
            if cur.identifier == .utermPreviewRegion  { return .preview }
            v = cur.superview
        }
        return .unknown
    }

    static func focusRegion(in window: NSWindow) -> FocusRegion {
        focusRegion(forFirstResponder: window.firstResponder as? NSView)
    }
}

/// 在窗口里装一个 ⌘W 的本地 keyDown monitor：命中即消费，把关闭决策交给上层闭包。纯 ⌘W；⇧⌘W 等放行。
final class CloseShortcutMonitor: NSView {
    private let shouldIntercept: @MainActor (NSWindow) -> Bool
    private let onCloseShortcut: @MainActor (NSWindow) -> Void
    private nonisolated(unsafe) var monitor: Any?

    init(shouldIntercept: @escaping @MainActor (NSWindow) -> Bool = { _ in true }, onCloseShortcut: @escaping @MainActor (NSWindow) -> Void) {
        self.shouldIntercept = shouldIntercept
        self.onCloseShortcut = onCloseShortcut
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeMonitor()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window, event.window === window, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "w", shouldIntercept(window) else { return event }
            let close = onCloseShortcut
            // 不在事件分发栈内弹模态 / performClose：下一拍执行（避免重入）。
            Task { @MainActor in close(window) }
            return nil
        }
    }

    private nonisolated func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    deinit { removeMonitor() }
}
