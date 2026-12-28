import AppKit
import SwiftUI
import UDesignKit

/// 远程文件浏览的共同部分：列表接线、右键菜单、重命名 / 新建 / 删除 / 权限、上传与拖放。
/// 独立 SFTP 窗口（`SFTPBrowserPage`）和工作区侧栏（`FileSidebarPage`）各自摆布局。
class FileBrowserPage: SettingsSectionView {
    let model: FileBrowserModel
    let list: FileListView
    private let dropHint = DropHint()

    /// 列表里显示哪些；独立窗口在这之上再按关键词筛。
    var entries: [RemoteEntry] { model.sortedEntries }
    var emptyReason: RemoteListEmptyReason? { model.emptyReason }

    init(model: FileBrowserModel, style: FileListView.Style) {
        self.model = model
        list = FileListView(style: style) { model.setSort($0) }
        super.init()
        list.onUp = { Task { await model.navigateUp() } }
        list.onActivate = { [weak self] in self?.activate($0) }
        list.menuForEntry = { [weak self] entry in
            guard let self else { return nil }
            return FileMenus.menu(for: entry, targets: list.selection.targets(for: entry, in: entries), actions: rowActions)
        }
        list.menuForBackground = { [weak self] in self?.backgroundMenu() }
        list.dragWriter = { model.remoteDragWriter(for: $0) }
        registerForDraggedTypes([.remoteFile, .fileURL])
    }

    /// 子类摆好布局之后调用。
    func start() {
        fill(with: dropHint)
        dropHint.isHidden = true
        observe({ [weak self] in (self?.entries ?? [], self?.model.currentPath ?? "/") }, apply: { [weak self] entries, path in
            self?.list.show(entries, showsParent: path != "/")
        })
        observe { [list, model] in list.showSort(model.sortKey, ascending: model.sortAscending) }
        // 换了目录：选中不带过去，新目录里的同名文件不能莫名其妙是选中的。
        var shownPath = model.currentPath
        observe({ [model] in model.currentPath }, apply: { [weak self] path in
            guard path != shownPath else { return }
            shownPath = path
            self?.list.clearSelection()
            self?.directoryChanged(to: path)
        })
        observe({ [model] in model.transientError }, apply: { [weak self] error in
            guard let self, let error, window != nil else { return }
            model.clearTransientError()
            explain(String(localized: "操作失败"), error)
        })
    }

    func directoryChanged(to path: String) {}

    /// 双击、回车。
    func activate(_ entry: RemoteEntry) {}
    var rowActions: FileMenus.Actions { FileMenus.Actions(currentPath: model.currentPath, onActivate: { [weak self] in self?.activate($0) },
                                                          onDownload: { [model] in model.downloadChoosingDestination($0) },
                                                          onRename: { [weak self] in self?.rename($0) },
                                                          onPermissions: { [weak self] in self?.editPermissions($0) },
                                                          onDelete: { [weak self] in self?.confirmDelete($0) }) }

    /// 符号链接先解析到真实目标；目标是目录时 `model` 已经进去了，不再往下走。
    func resolve(_ entry: RemoteEntry, then: @escaping @MainActor (_ path: String, _ size: Int64?, _ modified: Date?) -> Void) {
        guard entry.isSymlink else {
            return then(FileBrowserModel.join(model.currentPath, entry.name), entry.size.map { Int64(clamping: $0) }, entry.modifiedAt)
        }
        Task { [model] in
            if let target = await model.resolveSymlinkForOpen(entry) { then(target.path, target.size, target.mtime) }
        }
    }

    // MARK: - 状态

    /// 连接中、连不上时盖住列表的说明；能浏览时是 nil。
    static func statusView(_ state: FileBrowserModel.State, retry: @escaping () -> Void) -> NSView? {
        switch state {
        case .browsing: return nil
        case .idle, .connecting:
            let label = UDLabel(String(localized: "正在连接…"), style: .body, color: UDNSColor.text2)
            return centered([UDIndeterminateBarView().pinned(width: 120), label], spacing: 12)
        case .failed(let message):
            let title = UDLabel(String(localized: "无法浏览文件"), style: .section)
            let detail = UDLabel(message, style: .note, color: UDNSColor.text3, yieldsWidth: true)
            detail.isSelectable = true
            for label in [title, detail] { label.alignment = .center }
            // 连接已经断了的话，刷新会自己重连并停在当前目录。
            return centered([UDSymbolView("exclamationmark.triangle", size: 26, color: UDNSColor.text3), title, detail,
                             UDButtonView(String(localized: "重新连接"), onPress: retry)], spacing: 10)
        }
    }

