import UDesignKit
import SwiftUI

/// 状态栏（28px）：远程路径（mono）+ 文件夹/文件计数 + 传输 Dock。
/// WS 暗色调色板，对齐设计稿 `pages/sftp.jsx` 的 `SftpStatusBar`。
///
/// 直接拿 model、自己读 `transfers`：传输进度每秒更新几百次，只让状态栏这一小块重算，
/// 不连带浏览器的路径栏、文件表、检视器。
struct SFTPStatusBar: View {
    let model: FileBrowserModel
    let selectedCount: Int
    /// 「打开」出去、保存后自动回传的文件（有才显示；测试夹具不传）。
    var externalOpen: ExternalOpenCoordinator? = nil

    private var path: String { model.currentPath }
    private var folderCount: Int { model.sortedEntries.count(where: \.isDirectory) }
    private var fileCount: Int { model.sortedEntries.count - folderCount }

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Circle().fill(UD.success).frame(width: 6, height: 6)
                Text(path).font(UD.mono(11))
                    .foregroundStyle(UD.text3).lineLimit(1).truncationMode(.middle)
                    .help(path)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("已连接")
            .accessibilityValue(path)
            Text(selectedCount > 0
                 ? "\(UFormat.count(folderCount)) 个文件夹 · \(UFormat.count(fileCount)) 个文件 · 已选择 \(UFormat.count(selectedCount)) 项"
                 : "\(UFormat.count(folderCount)) 个文件夹 · \(UFormat.count(fileCount)) 个文件")
                .font(.system(size: 11)).foregroundStyle(UD.text4).lineLimit(1)
            Spacer(minLength: 12)
            if let externalOpen {
                ExternalSyncChip(coordinator: externalOpen)
            }
            SFTPTransfersDock(transfers: model.transfers,
                              onCancel: { model.cancelTransfer($0) },
                              onCancelAll: { model.cancelAllActiveTransfers() },
                              onClearFinished: { model.clearFinishedTransfers() },
                              onRetry: { model.retryTransfer($0) })
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 28)
    }
}
