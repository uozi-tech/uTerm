import AppKit
import Carbon.HIToolbox
import SwiftUI

/// 终端窗口里切标签、关标签的快捷键（同浏览器）：⌘1…⌘8 第几个、⌘9 最后一个、⇧⌘] / ⌃⇥ 下一个、⇧⌘[ / ⌃⇧⇥ 上一个、
/// ⇧⌘W 关整个标签。⌘W 只关当前那一格（`WorkspaceCloseShortcutInstaller`）。
///
/// 不进菜单栏：⌘1…⌘9 在欢迎窗口里另有用处（侧栏分区），菜单里的快捷键会盖过它。只在终端窗口是 key window 时接管。
nonisolated enum TerminalTabShortcut: Equatable {
    case select(index: Int)
    case selectLast
    case next
    case previous
    case closeTab

    /// 按物理键位认（`keyCode`）：⇧ 让 `]` 变成 `}`，不同键盘布局的字符也不一样。
    static func action(keyCode: Int, modifiers: NSEvent.ModifierFlags) -> TerminalTabShortcut? {
        let flags = modifiers.intersection([.command, .shift, .option, .control])
        let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8]
        switch flags {
        case .command:
            if let index = digits.firstIndex(of: keyCode) { return .select(index: index) }
            if keyCode == kVK_ANSI_9 { return .selectLast }
        case [.command, .shift]:
            if keyCode == kVK_ANSI_RightBracket { return .next }
            if keyCode == kVK_ANSI_LeftBracket { return .previous }
            if keyCode == kVK_ANSI_W { return .closeTab }
        case .control:
            if keyCode == kVK_Tab { return .next }
        case [.control, .shift]:
            if keyCode == kVK_Tab { return .previous }
        default:
            break
        }
        return nil
    }
}

/// 装一个只认本窗口按键的监听（同 `WorkspaceCloseShortcutInstaller`），把上面那几个快捷键交给 `perform`。
struct TerminalTabShortcutInstaller: NSViewRepresentable {
    let perform: @MainActor (TerminalTabShortcut, NSWindow) -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView(perform) }

    func updateNSView(_ nsView: MonitorView, context: Context) { nsView.perform = perform }

    final class MonitorView: NSView {
        var perform: @MainActor (TerminalTabShortcut, NSWindow) -> Void
        private nonisolated(unsafe) var monitor: Any?

        init(_ perform: @escaping @MainActor (TerminalTabShortcut, NSWindow) -> Void) {
            self.perform = perform
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else {
                removeMonitor()
                return
            }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      let action = TerminalTabShortcut.action(keyCode: Int(event.keyCode),
                                                              modifiers: event.modifierFlags)
                else { return event }
                let perform = self.perform
                // 下一拍做（关标签可能弹确认框，不在事件分发栈里弹）。
                Task { @MainActor in perform(action, window) }
                return nil
            }
        }

        private nonisolated func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit { removeMonitor() }
    }
}

extension TerminalWindowModel {
    /// 切标签数整条标签条（SSH 与本机一起数）；⇧⌘W 关当前整个标签（有程序在跑的先问）。
    func perform(_ shortcut: TerminalTabShortcut, window: NSWindow?) {
        switch shortcut {
        case .select(let index): strip.activate(at: index)
        case .selectLast: strip.activateLast()
        case .next: strip.activateAdjacent(offset: 1)
        case .previous: strip.activateAdjacent(offset: -1)
        case .closeTab:
            if let id = strip.activeID { requestCloseTab(id, window: window) }
        }
    }
}