    private static func centered(_ views: [NSView], spacing: CGFloat) -> NSView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = NSView()
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor), stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -24), stack.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
        return view
    }

    /// 没有条目可显示时盖在列表上的一句话。只是被「显示隐藏文件」滤空的目录不能说成空文件夹，给一个打开它的按钮。
    final class EmptyHint: NSView {
        private let label = UDLabel(color: UDNSColor.text3)
        private let button: UDButtonView

        init(model: FileBrowserModel) {
            button = UDButtonView(String(localized: "显示隐藏文件")) { model.showHidden = true }
            super.init(frame: .zero)
            label.alignment = .center
            fill(with: FileBrowserPage.centered([label, button], spacing: 10))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func show(_ reason: RemoteListEmptyReason?) {
            isHidden = reason == nil
            button.isHidden = reason != .onlyHidden
            switch reason {
            case .noEntries: label.text = String(localized: "空文件夹")
            case .onlyHidden: label.text = String(localized: "这里只有隐藏文件")
            case .noMatch(let query): label.text = String(localized: "没有匹配「\(query)」的文件")
            case nil: break
            }
        }

        /// 提示文字不拦右键和点空白。
        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            return hit?.isDescendant(of: button) == true ? hit : nil
        }
    }

    // MARK: - 动作

    private func backgroundMenu() -> NSMenu {
        let menu = NSMenu()
        menu.items = [.run(String(localized: "新建文件夹"), symbol: "folder.badge.plus") { [weak self] in self?.newFolder() },
                      .run(String(localized: "新建文件"), symbol: "doc.badge.plus") { [weak self] in self?.newFile() }, .separator(),
                      .run(String(localized: "显示隐藏文件"), isOn: model.showHidden) { [model] in model.showHidden.toggle() }]
        return menu
    }

    final func newFolder() {
        ask(String(localized: "新建文件夹"), placeholder: String(localized: "文件夹名"), action: String(localized: "创建")) { [model] name in
            Task { await model.makeDirectory(name: name) }
        }
    }

    final func newFile() {
        ask(String(localized: "新建文件"), placeholder: String(localized: "文件名"), action: String(localized: "创建")) { [model] name in
            Task { await model.makeFile(name: name) }
        }
    }

    final func rename(_ entry: RemoteEntry) {
        ask(String(localized: "重命名"), placeholder: String(localized: "新名称"), text: entry.name, action: String(localized: "重命名")) { [model] name in
            Task { await model.rename(entry: entry, to: name) }
        }
    }

    final func confirmDelete(_ entries: [RemoteEntry]) {
        confirm(SFTPDeletePrompt.title(entries), SFTPDeletePrompt.message(entries), action: String(localized: "删除"), destructive: true) { [weak self] in
            guard let self else { return }
            list.deselect(entries)
            Task { [model] in await model.delete(entries: entries) }
        }
    }

    final func editPermissions(_ entry: RemoteEntry) {
        guard let window else { return }
        PermissionSheet(entry: entry) { [model] mode, recursive in
            Task { await model.setPermissions(entry: entry, mode: mode, recursive: recursive) }
        }.present(on: window)
    }

    final func chooseUploads() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        upload(panel.urls)
    }

    /// 先查远端有没有同名的：有就问一次（整批一起问），没有直接进传输队列。
    final func upload(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task { [weak self, model] in
            let conflicts = await model.existingRemoteNames(forUploading: urls).map(RemoteName.isolated)
            guard let first = conflicts.first else { return model.enqueueUploads(urls) }
            let names = conflicts.joined(separator: String(localized: "、", comment: "并列的文件名之间的分隔符"))
            let isSingle = conflicts.count == 1
            self?.confirm(isSingle ? String(localized: "「\(first)」已存在，覆盖？") : String(localized: "\(conflicts.count) 个文件已存在，覆盖？"),
                          isSingle ? String(localized: "该远程文件将被覆盖。") : String(localized: "这些远程文件将被覆盖：\(names)"),
                          action: String(localized: "覆盖"), destructive: true) { model.enqueueUploads(urls) }
        }
    }

    // MARK: - 拖进来

    /// 从 Finder 拖来的文件整页都收，传到当前目录；远端条目只有落在文件夹或 `..` 行上才移动。
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard case .browsing = model.state else { return [] }
        if sender.draggingPasteboard.availableType(from: [.remoteFile]) != nil {
            return list.directory(atWindowPoint: sender.draggingLocation, in: model.currentPath) == nil ? [] : .move
        }
        guard !Self.fileURLs(sender).isEmpty else { return [] }
        dropHint.show(dropMessage)
        return .copy
    }

    var dropMessage: String { String(localized: "上传到当前目录") }

    private static func fileURLs(_ info: any NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { dropHint.isHidden = true }
    override func draggingEnded(_ sender: any NSDraggingInfo) { dropHint.isHidden = true }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dropHint.isHidden = true
        let items = RemoteFileDragPayload.items(in: sender.draggingPasteboard)
        guard items.isEmpty else {
            guard let directory = list.directory(atWindowPoint: sender.draggingLocation, in: model.currentPath) else { return false }
            Task { [model] in
                for item in items { await model.moveRemoteDragItem(item, intoDirectory: directory) }
            }
            return true
        }
        let urls = Self.fileURLs(sender)
        upload(urls)
        return !urls.isEmpty
    }

    /// 文件悬在页面上时的虚线框和一句「上传到…」。
    private final class DropHint: NSView {
        private let label = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)

        init() {
            super.init(frame: .zero)
            label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            let pill = TintBox(UDDialogStack.row([UDSymbolView("arrow.up.doc.fill", size: 13, color: UDNSColor.text), label], spacing: 7), UDNSColor.bg,
                               radius: 8, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12))
            pill.translatesAutoresizingMaskIntoConstraints = false
            addSubview(pill)
            NSLayoutConstraint.activate([
                pill.centerXAnchor.constraint(equalTo: centerXAnchor), pill.centerYAnchor.constraint(equalTo: centerYAnchor),
                pill.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func show(_ text: String) {
            label.text = text
            isHidden = false
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            UDNSColor.accentInk.withAlphaComponent(0.08).setFill()
            bounds.fill()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 10, dy: 10), xRadius: 8, yRadius: 8)
            ring.lineWidth = 1.5
            ring.setLineDash([7, 5], count: 2, phase: 0)
            UDNSColor.accentLine.setStroke()
            ring.stroke()
        }
    }
}
