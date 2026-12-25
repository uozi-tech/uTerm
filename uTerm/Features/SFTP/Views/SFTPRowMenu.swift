import SwiftUI
import UDesignKit
import AppKit

/// 右键菜单行为集合：独立 SFTP 窗口与工作区侧栏共用同一套 `SFTPRowMenu`，靠这个
/// 结构注入两处差异。可选闭包为 nil 时对应菜单项自动隐藏（例：独立窗口没有编辑器 →
/// `onPreview == nil` → 不显示「预览」；侧栏无检视器 → 不显示「显示简介」）。
///
/// 文件动作的叫法 / 图标 / 顺序统一取 `RemoteFileAction`：预览 · 打开 · 打开方式 ▸ · 下载…
struct SFTPRowActions {
    /// 当前所在目录的绝对路径——「拷贝路径」据此拼完整路径 / 父目录。
    var currentPath: String
    /// 在某一行上点右键时菜单作用于哪些条目（多选时是整组，见 `RemoteRowSelection.targets`）。
    var targets: (RemoteEntry) -> [RemoteEntry] = { [$0] }

    /// 双击 / 回车：目录 = 进入；文件 = 所在窗口的主动作（工作区 = 预览，独立窗口 = 打开）。
    var onActivate: (RemoteEntry) -> Void
    /// 在工作区打开（独立窗口专属；nil 隐藏）。
    var onOpenWorkspace: (() -> Void)? = nil
    /// 预览：内置编辑器（只有工作区有；nil 隐藏）。
    var onPreview: ((RemoteEntry) -> Void)? = nil
    /// 打开 / 打开方式 ▸：本机应用打开、保存自动回传（nil 隐藏两项）。
    var onOpen: ((RemoteEntry, ExternalOpenCoordinator.Route) -> Void)? = nil
    /// 下载…：另存到本地（nil 隐藏）。只会收到文件，不含文件夹。
    var onDownload: (([RemoteEntry]) -> Void)? = nil
    /// 显示简介（选中并确保检视器可见；侧栏无检视器 → nil 隐藏）。
    var onShowInfo: ((RemoteEntry) -> Void)? = nil
    var onRename: (RemoteEntry) -> Void
    var onPermissions: (RemoteEntry) -> Void
    var onDelete: ([RemoteEntry]) -> Void
}

/// 文件 / 文件夹右键菜单内容（对齐设计稿 `pages/file-ops.jsx` 的 `FileContextMenu`）。
/// 用法：`.contextMenu { SFTPRowMenu(entry: e, actions: actions) }`。
///
/// 分四组（组间分隔线）：① 打开（文件：预览 · 打开 · 打开方式 ▸ · 下载…；目录：进入 ·
/// 在工作区打开）② 编辑（显示简介 · 重命名 · 权限设置）③ 剪贴板（拷贝名称 · 拷贝路径▸）
/// ④ 删除（destructive）。拷贝直接写 `NSPasteboard`（纯 UI 行为，内聚在此，不外溢到 model）。
struct SFTPRowMenu: View {
    let entry: RemoteEntry
    let actions: SFTPRowActions

    var body: some View {
        let targets = actions.targets(entry)
        if targets.count > 1 {
            batchMenu(targets)
        } else {
            singleMenu
        }
    }

    /// 多选时的菜单：只留能对一组条目做的事。文件夹不能下载，所以下载按文件数报。
    @ViewBuilder
    private func batchMenu(_ targets: [RemoteEntry]) -> some View {
        let files = targets.filter { !$0.isDirectory }
        if let onDownload = actions.onDownload, !files.isEmpty {
            Button { onDownload(files) } label: {
                Label("下载 \(files.count) 个文件…", systemImage: RemoteFileAction.download.systemImage)
            }
            Divider()
        }
        Button { Self.copy(targets.map(\.name).joined(separator: "\n")) } label: {
            Label("拷贝名称", systemImage: "doc.on.clipboard")
        }
        Button {
            Self.copy(targets.map { FileBrowserModel.join(actions.currentPath, $0.name) }
                .joined(separator: "\n"))
        } label: {
            Label("拷贝路径", systemImage: "doc.on.doc")
        }
        Divider()
        Button(role: .destructive) { actions.onDelete(targets) } label: {
            Label("删除 \(targets.count) 项", systemImage: "trash")
        }
    }

