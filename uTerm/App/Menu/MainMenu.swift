import AppKit

/// 主菜单。窗口里的命令（分屏、保存、开标签）经 `NotificationCenter` 广播，由前台窗口自己认领；
/// 「写作工具」「自动填充」「听写」「表情与符号」「移动与调整大小」等系统项由 AppKit 补进编辑和窗口菜单。
///
/// 系统标准项的译文取自系统自己的用词，键用 `menu.` 开头：同样的短词在别处译法不同（「文件」在别处是名词复数）。
@MainActor
final class MainMenu: NSObject, NSMenuItemValidation {
    let menu = NSMenu()

    private let updater: AppUpdater
    private let openWindow = AppWindowOpener()
    private let servicesMenu = NSMenu(title: String(localized: "menu.services", defaultValue: "服务", comment: "系统菜单项：服务"))
    private var windowMenu = NSMenu()
    private var helpMenu = NSMenu()

    private final class Action: NSObject {
        let run: @MainActor () -> Void
        init(_ run: @escaping @MainActor () -> Void) { self.run = run }
    }

    init(updater: AppUpdater) {
        self.updater = updater
        super.init()
        windowMenu = makeWindowMenu()
        helpMenu = NSMenu(title: String(localized: "menu.help", defaultValue: "帮助", comment: "菜单栏标题：帮助"), items: [
            NSMenuItem(String(localized: "\(Self.appName)帮助", comment: "帮助菜单项，参数是 App 名"),
                       #selector(NSApplication.showHelp(_:)), "?"),
        ])
        var menus = [makeAppMenu(), makeFileMenu(), makeEditMenu(), makeViewMenu()]
        #if DEBUG
        menus.append(NSMenu(title: "Debug", items: [
            command("Tweaks…", "t", [.command, .control]) { [openWindow] in openWindow(id: "tweaks") },
        ]))
        #endif
        menu.items = (menus + [windowMenu, helpMenu]).map(NSMenuItem.init(submenu:))
    }

    /// 装上，同时登记由系统填充的几个菜单。AppKit 在启动时补系统项，所以要在 `NSApplication.run()` 之前。
    func install(on app: NSApplication) {
        app.mainMenu = menu
        app.servicesMenu = servicesMenu
        app.windowsMenu = windowMenu
        app.helpMenu = helpMenu
    }

    private static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? ProcessInfo.processInfo.processName
    }

    // MARK: - 各菜单

