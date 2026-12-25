import UDesignKit
import SwiftUI

/// 右侧检视器（300px）：空态 / 选中态（大图标 + 属性表 + 远程路径 + 打开/下载…/重命名/删除）。
/// WS 暗色调色板，对齐设计稿 `pages/sftp.jsx` 的 `Inspector`。
struct SFTPInspector: View {
    let item: RemoteEntry?
    /// 选中了几项；多选时没有单个条目可看详情，只报数量。
    let selectedCount: Int
    let currentPath: String
    let onOpen: (RemoteEntry) -> Void
    let onDownload: (RemoteEntry) -> Void
    let onOpenFolder: (RemoteEntry) -> Void
    let onPermissions: (RemoteEntry) -> Void
    let onRename: (RemoteEntry) -> Void
    let onDelete: (RemoteEntry) -> Void

    var body: some View {
        if let item {
            detail(item)
        } else {
            empty
        }
    }

    // MARK: 空态 / 多选

    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "folder")
                .font(.system(size: 24))
                .foregroundStyle(UD.text4)
                .frame(width: 56, height: 56)
                .background { RoundedRectangle(cornerRadius: 14).fill(UD.fillFaint) }
            VStack(spacing: 6) {
                Text(selectedCount > 1 ? "已选择 \(selectedCount) 项" : "未选择文件").font(.system(size: 14, weight: .medium))
                    .foregroundStyle(UD.text2)
                Text(selectedCount > 1
                     ? "右键点按选中的项目，\n可以一起下载、拷贝或删除。"
                     : "选择文件或文件夹，\n查看详情与可用操作。")
                    .font(.system(size: 12.5)).multilineTextAlignment(.center)
                    .foregroundStyle(UD.text4).lineSpacing(3)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.horizontal, 30)
    }

    // MARK: 选中态

    private func detail(_ item: RemoteEntry) -> some View {
        let kind = item.kind
        let fullPath = item.fullPath(in: currentPath)
        let sizeText = item.sizeOrKindText
        let rows: [(String, String, Bool)] = [
            (String(localized: "种类", comment: "文件详情字段"), kind.label, false),
            (String(localized: "大小", comment: "文件详情字段"), sizeText, false),
            (String(localized: "修改时间", comment: "文件详情字段"), item.modifiedAt.map { UFormat.dateTime($0) } ?? UFormat.placeholder, false),
            (String(localized: "权限", comment: "文件详情字段"), item.symbolicText, true),
            (String(localized: "所有者", comment: "文件详情字段"), item.ownerDisplayText, false),
        ]
        return VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 22) {
                    // 大图标 + 名称
                    VStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 18)
                                .fill(item.isDirectory ? UD.accentSoft : UD.fillFaint)
                                .frame(width: 84, height: 84)
                            RemoteFileIcon(kind: kind, size: 19).scaleEffect(2.1)
                        }
                        VStack(spacing: 4) {
                            Text(item.name).font(.system(size: 15, weight: .medium))
                                .foregroundStyle(UD.text)
                                .multilineTextAlignment(.center)
                                .help(item.name)
                            Text(sizeText).font(UD.mono(12)).foregroundStyle(UD.text3)
                        }
                    }
                    .padding(.top, 24)

                    // 属性
                    VStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(r.0).font(.system(size: 12)).foregroundStyle(UD.text4)
                                    .frame(width: 64, alignment: .leading)
                                Spacer(minLength: 0)
                                Text(r.1)
                                    .font(r.2 ? UD.mono(12) : .system(size: 12.5))
                                    .foregroundStyle(UD.text2)
                                    .multilineTextAlignment(.trailing)
                            }
                            .padding(.vertical, 9)
                            .overlay(alignment: .top) {
                                if i > 0 { Rectangle().fill(UD.border).frame(height: 1) }
                            }
                        }
                    }

                    // 路径
                    VStack(alignment: .leading, spacing: 6) {
                        Text("路径").font(.system(size: 10.5, weight: .medium))
                            .tracking(0.5).foregroundStyle(UD.text4)
                            .accessibilityAddTraits(.isHeader)
                        Text(fullPath).font(UD.mono(11.5))
                            .foregroundStyle(UD.text2)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 11).padding(.vertical, 9)
                            // 代码块底用 panelHi（随主题）——检视器与表格同为卡面色。
                            .background { RoundedRectangle(cornerRadius: 7).fill(UD.panelHi) }
                    }
                }
                .padding(.horizontal, 22).padding(.bottom, 18)
            }

            // 操作区
            Rectangle().fill(UD.border).frame(height: 1)
            VStack(spacing: 8) {
                primaryButton(item)
                if !item.isDirectory {
                    SFTPSecondaryButton(label: RemoteFileAction.download.title,
                                        systemImage: RemoteFileAction.download.systemImage) {
                        onDownload(item)
                    }
                    .help(RemoteFileAction.download.help)
                }
                SFTPSecondaryButton(label: String(localized: "权限设置…"), systemImage: "lock") { onPermissions(item) }
                HStack(spacing: 8) {
                    SFTPSecondaryButton(label: String(localized: "重命名")) { onRename(item) }
                    SFTPSecondaryButton(label: String(localized: "删除"), danger: true) { onDelete(item) }
                }
            }
            .padding(14)
        }
    }

    private func primaryButton(_ item: RemoteEntry) -> some View {
        Button {
            if item.isDirectory { onOpenFolder(item) } else { onOpen(item) }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: item.isDirectory ? "arrow.forward" : RemoteFileAction.open.systemImage)
                    .font(.system(size: 12, weight: .medium))
                Text(item.isDirectory ? String(localized: "进入") : RemoteFileAction.open.title)
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity).frame(height: 36)
            .background { RoundedRectangle(cornerRadius: 8).fill(UD.accent) }
            .shadow(color: UD.accent.opacity(0.45), radius: 7, y: 4)
        }
        .buttonStyle(.udPlain)
    }
}

/// 检视器底部次级按钮：中性淡底（填充即边界）；danger 用红色淡底 + 红字。
struct SFTPSecondaryButton: View {
    let label: String
    var systemImage: String? = nil
    var danger: Bool = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 12))
                }
                Text(label).font(.system(size: 12.5))
            }
                .foregroundStyle(danger ? UD.danger : UD.text2)
                .frame(maxWidth: .infinity).frame(height: 32)
                .background {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(danger ? UD.danger.opacity(hover ? 0.18 : 0.12)
                                     : (hover ? UD.rowHover : UD.fillFaint))
                }
        }
        .buttonStyle(.udPlain)
        .onHover { hover = $0 }
    }
}
