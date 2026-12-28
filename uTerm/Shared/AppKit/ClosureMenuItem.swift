import AppKit

extension NSMenuItem {
    /// 选中就执行闭包的菜单项。
    static func run(_ title: String, symbol: String? = nil, isOn: Bool = false, isEnabled: Bool = true, _ action: @escaping @MainActor () -> Void) -> NSMenuItem {
        let target = MenuAction(action)
        let item = NSMenuItem(title: title, action: isEnabled ? #selector(MenuAction.fire) : nil, keyEquivalent: "")
        item.target = target
        item.representedObject = target   // `target` 是弱引用
        item.state = isOn ? .on : .off
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    private final class MenuAction: NSObject {
        private let action: @MainActor () -> Void
        init(_ action: @escaping @MainActor () -> Void) { self.action = action }
        @objc func fire() { action() }
    }
}
