import AppKit
import SwiftUI
import UDesignKit

/// 删目录时挂在文件列表上面的进度：先数有多少项（总数未知），再逐项删；✕ 中止，已经删掉的不回滚。
final class SFTPDeletionBar: NSView {
    private let title = UDLabel(style: .note, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let detail = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
    private let counting = UDIndeterminateBarView(height: 4)
    private let progress = UDLinearBarView(height: 4)
    private let cancel: UDIconButtonView

    init(onCancel: @escaping () -> Void) {
        cancel = UDIconButtonView(systemImage: "xmark", side: 20, accessibilityName: String(localized: "取消删除"), onPress: onCancel)
        cancel.toolTip = String(localized: "取消删除")
        super.init(frame: .zero)
        let line = UDDialogStack.row([UDSymbolView("trash", size: 11, weight: .medium, color: UDNSColor.text3), title, detail, cancel], spacing: 6)
        let content = NSView()
        content.fill(with: UDDialogStack.group([line, counting, progress], spacing: 5), insets: NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 6))
        fill(with: UDDialogStack.group([content, FillView.hairline()], spacing: 0))
        show(nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ deletion: FileBrowserModel.DeletionProgress?) {
        isHidden = deletion == nil
        guard let deletion else { return }
        let name = RemoteName.isolated(deletion.name), isCounting = deletion.phase == .counting
        title.text = deletion.isCancelling ? String(localized: "正在取消删除「\(name)」…")
            : isCounting ? String(localized: "正在统计「\(name)」…") : String(localized: "正在删除「\(name)」")
        detail.text = isCounting ? String(localized: "已找到 \(UFormat.count(deletion.count)) 项")
                                 : "\(UFormat.count(deletion.count)) / \(UFormat.count(deletion.total ?? deletion.count))"
        counting.isHidden = !isCounting
        progress.isHidden = isCounting
        progress.progress = deletion.fraction
        cancel.isEnabled = !deletion.isCancelling
    }
}
