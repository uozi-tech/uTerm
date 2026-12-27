import AppKit

nonisolated enum PreviewTabCloseScope {
    case selected
    case others
    case tabsToRight
    case all
}

/// 根据右键命中的标签和当前顺序生成关闭队列。保持为纯值逻辑，便于覆盖边界条件，
/// 具体关闭仍交给上层的未保存确认流程。
nonisolated enum PreviewTabMenuPlanner {
    static func closeTargets(
        for scope: PreviewTabCloseScope,
        targetID: UUID,
        orderedIDs: [UUID]
    ) -> [UUID] {
        guard let targetIndex = orderedIDs.firstIndex(of: targetID) else { return [] }

        switch scope {
        case .selected:
            return [targetID]
        case .others:
            return orderedIDs.filter { $0 != targetID }
        case .tabsToRight:
            let nextIndex = orderedIDs.index(after: targetIndex)
            return Array(orderedIDs[nextIndex...])
        case .all:
            return orderedIDs
        }
    }
}

/// 预览标签的右键菜单。**这里的 id 全部是标签 id，不是文档 id**：同一个文件可以在两个组里各有一个标签，关的是标签。
@MainActor
enum PreviewTabMenu {
    /// - Parameter orderedTabIDs: 本组的标签顺序（「关闭其他 / 关闭右侧」的作用域）。
    static func make(buffer: FileBuffer, isTransient: Bool, targetTabID: UUID, orderedTabIDs: [UUID], onKeepOpen: @escaping () -> Void, onRequestClose: @escaping (UUID) -> Void) -> NSMenu {
        func close(_ title: String, _ symbol: String, _ scope: PreviewTabCloseScope) -> NSMenuItem {
            let targets = PreviewTabMenuPlanner.closeTargets(for: scope, targetID: targetTabID, orderedIDs: orderedTabIDs)
            return .run(title, symbol: symbol, isEnabled: !targets.isEmpty) { targets.forEach(onRequestClose) }
        }
        let path = buffer.remotePath, size = buffer.byteSize, name = buffer.displayName, menu = NSMenu()
        if isTransient { menu.items += [.run(String(localized: "保留标签页"), symbol: "pin", { onKeepOpen() }), .separator()] }
        menu.items += [
            close(String(localized: "关闭"), "xmark", .selected), close(String(localized: "关闭其他标签页"), "xmark.square", .others),
            close(String(localized: "关闭右侧标签页"), "arrow.right.to.line", .tabsToRight), close(String(localized: "关闭所有标签页"), "xmark.rectangle", .all),
            .separator(),
            // 与文件右键同一套叫法（`RemoteFileAction`）；标签本身就是「预览」，这里不再重复。
            .run(RemoteFileAction.open.title, symbol: RemoteFileAction.open.systemImage) { RemoteFileCommand.open(path: path, route: .preferred).post() },
            FileMenus.openWith(path: path) { RemoteFileCommand.open(path: path, route: $0).post() },
            .run(RemoteFileAction.download.title, symbol: RemoteFileAction.download.systemImage) { RemoteFileCommand.download(path: path, size: size).post() },
            .separator(),
            .run(String(localized: "拷贝文件名"), symbol: "doc.on.clipboard") { Pasteboard.copy(name) },
            .run(String(localized: "拷贝路径"), symbol: "doc.on.doc") { Pasteboard.copy(path) },
        ]
        return menu
    }
}
