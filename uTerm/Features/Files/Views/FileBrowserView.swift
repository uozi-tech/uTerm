import AppKit
import SwiftUI
import UDesignKit

/// 工作区侧栏里的文件浏览。这个外壳给测试、画廊用，窗口直接用 `FileSidebarPage`。
struct FileBrowserContent: View {
    let model: FileBrowserModel

    var body: some View { AppKitHost { FileSidebarPage(model: model) } }
}

/// 顶上当前路径和排序 / 刷新 / 上传，下面文件列表。单击文件临时预览，双击、回车正式打开。
final class FileSidebarPage: FileBrowserPage {
    init(model: FileBrowserModel) {
        super.init(model: model, style: .sidebar)
        list.onPreview = { [weak self] in self?.open($0, asPreview: true) }
        let deletion = SFTPDeletionBar { model.cancelDeletion() }
        observe { deletion.show(model.deletion) }

        let empty = EmptyHint(model: model), loading = NSView(), status = NSView()
        // 切目录时整块盖住，不露上一个目录的行；直接出现、直接撤掉，不加过渡。
        let bar = UDIndeterminateBarView().pinned(width: 96)
        bar.translatesAutoresizingMaskIntoConstraints = false
        loading.fill(with: FillView(UDNSColor.panel))
        loading.addSubview(bar)
        NSLayoutConstraint.activate([bar.centerXAnchor.constraint(equalTo: loading.centerXAnchor), bar.centerYAnchor.constraint(equalTo: loading.centerYAnchor)])
        let content = NSView()
        content.setContentHuggingPriority(.init(1), for: .vertical)
        content.fill(with: list, insets: NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0))
        for view in [empty, loading, status] { content.fill(with: view) }
        observe { [weak self] in empty.show(self?.emptyReason) }
        observe { loading.isHidden = !model.isNavigating }
        observe({ model.state }, apply: { [list] state in
            status.subviews.forEach { $0.removeFromSuperview() }
            let message = Self.statusView(state) { Task { await model.refresh() } }
            if let message { status.fill(with: message) }
            status.isHidden = message == nil
            for view in [list, empty] as [NSView] { view.alphaValue = message == nil ? 1 : 0 }
        })
        fill(with: UDDialogStack.group([header(), FillView.hairline(), deletion, content], spacing: 0))
        start()
    }

    private func header() -> NSView {
        let path = UDLabel(style: .metric, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingHead, yieldsWidth: true)
        path.setAccessibilityLabel(String(localized: "当前目录"))
        observe { [model] in
            path.text = model.currentPath
            path.toolTip = model.currentPath
        }
        func button(_ symbol: String, _ title: String) -> UDIconButtonView {
            let button = UDIconButtonView(systemImage: symbol, accessibilityName: title)
            button.toolTip = title
            return button
        }
        let sort = button("arrow.up.arrow.down", String(localized: "排序、显示隐藏文件"))
        let options = UDDropdownPanel(width: 260, alignment: .trailing) { [model] _ in SortOptions(model: model) }
        sort.onPress = { [weak sort] in if let sort { options.toggle(from: sort) } }
        let refresh = button("arrow.clockwise", String(localized: "刷新"))
        refresh.onPress = { [model] in Task { await model.refresh() } }
        let upload = button("icloud.and.arrow.up", String(localized: "上传文件到当前目录"))
        upload.onPress = { [weak self] in self?.chooseUploads() }
        let bar = NSView().pinned(height: WorkspacePaneHeaderLayout.height - 1)
        bar.fill(with: UDDialogStack.row([path, sort, refresh, upload], spacing: 6), insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10))
        return bar
    }

    private final class SortOptions: SettingsSectionView {
        init(model: FileBrowserModel) {
            super.init()
            let keys = UDSegmentedView(selection: model.sortKey, options: FileBrowserModel.SortKey.allCases.map { (value: $0, label: $0.label) }) { model.sortKey = $0 }
            observe { [weak keys] in keys?.selection = model.sortKey }
            func row(_ title: String, _ path: ReferenceWritableKeyPath<FileBrowserModel, Bool>) -> NSView {
                let toggle = self.toggle(get: { model[keyPath: path] }, set: { model[keyPath: path] = $0 })
                toggle.setAccessibilityLabel(title)
                return UDDialogStack.row([UDLabel(title, color: UDNSColor.text2, lines: 1, yieldsWidth: true), toggle])
            }
            fill(with: UDDialogStack.group([
                UDLabel(String(localized: "排序"), color: UDNSColor.text2), keys, row(String(localized: "升序"), \.sortAscending),
                row(String(localized: "文件夹优先"), \.foldersFirst), row(String(localized: "显示隐藏文件"), \.showHidden),
            ], spacing: 12), insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12))
        }
    }

    // MARK: - 打开

    override func activate(_ entry: RemoteEntry) { open(entry, asPreview: false) }

    override var rowActions: FileMenus.Actions {
        var actions = super.rowActions
        actions.onPreview = { [weak self] in self?.activate($0) }
        actions.onOpen = { [weak self] entry, route in
            self?.resolve(entry) { path, _, _ in RemoteFileCommand.open(path: path, route: route).post() }
        }
        return actions
    }

    /// 发通知让预览区打开。
    private func open(_ entry: RemoteEntry, asPreview: Bool) {
        if entry.isDirectory {
            Task { [model] in await model.navigate(into: entry) }
            return
        }
        resolve(entry) { path, size, modified in
            var info: [String: Any] = ["path": path, "mtime": modified as Any, "preview": asPreview]
            if let size { info["size"] = size }
            NotificationCenter.default.post(name: .openRemoteFile, object: nil, userInfo: info)
        }
    }
}