    @ViewBuilder
    private var singleMenu: some View {
        // ① 打开
        if entry.isDirectory {
            Button {
                actions.onActivate(entry)
            } label: {
                Label("进入", systemImage: "arrow.forward.circle")
            }
        } else {
            fileActions
        }
        if let onOpenWorkspace = actions.onOpenWorkspace {
            Button { onOpenWorkspace() } label: { Label("在工作区打开", systemImage: "terminal") }
        }

        Divider()

        // ② 编辑
        if let onShowInfo = actions.onShowInfo {
            Button { onShowInfo(entry) } label: { Label("显示简介", systemImage: "info.circle") }
        }
        Button { actions.onRename(entry) } label: { Label("重命名", systemImage: "pencil") }
        Button { actions.onPermissions(entry) } label: { Label("权限设置…", systemImage: "lock") }

        Divider()

        // ③ 剪贴板
        Button { Self.copy(entry.name) } label: { Label("拷贝名称", systemImage: "doc.on.clipboard") }
        Menu {
            Button("完整路径") { Self.copy(FileBrowserModel.join(actions.currentPath, entry.name)) }
            Button("父目录") { Self.copy(actions.currentPath) }
        } label: {
            Label("拷贝路径", systemImage: "doc.on.doc")
        }

        Divider()

        // ④ 删除
        Button(role: .destructive) { actions.onDelete([entry]) } label: {
            Label("删除", systemImage: "trash")
        }
    }

    @ViewBuilder
    private var fileActions: some View {
        if let onPreview = actions.onPreview {
            Button { onPreview(entry) } label: { Self.label(.preview) }
        }
        if let onOpen = actions.onOpen {
            Button { onOpen(entry, .preferred) } label: { Self.label(.open) }
            OpenWithMenu(path: entry.name) { onOpen(entry, $0) }
        }
        if let onDownload = actions.onDownload {
            Button { onDownload([entry]) } label: { Self.label(.download) }
        }
    }

    private static func label(_ action: RemoteFileAction) -> some View {
        Label(action.title, systemImage: action.systemImage)
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// 删除确认框的文案，独立 SFTP 窗口与工作区侧栏共用。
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

/// 文件列表空白处的右键菜单：在当前目录新建文件夹 / 新建文件、显示隐藏文件。独立 SFTP 窗口与
/// 工作区侧栏共用。用法：`.contextMenu { SFTPBackgroundMenu(showHidden:onNewFolder:onNewFile:) }`。
struct SFTPBackgroundMenu: View {
    @Binding var showHidden: Bool
    let onNewFolder: () -> Void
    let onNewFile: () -> Void

    var body: some View {
        Button { onNewFolder() } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
        Button { onNewFile() } label: { Label("新建文件", systemImage: "doc.badge.plus") }
        Divider()
        Toggle("显示隐藏文件", isOn: $showHidden)
    }
}

/// 目录里没有可显示的条目时的提示，独立 SFTP 窗口与工作区侧栏共用。
/// 只是被「显示隐藏文件」滤空的目录不能说成空文件夹，并给出打开它的按钮。
struct SFTPEmptyFolder: View {
    let reason: RemoteListEmptyReason
    @Binding var showHidden: Bool

    var body: some View {
        VStack(spacing: 10) {
            Group {
                switch reason {
                case .noEntries: Text("空文件夹")
                case .onlyHidden: Text("这里只有隐藏文件")
                case .noMatch(let query): Text("没有匹配「\(query)」的文件")
                }
            }
            .font(.system(size: 13)).foregroundStyle(UD.text4)
            .multilineTextAlignment(.center)
            // 提示文字不拦右键 / 点空白，按钮照常能点。
            .allowsHitTesting(false)
            if reason == .onlyHidden {
                UDButton(title: String(localized: "显示隐藏文件")) { showHidden = true }
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
