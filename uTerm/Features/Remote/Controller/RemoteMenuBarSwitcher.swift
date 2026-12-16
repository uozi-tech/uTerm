#if os(macOS)
import AppKit
import Foundation

/// 主控端原生系统菜单栏实时切换器（供 uTerm 主进程原生独立窗与阶段 3 `uTermWindowProxy` 代理进程共用）：
/// - 当某个远端独立窗口成为 `keyWindow` 时，把 `NSApp.mainMenu` 热切换为远端 App 真实菜单栏；
/// - 失焦或切回 uTerm 普通窗口时瞬间还原 `baseMainMenu`；
/// - 鼠标悬停到深层子菜单时通过 `NSMenuDelegate` 触发按需懒加载并原地刷新，点击菜单项直接回传 `desktopMenuInvoke`。
@MainActor
final class RemoteMenuBarSwitcher: NSObject, NSMenuDelegate {
    static let shared = RemoteMenuBarSwitcher()

    struct ExtraAction {
        let title: String
        let action: @MainActor () -> Void
    }

    private final class InvokerBox: NSObject {
        let path: [Int]
        let title: String
        let handler: @MainActor ([Int], String) -> Void

        init(path: [Int], title: String, handler: @escaping @MainActor ([Int], String) -> Void) {
            self.path = path
            self.title = title
            self.handler = handler
        }
    }

    private final class ExtraActionBox: NSObject {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
    }

    private var baseMainMenu: NSMenu?
    private var activeOwnerID: ObjectIdentifier?
    private var currentOnRequestSubmenu: (@MainActor ([Int]) -> Void)?
    private var currentOnInvoke: (@MainActor ([Int], String) -> Void)?
    private var submenuByPath: [[Int]: NSMenu] = [:]
    private var pathByMenu: [ObjectIdentifier: [Int]] = [:]
    private var requestedSubmenus: Set<[Int]> = []

    private override init() { super.init() }

    /// 激活指定窗口所属远端 App 的实时镜像菜单栏。
    func activate(ownerID: ObjectIdentifier,
                  snapshot: RemoteDesktopMenuSnapshot,
                  macName: String,
                  extraAppActions: [ExtraAction] = [],
                  onRequestSubmenu: @escaping @MainActor ([Int]) -> Void,
                  onInvoke: @escaping @MainActor ([Int], String) -> Void) {
        if baseMainMenu == nil {
            baseMainMenu = NSApp.mainMenu
        }
        activeOwnerID = ownerID
        currentOnRequestSubmenu = onRequestSubmenu
        currentOnInvoke = onInvoke
        submenuByPath.removeAll()
        pathByMenu.removeAll()
        requestedSubmenus.removeAll()

        let mainMenu = buildMainMenu(from: snapshot, macName: macName, extraAppActions: extraAppActions)
        NSApp.mainMenu = mainMenu
    }

    /// 增量回填懒加载的深层子菜单（仅当前仍归 `ownerID` 时写入）。
    func applySubmenuUpdate(ownerID: ObjectIdentifier, path: [Int], items: [RemoteDesktopMenuItem]) {
        guard activeOwnerID == ownerID, let menu = submenuByPath[path] else { return }
        menu.removeAllItems()
        populate(menu: menu, with: items)
    }

    /// 失焦或窗口关闭时还原 uTerm 原始菜单栏（只释放属于自己的占用，避免误伤另一个已获焦的远端窗口）。
    func deactivate(ownerID: ObjectIdentifier) {
        guard activeOwnerID == ownerID else { return }
        activeOwnerID = nil
        currentOnRequestSubmenu = nil
        currentOnInvoke = nil
        submenuByPath.removeAll()
        pathByMenu.removeAll()
        requestedSubmenus.removeAll()
        if let baseMainMenu {
            NSApp.mainMenu = baseMainMenu
        }
    }

