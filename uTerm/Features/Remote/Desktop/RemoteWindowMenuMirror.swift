#if os(macOS)
import AppKit
import ApplicationServices
import Foundation

/// 被控端原生系统菜单栏抓取与远程触发器：
/// - 通过辅助功能（`AXUIElement`，依赖已有的 `com.apple.axserver` 权限）读取目标窗口所属 App 的 `kAXMenuBarAttribute`。
/// - 顶层拉取跳过第 0 个 Apple 苹果菜单，默认拉取顶层菜单 + 第一层子菜单；二级及以下子菜单标 `hasSubmenu = true`，
///   等主控端鼠标悬停展开时按 `path` 懒加载，保证毫秒级响应且不阻塞。
/// - 收到 `desktopMenuInvoke` 时按路径精确定位并核对标题后执行 `kAXPressAction`，全程不移动远端鼠标、不打断 Mac 前台。
nonisolated enum RemoteWindowMenuMirror {
    /// 与 `RemoteDesktopMenuItem.modifiers` 约定的轻量修饰键位掩码（跨进程/跨平台无 AppKit 依赖）。
    struct ModifierFlags: OptionSet, Sendable {
        let rawValue: UInt32
        static let shift   = ModifierFlags(rawValue: 1 << 0)
        static let option  = ModifierFlags(rawValue: 1 << 1)
        static let control = ModifierFlags(rawValue: 1 << 2)
        static let command = ModifierFlags(rawValue: 1 << 3)
    }

    private static let axTimeoutSeconds: Float = 1.2
    private static let maxItemsPerMenu = 96

    /// 按窗口号抓取所属 App 的菜单栏或指定子菜单快照。窗口不存在或无辅助功能权限时返回 nil。
    static func snapshot(windowID: UInt32, path: [Int]? = nil) -> RemoteDesktopMenuSnapshot? {
        guard let entry = RemoteDesktopWindows.viewed(id: windowID)?.entry else { return nil }
        return snapshot(pid: entry.pid, appName: entry.app, path: path)
    }

    /// 按进程号抓取菜单栏（`path == nil`）或指定子菜单（`path != nil`）。
    static func snapshot(pid: pid_t, appName: String, path: [Int]? = nil) -> RemoteDesktopMenuSnapshot? {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeoutSeconds)
        guard let menuBar = copyElement(app, attribute: kAXMenuBarAttribute) else { return nil }

        if let path, !path.isEmpty {
            guard Self.isMirroredPath(path) else { return nil }
            guard let targetItem = resolveMenuItem(in: menuBar, path: path),
                  let submenu = firstSubmenu(of: targetItem) else {
                return RemoteDesktopMenuSnapshot(appName: appName, path: path, items: [])
            }
            let children = readMenuChildren(submenu, parentPath: path, depthRemaining: 0)
            return RemoteDesktopMenuSnapshot(appName: appName, path: path, items: children)
        }

        let barChildren = copyChildren(menuBar)
        guard barChildren.count > 1 else { return nil }
        var topItems: [RemoteDesktopMenuItem] = []
        // 索引 0 为系统  苹果菜单，从索引 1（App 菜单、文件、编辑、视图…）开始镜像。
        for idx in 1..<min(barChildren.count, 24) {
            let barItem = barChildren[idx]
            let title = copyString(barItem, attribute: kAXTitleAttribute) ?? ""
            if title.isEmpty { continue }
            let itemPath = [idx]
            let submenu = firstSubmenu(of: barItem)
            let children = submenu.map { readMenuChildren($0, parentPath: itemPath, depthRemaining: 0) }
            topItems.append(RemoteDesktopMenuItem(
                title: title,
                path: itemPath,
                enabled: copyBool(barItem, attribute: kAXEnabledAttribute) ?? true,
                isSeparator: false,
                checked: false,
                keyEquivalent: nil,
                modifiers: 0,
                hasSubmenu: submenu != nil,
                children: children
            ))
        }
        guard !topItems.isEmpty else { return nil }
        return RemoteDesktopMenuSnapshot(appName: appName, path: nil, items: topItems)
    }

    /// 按窗口号原地触发指定路径的菜单项（核对 `expectedTitle` 防动态菜单移位误点）。
    @discardableResult
    static func invoke(windowID: UInt32, path: [Int], expectedTitle: String) -> Bool {
        guard let entry = RemoteDesktopWindows.viewed(id: windowID)?.entry else { return false }
        return invoke(pid: entry.pid, path: path, expectedTitle: expectedTitle)
    }

    @discardableResult
    static func invoke(pid: pid_t, path: [Int], expectedTitle: String) -> Bool {
        guard pid > 0, isMirroredPath(path), pid != ProcessInfo.processInfo.processIdentifier else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeoutSeconds)
        guard let menuBar = copyElement(app, attribute: kAXMenuBarAttribute),
              let item = resolveMenuItem(in: menuBar, path: path) else {
            return false
        }
        let actualTitle = copyString(item, attribute: kAXTitleAttribute) ?? ""
        if !expectedTitle.isEmpty, actualTitle != expectedTitle {
            // 动态菜单移位时尝试在同级子菜单里按标题兜底查找一次。
            if path.count >= 2,
               let parent = resolveMenuItem(in: menuBar, path: Array(path.dropLast())),
               let submenu = firstSubmenu(of: parent),
               let fallback = copyChildren(submenu).first(where: { copyString($0, attribute: kAXTitleAttribute) == expectedTitle }) {
                guard copyBool(fallback, attribute: kAXEnabledAttribute) ?? true else { return false }
                return AXUIElementPerformAction(fallback, kAXPressAction as CFString) == .success
            }
            return false
        }
        guard copyBool(item, attribute: kAXEnabledAttribute) ?? true else { return false }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    /// 只认镜像出去的那部分：顶层第 0 项是苹果菜单（关机、注销、锁屏、强制退出），快照里不给，触发也不认——
    /// 独立键鼠的窗口流本来只能操作那扇窗口，不能借它所属 App 的菜单栏去按系统级的项。
    static func isMirroredPath(_ path: [Int]) -> Bool {
        guard let first = path.first else { return false }
        return first >= 1 && path.allSatisfy { $0 >= 0 }
    }

    /// 把 macOS 辅助功能 `kAXMenuItemCmdModifiersAttribute` 位掩码转为 `ModifierFlags.rawValue`。
    /// Apple AX 规范：0 表示仅 ⌘；bit0=Shift(1), bit1=Option(2), bit2=Control(4), bit3=不含 Command(8)。
    static func mapAXModifiers(_ rawAX: Int?, hasKeyEquivalent: Bool) -> UInt32 {
        guard hasKeyEquivalent else { return 0 }
        let bits = rawAX ?? 0
        var flags: ModifierFlags = []
        if (bits & (1 << 0)) != 0 { flags.insert(.shift) }
        if (bits & (1 << 1)) != 0 { flags.insert(.option) }
        if (bits & (1 << 2)) != 0 { flags.insert(.control) }
        if (bits & (1 << 3)) == 0 { flags.insert(.command) }
        return flags.rawValue
    }

    // MARK: - AX 遍历辅助

    private static func readMenuChildren(_ menu: AXUIElement, parentPath: [Int], depthRemaining: Int) -> [RemoteDesktopMenuItem] {
        let elements = copyChildren(menu)
        var result: [RemoteDesktopMenuItem] = []
        result.reserveCapacity(min(elements.count, maxItemsPerMenu))
        for idx in 0..<min(elements.count, maxItemsPerMenu) {
            let el = elements[idx]
            let title = copyString(el, attribute: kAXTitleAttribute) ?? ""
            let itemPath = parentPath + [idx]
            let submenu = firstSubmenu(of: el)
            if title.isEmpty && submenu == nil {
                // 分隔线在 AX 中表现为无标题无子菜单的 AXMenuItem；避免连续重复分隔线。
                if result.last?.isSeparator != true && !result.isEmpty {
                    result.append(RemoteDesktopMenuItem(title: "", path: itemPath, enabled: false, isSeparator: true))
                }
                continue
            }
            let enabled = copyBool(el, attribute: kAXEnabledAttribute) ?? true
            let mark = copyString(el, attribute: kAXMenuItemMarkCharAttribute) ?? ""
            let cmdChar = copyString(el, attribute: kAXMenuItemCmdCharAttribute)
            let keyEq = (cmdChar?.isEmpty == false) ? cmdChar?.lowercased() : nil
            let axMods = copyInt(el, attribute: kAXMenuItemCmdModifiersAttribute)
            let modifiers = mapAXModifiers(axMods, hasKeyEquivalent: keyEq != nil)
            let nested: [RemoteDesktopMenuItem]? = if let submenu, depthRemaining > 0 {
                readMenuChildren(submenu, parentPath: itemPath, depthRemaining: depthRemaining - 1)
            } else {
                nil
            }
            result.append(RemoteDesktopMenuItem(
                title: title,
                path: itemPath,
                enabled: enabled,
                isSeparator: false,
                checked: !mark.isEmpty,
                keyEquivalent: keyEq,
                modifiers: modifiers,
                hasSubmenu: submenu != nil,
                children: nested
            ))
        }
        while result.last?.isSeparator == true { _ = result.popLast() }
        return result
    }

    private static func resolveMenuItem(in menuBar: AXUIElement, path: [Int]) -> AXUIElement? {
        guard let first = path.first else { return nil }
        let topChildren = copyChildren(menuBar)
        guard first >= 0, first < topChildren.count else { return nil }
        var current = topChildren[first]
        for idx in path.dropFirst() {
            guard let submenu = firstSubmenu(of: current) else { return nil }
            let items = copyChildren(submenu)
            guard idx >= 0, idx < items.count else { return nil }
            current = items[idx]
        }
        return current
    }

    private static func firstSubmenu(of item: AXUIElement) -> AXUIElement? {
        let children = copyChildren(item)
        return children.first { copyString($0, attribute: kAXRoleAttribute) == (kAXMenuRole as String) }
    }

    private static func copyChildren(_ element: AXUIElement) -> [AXUIElement] {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw) == .success,
              let list = raw as? [AXUIElement] else { return [] }
        return list
    }

    private static func copyElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let value = raw, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func copyString(_ element: AXUIElement, attribute: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
        return raw as? String
    }

    private static func copyBool(_ element: AXUIElement, attribute: String) -> Bool? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
        if let n = raw as? NSNumber { return n.boolValue }
        return nil
    }

    private static func copyInt(_ element: AXUIElement, attribute: String) -> Int? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }
}
#endif
