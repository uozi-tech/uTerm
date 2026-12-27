import AppKit
import UDesignKit

/// 独立 SFTP 窗口最底下一条：当前路径、文件夹与文件数、外部编辑的同步、传输。
final class SFTPStatusBar: SettingsSectionView {
    init(model: FileBrowserModel, externalOpen: ExternalOpenCoordinator?, selectedCount: @escaping () -> Int) {
        super.init()
        let path = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        path.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let counts = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
        observe {
            path.text = model.currentPath
            path.toolTip = model.currentPath
        }
        observe {
            let folders = model.sortedEntries.count(where: \.isDirectory), files = model.sortedEntries.count - folders, selected = selectedCount()
            counts.text = selected > 0
                ? String(localized: "\(UFormat.count(folders)) 个文件夹 · \(UFormat.count(files)) 个文件 · 已选择 \(UFormat.count(selected)) 项")
                : String(localized: "\(UFormat.count(folders)) 个文件夹 · \(UFormat.count(files)) 个文件")
        }
        var views: [NSView] = [UDStatusDotView(color: UDNSColor.success, diameter: 6), path, counts, UDDialogStack.spacer()]
        if let externalOpen { views.append(ExternalSyncChipView(coordinator: externalOpen)) }
        let dock = TransfersDock(model: model)
        let row = UDDialogStack.row(views + [dock], spacing: 12)
        row.setCustomSpacing(6, after: views[0])
        fill(with: row, insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 8))
        _ = pinned(height: 28)
    }
}