    private func makeAppMenu() -> NSMenu {
        var items = [command(String(localized: "关于 \(Self.appName)")) { [openWindow] in
            UserDefaults.standard.set(SettingsTabSelection.aboutMenuTarget, forKey: SettingsTabSelection.key)
            openWindow(id: SettingsWindow.id)
        }]
        if updater.isAvailable {
            items.append(NSMenuItem(String(localized: "检查更新…"), #selector(checkForUpdates(_:)), target: self))
        }
        items += [
            command(String(localized: "授权引导…")) { [openWindow] in openWindow(id: PermissionGuideWindow.id) },
            .separator(),
            command(String(localized: "设置…"), ",") { [openWindow] in openWindow(id: SettingsWindow.id) },
            .separator(),
            NSMenuItem(submenu: servicesMenu),
            .separator(),
            NSMenuItem(String(localized: "隐藏\(Self.appName)", comment: "系统菜单项，参数是 App 名"),
                       #selector(NSApplication.hide(_:)), "h"),
            NSMenuItem(String(localized: "menu.hideOthers", defaultValue: "隐藏其他", comment: "系统菜单项：隐藏其他 App"),
                       #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            NSMenuItem(String(localized: "menu.showAll", defaultValue: "全部显示", comment: "系统菜单项：显示所有 App"),
                       #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            command(String(localized: "转入后台")) { UTermLifecycleDelegate.moveToBackground() },
            .separator(),
            // 不直接用 `terminate(_:)`：系统会给这个动作自动配图标。
            command(String(localized: "完全退出 uTerm"), "q") { UTermLifecycleDelegate.quitCompletely() },
        ]
        return NSMenu(title: Self.appName, items: items)
    }

    private func makeFileMenu() -> NSMenu {
        NSMenu(title: String(localized: "menu.file", defaultValue: "文件", comment: "菜单栏标题：文件"), items: [
            command(String(localized: "新建窗口"), "n") { [openWindow] in openWindow(id: "welcome") },
            command(String(localized: "新建本机终端"), "n", [.command, .shift]) { [openWindow] in
                openWindow.newLocalShellAskingFirst()
            },
            post(String(localized: "新建终端标签页"), .newTerminalTab, "t"),
            // 这台 Mac 的 Code 窗口（每台主机一扇，开着就带到前台）。
            command(CodeTabButton.title) { CodeWindowRouter.shared.showCode(.local) },
            .separator(),
            // 控制台在这台 Mac 的 Code 窗口里（侧栏顶上一组）。
            command(String(localized: "打开控制台"), "k", [.command, .option]) { CodeWindowRouter.shared.showConsole() },
            .separator(),
            post(String(localized: "保存", comment: "保存按钮"), .savePreviewBuffer, "s"),
            .separator(),
            NSMenuItem(String(localized: "menu.close", defaultValue: "关闭", comment: "系统菜单项：关闭窗口"),
                       #selector(NSWindow.performClose(_:)), "w"),
        ])
    }

    private func makeEditMenu() -> NSMenu {
        NSMenu(title: String(localized: "menu.edit", defaultValue: "编辑", comment: "菜单栏标题：编辑"), items: [
            NSMenuItem(String(localized: "menu.undo", defaultValue: "撤销", comment: "系统菜单项"), Selector(("undo:")), "z"),
            NSMenuItem(String(localized: "menu.redo", defaultValue: "重做", comment: "系统菜单项"), Selector(("redo:")), "z",
                       [.command, .shift]),
            .separator(),
            NSMenuItem(String(localized: "menu.cut", defaultValue: "剪切", comment: "系统菜单项"), #selector(NSText.cut(_:)), "x"),
            NSMenuItem(String(localized: "menu.copy", defaultValue: "拷贝", comment: "系统菜单项"), #selector(NSText.copy(_:)), "c"),
            NSMenuItem(String(localized: "menu.paste", defaultValue: "粘贴", comment: "系统菜单项"), #selector(NSText.paste(_:)), "v"),
            NSMenuItem(String(localized: "menu.delete", defaultValue: "删除", comment: "系统菜单项"), #selector(NSText.delete(_:))),
            NSMenuItem(String(localized: "menu.selectAll", defaultValue: "全选", comment: "系统菜单项"),
                       #selector(NSResponder.selectAll(_:)), "a"),
        ])
    }

    private func makeViewMenu() -> NSMenu {
        NSMenu(title: String(localized: "menu.view", defaultValue: "显示", comment: "菜单栏标题：显示"), items: [
            post(String(localized: "向下分屏"), .splitFocusedPaneVertical, "d", [.command, .shift]),
            post(String(localized: "向右分屏"), .splitFocusedPaneHorizontal, "d"),
            .separator(),
            post(String(localized: "显示/隐藏文件"), .toggleLeftSidebar, "1", [.command, .option]),
            post(String(localized: "显示/隐藏 Agent"), .toggleRightInspector, "2", [.command, .option]),
        ])
    }

    /// 单实例窗口在这里各有一项，关着也能从这里打开；它们自己不进系统的窗口列表，免得列两遍。
    private func makeWindowMenu() -> NSMenu {
        let singles = AppWindows.shared.singleWindowKinds.map { kind in
            command(kind.title) { [openWindow] in openWindow(id: kind.id) }
        }
        return NSMenu(title: String(localized: "menu.window", defaultValue: "窗口", comment: "菜单栏标题：窗口"), items: [
            NSMenuItem(String(localized: "menu.minimize", defaultValue: "最小化", comment: "系统菜单项"),
                       #selector(NSWindow.performMiniaturize(_:)), "m"),
            NSMenuItem(String(localized: "menu.zoom", defaultValue: "缩放", comment: "系统菜单项：缩放窗口"),
                       #selector(NSWindow.performZoom(_:))),
            .separator(),
        ] + singles + [
            .separator(),
            NSMenuItem(String(localized: "menu.bringAllToFront", defaultValue: "前置全部窗口", comment: "系统菜单项"),
                       #selector(NSApplication.arrangeInFront(_:))),
        ])
    }

    // MARK: - 动作

    private func command(_ title: String, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command,
                         _ action: @escaping @MainActor () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title, #selector(runCommand(_:)), key, modifiers, target: self)
        item.representedObject = Action(action)
        return item
    }

    private func post(_ title: String, _ name: Notification.Name, _ key: String,
                      _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        command(title, key, modifiers) { NotificationCenter.default.post(name: name, object: nil) }
    }

    @objc private func runCommand(_ sender: NSMenuItem) { (sender.representedObject as? Action)?.run() }
    @objc private func checkForUpdates(_ sender: Any?) { updater.checkForUpdates() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        // 正在检查时禁用，防止连点。
        menuItem.action != #selector(checkForUpdates(_:)) || updater.canCheckForUpdates
    }
}

private extension NSMenu {
    convenience init(title: String, items: [NSMenuItem]) {
        self.init(title: title)
        self.items = items
    }
}

private extension NSMenuItem {
    convenience init(_ title: String, _ action: Selector, _ key: String = "",
                     _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) {
        self.init(title: title, action: action, keyEquivalent: key)
        keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        self.target = target
    }

    convenience init(submenu: NSMenu) {
        self.init(title: submenu.title, action: nil, keyEquivalent: "")
        self.submenu = submenu
    }
}
