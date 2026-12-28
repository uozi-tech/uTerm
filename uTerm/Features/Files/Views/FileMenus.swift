import AppKit

/// 远程文件的右键菜单，独立 SFTP 窗口与工作区侧栏共用。给了哪些动作就出哪些项。
///
/// 文件动作的叫法、图标、顺序统一取 `RemoteFileAction`：预览 · 打开 · 打开方式 ▸ · 下载…
@MainActor
enum FileMenus {
    struct Actions {
        /// 拷贝路径用。
        var currentPath: String
        var onActivate: @MainActor (RemoteEntry) -> Void
        var onOpenWorkspace: (@MainActor () -> Void)?
        /// 内置编辑器，只有工作区有。
        var onPreview: (@MainActor (RemoteEntry) -> Void)?
        /// 交给本机应用打开、保存自动回传。
        var onOpen: (@MainActor (RemoteEntry, ExternalOpenCoordinator.Route) -> Void)?
        /// 只会收到文件，不含文件夹。
        var onDownload: @MainActor ([RemoteEntry]) -> Void
        var onShowInfo: (@MainActor (RemoteEntry) -> Void)?
        var onRename: @MainActor (RemoteEntry) -> Void
        var onPermissions: @MainActor (RemoteEntry) -> Void
        var onDelete: @MainActor ([RemoteEntry]) -> Void
    }

    /// - Parameter targets: 菜单作用于哪些条目；多选时只留能对一组做的事。
    static func menu(for entry: RemoteEntry, targets: [RemoteEntry], actions: Actions) -> NSMenu {
        let menu = NSMenu()
        let groups = targets.count > 1 ? batch(targets, actions) : single(entry, actions)
        menu.items = Array(groups.filter { !$0.isEmpty }.joined(separator: [.separator()]))
        return menu
    }

    private static func batch(_ targets: [RemoteEntry], _ actions: Actions) -> [[NSMenuItem]] {
        let files = targets.filter { !$0.isDirectory }
        return [
            files.isEmpty ? [] : [.run(String(localized: "下载 \(files.count) 个文件…"), symbol: RemoteFileAction.download.systemImage) { actions.onDownload(files) }],
            [.run(String(localized: "拷贝名称"), symbol: "doc.on.clipboard") { Pasteboard.copy(targets.map(\.name).joined(separator: "\n")) },
             .run(String(localized: "拷贝路径"), symbol: "doc.on.doc") {
                 Pasteboard.copy(targets.map { FileBrowserModel.join(actions.currentPath, $0.name) }.joined(separator: "\n"))
             }],
            [.run(String(localized: "删除 \(targets.count) 项"), symbol: "trash") { actions.onDelete(targets) }],
        ]
    }

    private static func single(_ entry: RemoteEntry, _ actions: Actions) -> [[NSMenuItem]] {
        var open: [NSMenuItem] = []
        if entry.isDirectory {
            open.append(.run(String(localized: "进入"), symbol: "arrow.forward.circle") { actions.onActivate(entry) })
        } else {
            if let onPreview = actions.onPreview { open.append(item(.preview) { onPreview(entry) }) }
            if let onOpen = actions.onOpen {
                open.append(item(.open) { onOpen(entry, .preferred) })
                open.append(openWith(path: entry.name) { onOpen(entry, $0) })
            }
            open.append(item(.download) { actions.onDownload([entry]) })
        }
        if let onOpenWorkspace = actions.onOpenWorkspace { open.append(.run(String(localized: "在工作区打开"), symbol: "terminal") { onOpenWorkspace() }) }

        let copyPath = NSMenuItem(title: String(localized: "拷贝路径"), action: nil, keyEquivalent: "")
        copyPath.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        let paths = NSMenu()
        paths.items = [.run(String(localized: "完整路径")) { Pasteboard.copy(FileBrowserModel.join(actions.currentPath, entry.name)) },
                       .run(String(localized: "父目录")) { Pasteboard.copy(actions.currentPath) }]
        copyPath.submenu = paths
        return [
            open,
            (actions.onShowInfo.map { show in [.run(String(localized: "显示简介"), symbol: "info.circle") { show(entry) }] } ?? [])
                + [.run(String(localized: "重命名"), symbol: "pencil") { actions.onRename(entry) },
                   .run(String(localized: "权限设置…"), symbol: "lock") { actions.onPermissions(entry) }],
            [.run(String(localized: "拷贝名称"), symbol: "doc.on.clipboard") { Pasteboard.copy(entry.name) }, copyPath],
            [.run(String(localized: "删除"), symbol: "trash") { actions.onDelete([entry]) }],
        ]
    }

    private static func item(_ action: RemoteFileAction, _ run: @escaping @MainActor () -> Void) -> NSMenuItem {
        .run(action.title, symbol: action.systemImage, run)
    }

    /// 「打开方式 ▸」。候选应用要问系统，展开时才列。
    static func openWith(path: String, onChoose: @escaping @MainActor (ExternalOpenCoordinator.Route) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: RemoteFileAction.openWith.title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: RemoteFileAction.openWith.systemImage, accessibilityDescription: nil)
        let choices = OpenWithMenu(path: path, onChoose: onChoose)
        item.submenu = choices.menu
        item.representedObject = choices   // 菜单只弱引用它
        return item
    }

    /// 展开时才列候选的那张菜单；菜单只弱引用它，用的地方要留着。
    final class OpenWithMenu: NSObject, NSMenuDelegate {
        let menu = NSMenu()
        private let path: String
        private let onChoose: @MainActor (ExternalOpenCoordinator.Route) -> Void

        init(path: String, onChoose: @escaping @MainActor (ExternalOpenCoordinator.Route) -> Void) {
            self.path = path
            self.onChoose = onChoose
            super.init()
            menu.delegate = self
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            for choice in OpenWithChoices.choices(forPath: path) {
                if choice.route == .chooseApplication { menu.addItem(.separator()) }
                let item = NSMenuItem.run(choice.title) { [onChoose] in onChoose(choice.route) }
                if let application = choice.applicationURL {
                    let icon = NSWorkspace.shared.icon(forFile: application.path)
                    icon.size = NSSize(width: 16, height: 16)
                    item.image = icon
                }
                menu.addItem(item)
            }
        }
    }
}

/// 删除确认框的文案。
enum SFTPDeletePrompt {
    static func title(_ entries: [RemoteEntry]) -> String {
        entries.count > 1
            ? String(localized: "删除选中的 \(entries.count) 项？")
            : String(localized: "删除「\(RemoteName.isolated(entries.first?.name ?? ""))」？")
    }

    static func message(_ entries: [RemoteEntry]) -> String {
        if entries.count > 1 {
            return entries.contains(where: \.isDirectory)
                ? String(localized: "选中的文件和文件夹（包括其中的内容）将被永久删除。")
                : String(localized: "选中的文件将被永久删除。")
        }
        return entries.first?.isDirectory == true
            ? String(localized: "该文件夹及其内容将被永久删除。")
            : String(localized: "该文件将被永久删除。")
    }
}