    /// 把 `RemoteDesktopMenuItem.modifiers` 轻量化位掩码还原为 AppKit `NSEvent.ModifierFlags`。
    nonisolated static func modifierFlags(from raw: UInt32) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if (raw & (1 << 0)) != 0 { flags.insert(.shift) }
        if (raw & (1 << 1)) != 0 { flags.insert(.option) }
        if (raw & (1 << 2)) != 0 { flags.insert(.control) }
        if (raw & (1 << 3)) != 0 { flags.insert(.command) }
        return flags
    }

    // MARK: - 构建 NSMenu

    func buildMainMenu(from snapshot: RemoteDesktopMenuSnapshot,
                       macName: String,
                       extraAppActions: [ExtraAction]) -> NSMenu {
        let root = NSMenu(title: "MainMenu")
        root.autoenablesItems = false

        for (index, top) in snapshot.items.enumerated() {
            let barTitle = (index == 0 && !snapshot.appName.isEmpty) ? snapshot.appName : top.title
            let barItem = NSMenuItem(title: barTitle, action: nil, keyEquivalent: "")
            let sub = NSMenu(title: barTitle)
            sub.autoenablesItems = false
            sub.delegate = self

            if let children = top.children, !children.isEmpty {
                populate(menu: sub, with: children)
            } else if top.hasSubmenu {
                registerLazySubmenu(sub, path: top.path)
            }

            if index == 0, !extraAppActions.isEmpty {
                if !sub.items.isEmpty { sub.addItem(.separator()) }
                let header = NSMenuItem(title: "uTerm · \(macName)", action: nil, keyEquivalent: "")
                header.isEnabled = false
                sub.addItem(header)
                for extra in extraAppActions {
                    let mi = NSMenuItem(title: extra.title, action: #selector(handleExtraAction(_:)), keyEquivalent: "")
                    mi.target = self
                    mi.representedObject = ExtraActionBox(extra.action)
                    sub.addItem(mi)
                }
            }

            barItem.submenu = sub
            root.addItem(barItem)
        }
        return root
    }

    private func populate(menu: NSMenu, with items: [RemoteDesktopMenuItem]) {
        for item in items {
            if item.isSeparator {
                menu.addItem(.separator())
                continue
            }
            let keyEq = item.keyEquivalent ?? ""
            let mi = NSMenuItem(title: item.title,
                                action: item.hasSubmenu ? nil : #selector(handleRemoteMenuInvoke(_:)),
                                keyEquivalent: keyEq)
            if !keyEq.isEmpty {
                mi.keyEquivalentModifierMask = Self.modifierFlags(from: item.modifiers)
            }
            mi.isEnabled = item.enabled
            mi.state = item.checked ? .on : .off

            if item.hasSubmenu {
                let sub = NSMenu(title: item.title)
                sub.autoenablesItems = false
                sub.delegate = self
                if let children = item.children, !children.isEmpty {
                    populate(menu: sub, with: children)
                } else {
                    registerLazySubmenu(sub, path: item.path)
                }
                mi.submenu = sub
            } else {
                mi.target = self
                if let onInvoke = currentOnInvoke {
                    mi.representedObject = InvokerBox(path: item.path, title: item.title, handler: onInvoke)
                }
            }
            menu.addItem(mi)
        }
    }

    private func registerLazySubmenu(_ menu: NSMenu, path: [Int]) {
        submenuByPath[path] = menu
        pathByMenu[ObjectIdentifier(menu)] = path
        let placeholder = NSMenuItem(title: String(localized: "正在加载…"), action: nil, keyEquivalent: "")
        placeholder.isEnabled = false
        menu.addItem(placeholder)
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let path = pathByMenu[ObjectIdentifier(menu)],
              !requestedSubmenus.contains(path) else { return }
        requestedSubmenus.insert(path)
        currentOnRequestSubmenu?(path)
    }

    // MARK: - 动作派发

    @objc private func handleRemoteMenuInvoke(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? InvokerBox else { return }
        box.handler(box.path, box.title)
    }

    @objc private func handleExtraAction(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? ExtraActionBox else { return }
        box.handler()
    }
}
#endif
