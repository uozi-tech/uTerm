import AppKit
import SwiftUI
import UDesignKit

/// 独立窗口里的文件浏览：SFTP 窗口、远程 Mac 和 Provider 的文件窗口共用。界面在 `SFTPBrowserPage`。
struct SFTPBrowserView: View {
    let model: FileBrowserModel
    /// 「打开」交给谁做；没有时不提供「打开」类动作，双击文件退回「下载…」。
    var externalOpen: ExternalOpenCoordinator?
    /// 远程 Mac 没有主机档案，这三项都是 nil，不显示对应入口。
    var server: ServerProfile?
    var openWorkspace: (() -> Void)?
    var openTerminal: (() -> Void)?

    var body: some View {
        AppKitHost { SFTPBrowserPage(model: model, externalOpen: externalOpen, openWorkspace: openWorkspace, openTerminal: openTerminal) }
            .background(UD.panel)
    }
}

/// 左边路径栏加多列文件表，右边选中项的详情（可以拖宽窄），底下状态栏。没连上时整页是连接状态。
final class SFTPBrowserPage: FileBrowserPage {
    @MainActor @Observable
    fileprivate final class State {
        var query = ""
        var history: [String] = []
        var position = 0
        /// 选中变了就加一，让读选中的观察跟着刷新。
        var selectionVersion = 0
    }

    private let externalOpen: ExternalOpenCoordinator?
    private let openWorkspace: (() -> Void)?
    private let state = State()
    /// 20000 个条目时一次筛选要扫全表，排好序的列表和关键词没变就用上次的结果。
    private let filter = RemoteEntryFilter()
    private var pathBar: SFTPPathBar!
    private var inspector: SFTPInspector!
    private var inspectorWidth: NSLayoutConstraint!

    override var entries: [RemoteEntry] { filter.apply(model.sortedEntries, query: state.query) }
    override var emptyReason: RemoteListEmptyReason? {
        guard entries.isEmpty else { return nil }
        return model.emptyReason ?? (state.query.isEmpty ? nil : .noMatch(state.query))
    }

    init(model: FileBrowserModel, externalOpen: ExternalOpenCoordinator?, openWorkspace: (() -> Void)?, openTerminal: (() -> Void)?) {
        self.externalOpen = externalOpen
        self.openWorkspace = openWorkspace
        super.init(model: model, style: .table)
        let state = state
        list.onSelectionChange = { state.selectionVersion += 1 }
        pathBar = SFTPPathBar(model: model, actions: .init(
            onBack: { [weak self] in self?.step(-1) }, onForward: { [weak self] in self?.step(1) },
            onCrumb: { path in
                if path.remoteKey != model.currentPath.remoteKey { Task { await model.navigate(toPath: path) } }
            },
            onQuery: { state.query = $0 }, onUpload: { [weak self] in self?.chooseUploads() }, onNewFolder: { [weak self] in self?.newFolder() },
            onOpenWorkspace: openWorkspace, onOpenTerminal: openTerminal))
        inspector = SFTPInspector(actions: .init(
            onOpen: { [weak self] in self?.activate($0) }, onDownload: { model.downloadChoosingDestination([$0]) },
            onPermissions: { [weak self] in self?.editPermissions($0) }, onRename: { [weak self] in self?.rename($0) },
            onDelete: { [weak self] in self?.confirmDelete([$0]) }))
        layoutPage()
        start()
        observe { [weak self] in
            guard let self else { return }
            pathBar.show(path: model.currentPath, canBack: canStep(-1), canForward: canStep(1))
        }
        observe { [weak self] in
            guard let self else { return }
            _ = state.selectionVersion
            // 从筛过的列表里取：选中的那项被筛掉了，详情也跟着清空。
            inspector.show(filter.entry(id: list.selection.single, in: model.sortedEntries, query: state.query), count: selectedCount, in: model.currentPath)
        }
        // 窗口一打开就已经连上的（远程 Mac）也要把起始目录记进历史，否则「返回」回不到它。
        observe({ model.state }, apply: { newState in
            if case .browsing = newState, state.history.isEmpty { state.history = [model.currentPath] }
        })
    }

    /// 看得见的选中项数；多选里被筛掉的不算，和右键菜单作用的范围一致。
    private var selectedCount: Int { filter.count(ids: list.selection.ids, in: model.sortedEntries, query: state.query) }

