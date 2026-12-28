import AppKit
import UDesignKit

/// 「我的 Mac」详情里的共享文件夹：本机把哪些文件夹开放给这台被控的 Mac。
///
/// 开放之后，那台 Mac 终端里的程序（Agent、`utermctl mac …`）可以经远控链路读写这些文件夹里的东西；
/// 别的地方读不到，也不能在本机跑命令。默认只读，要改得单独打开。
final class RemoteSharedFoldersSection: SettingsSectionView {
    private let mac: RemoteMacDirectory.Mac
    private let store: RemoteFileSharingStore

    init(mac: RemoteMacDirectory.Mac, store: RemoteFileSharingStore) {
        self.mac = mac
        self.store = store
        super.init()
        let title = UDLabel(String(localized: "共享文件夹"), style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        let add = UDIconButtonView(systemImage: "plus", side: 22, accessibilityName: String(localized: "添加共享文件夹")) { [weak self] in self?.add() }
        add.toolTip = String(localized: "共享一个文件夹给这台 Mac")
        let content = SlotView()
        observe({ store.roots(for: mac.id) }, apply: { [weak self] roots in
            guard let self else { return }
            content.show(roots.isEmpty
                ? UDLabel(String(localized: "共享后，那台 Mac 终端里的程序可读取文件夹中的文件。"), style: .note, color: UDNSColor.text2, yieldsWidth: true)
                : UDDialogStack.group(roots.map(row), spacing: 4))
        })
        fill(with: UDDialogStack.group([UDDialogStack.row([title, add], spacing: 6), content], spacing: 6))
    }

    private func row(_ root: RemoteFileRoot) -> NSView {
        let name = UDLabel(Self.display(root.path), style: .note, lines: 1, truncation: .byTruncatingHead, yieldsWidth: true)
        name.toolTip = root.path
        let access = UDPickerView(selection: root.writable, options: [(false, String(localized: "只读")), (true, String(localized: "读写"))], menuWidth: 120, menuAlignment: .trailing) { [store, mac] in
            store.setWritable($0, path: root.path, for: mac.id)
        }
        if root.writable { access.labelColor = UDNSColor.warning }
        access.toolTip = root.writable ? String(localized: "那台 Mac 可修改此文件夹的内容") : String(localized: "那台 Mac 仅可读取")
        let remove = UDIconButtonView(systemImage: "xmark", side: 20, accessibilityName: String(localized: "不再共享 \(root.path)")) { [store, mac] in store.remove(root.path, for: mac.id) }
        remove.toolTip = String(localized: "不再共享")
        return UDDialogStack.row([UDSymbolView("folder", size: 12, color: UDNSColor.text3), name, access, remove], spacing: 6)
    }

    private func add() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "共享")
        panel.message = String(localized: "选择要共享给「\(mac.name)」的文件夹")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { store.add(url.path, writable: false, for: mac.id) }
    }
}

extension RemoteSharedFoldersSection {
    /// 主目录开头的路径写成 `~/…`。
    nonisolated static func display(_ path: String, home: String = RemoteSharedFoldersSection.userHome) -> String {
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// 真实的主目录（沙盒里 `NSHomeDirectory()` 是容器目录）。
    nonisolated static var userHome: String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir { return String(cString: directory) }
        return NSHomeDirectory()
    }
}