    private func layoutPage() {
        let deletion = SFTPDeletionBar { [model] in model.cancelDeletion() }
        observe { [model] in deletion.show(model.deletion) }
        let empty = EmptyHint(model: model)
        let listArea = NSView()
        listArea.fill(with: list)
        // 提示盖在 `..` 行下面的空白里。
        listArea.fill(with: empty, insets: NSEdgeInsets(top: 78, left: 0, bottom: 0, right: 0))
        observe { [weak self] in empty.show(self?.emptyReason) }

        let status = NSView(), topTrailing = SlotView(), sideTrailing = SlotView()
        topTrailing.setHuggingPriority(.required, for: .horizontal)
        let top = UDDialogStack.row([pathBar, topTrailing], spacing: 0)
        let left = UDDialogStack.group([top, deletion, listArea, status], spacing: 0)
        left.setHuggingPriority(.init(1), for: .horizontal)
        let side = UDDialogStack.group([sideTrailing, inspector], spacing: 0)
        inspectorWidth = side.widthAnchor.constraint(equalToConstant: 300)
        inspectorWidth.isActive = true
        let divider = ColumnDivider(range: 248...460, sign: -1, width: { [weak self] in self?.inspectorWidth.constant ?? 0 },
                                    resize: { [weak self] in self?.inspectorWidth.constant = $0 })
        let columns = UDDialogStack.row([left, divider, side], spacing: 0)
        for view in columns.arrangedSubviews { view.heightAnchor.constraint(equalTo: columns.heightAnchor).isActive = true }
        let statusBar = SFTPStatusBar(model: model, externalOpen: externalOpen, selectedCount: { [weak self, state] in
            _ = state.selectionVersion
            return self?.selectedCount ?? 0
        })
        fill(with: UDDialogStack.group([columns, statusBar], spacing: 0))

        // 没连上时没有详情栏，路径栏那几个按钮并回上面一整条。
        var wasBrowsing: Bool?
        observe({ [model] in model.state }, apply: { [weak self] state in
            guard let self else { return }
            let message = Self.statusView(state) { [model] in Task { await model.refresh() } }
            let isBrowsing = message == nil
            status.subviews.forEach { $0.removeFromSuperview() }
            if let message { status.fill(with: message) }
            status.isHidden = isBrowsing
            guard wasBrowsing != isBrowsing else { return }
            wasBrowsing = isBrowsing
            for view in [listArea, divider, side, statusBar] { view.isHidden = !isBrowsing }
            (isBrowsing ? topTrailing : sideTrailing).show(nil)
            (isBrowsing ? sideTrailing : topTrailing).show(pathBar.trailing)
        })
    }

    // MARK: - 历史

    /// 正在切目录时不能再走：`navigate` 会直接返回，位置却已经挪了，之后就和当前目录对不上。
    private func canStep(_ step: Int) -> Bool { state.history.indices.contains(state.position + step) && !model.isNavigating }

    private func step(_ step: Int) {
        guard canStep(step) else { return }
        let previous = state.position, target = state.history[previous + step]
        state.position += step
        Task { [state, model] in
            await model.navigate(toPath: target)
            // 目标打不开（被删、没权限）时停在原目录，位置也退回去。
            if model.currentPath.remoteKey != target.remoteKey, state.position == previous + step { state.position = previous }
        }
    }

    override func directoryChanged(to path: String) {
        // 旧关键词会把新目录筛空。
        state.query = ""
        pathBar.search.text = ""
        if state.history.indices.contains(state.position), state.history[state.position].remoteKey == path.remoteKey { return }
        state.history = Array(state.history.prefix(state.position + 1)) + [path]
        state.position = state.history.count - 1
    }

    // MARK: - 动作

    override var dropMessage: String { String(localized: "拖放文件上传到 \(model.currentPath)") }

    override var rowActions: FileMenus.Actions {
        var actions = super.rowActions
        if let openWorkspace { actions.onOpenWorkspace = { openWorkspace() } }
        if externalOpen != nil { actions.onOpen = { [weak self] in self?.open($0, route: $1) } }
        actions.onShowInfo = { [list] in list.select($0.id) }
        return actions
    }

    /// 文件夹进去，文件「打开」（同 Finder；要另存一份走「下载…」）。
    override func activate(_ entry: RemoteEntry) {
        if entry.isDirectory {
            Task { [model] in await model.navigate(into: entry) }
        } else if externalOpen == nil {
            model.downloadChoosingDestination([entry])
        } else {
            open(entry, route: .preferred)
        }
    }

    private func open(_ entry: RemoteEntry, route: ExternalOpenCoordinator.Route) {
        guard !entry.isDirectory, let externalOpen else { return }
        resolve(entry) { path, _, _ in Task { await externalOpen.open(remotePath: path, route: route) } }
    }
}
