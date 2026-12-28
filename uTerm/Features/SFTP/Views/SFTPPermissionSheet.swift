import AppKit
import SwiftUI
import UDesignKit

/// 改权限的弹窗：八进制和符号串实时预览，所有者 / 群组 / 其他 × 读 / 写 / 执行九个勾，文件夹可以连里面的一起改。
///
/// 刻意不做 setuid、sticky、改属主这些。
final class PermissionSheet: SheetPage {
    private let entry: RemoteEntry
    private let onApply: (UInt32, Bool) -> Void
    private var bits: [Bool]
    private let octal = UDLabel(style: UDTextStyle(size: 20, line: 26, weight: .semibold, isMonospaced: true), color: UDNSColor.accentInk, lines: 1)
    private let symbolic = UDLabel(style: UDTextStyle(size: 14, line: 20, isMonospaced: true), color: UDNSColor.text2, lines: 1)

    /// - Parameter onApply: （权限位 & 0o777，要不要连里面的一起改）。
    init(entry: RemoteEntry, onApply: @escaping (UInt32, Bool) -> Void) {
        self.entry = entry
        self.onApply = onApply
        bits = POSIXPermissionBits.bits(from: POSIXPermissionBits.initialMode(for: entry))
        super.init(width: 360)
        let title = UDLabel(String(localized: "权限"), style: .section)
        let name = UDLabel(entry.name, style: .code, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        name.toolTip = entry.name
        let preview = NSStackView(views: [octal, symbolic])
        preview.spacing = 14
        let recursive = UDCheckboxView(String(localized: "应用到此文件夹包含的所有项目"))
        recursive.isHidden = !entry.isDirectory
        let apply = defaultButton(String(localized: "应用", comment: "应用权限设置")) { [weak self] in
            guard let self else { return }
            self.onApply(POSIXPermissionBits.mode(from: bits), recursive.isOn)
            dismiss()
        }
        let centered = NSView()
        preview.translatesAutoresizingMaskIntoConstraints = false
        centered.addSubview(preview)
        NSLayoutConstraint.activate([preview.centerXAnchor.constraint(equalTo: centered.centerXAnchor), preview.topAnchor.constraint(equalTo: centered.topAnchor),
                                     preview.bottomAnchor.constraint(equalTo: centered.bottomAnchor)])
        let content = UDDialogStack.group([UDDialogStack.group([title, name], spacing: 2), centered, grid(), recursive,
                                           UDDialogStack.row([UDDialogStack.spacer(), cancelButton(), apply], spacing: 8)], spacing: 16)
        fill(with: content, insets: NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20))
        showMode()
    }

    private func grid() -> NSView {
        let columns = [String(localized: "读", comment: "文件权限"), String(localized: "写", comment: "文件权限"), String(localized: "执行", comment: "文件权限")]
        let classes = [String(localized: "所有者", comment: "文件权限类别"), String(localized: "群组", comment: "文件权限类别"),
                       String(localized: "其他", comment: "文件权限类别：其他用户")]
        func line(_ leading: UDLabel, _ cells: [NSView], height: CGFloat) -> NSView {
            let row = UDDialogStack.row([leading] + cells.map { cell in
                let slot = NSView().pinned(width: 52)
                cell.translatesAutoresizingMaskIntoConstraints = false
                slot.addSubview(cell)
                NSLayoutConstraint.activate([cell.centerXAnchor.constraint(equalTo: slot.centerXAnchor), cell.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
                                             slot.heightAnchor.constraint(equalToConstant: height)])
                return slot
            }, spacing: 0)
            return row
        }
        func heading(_ text: String) -> UDLabel { UDLabel(text, style: .label, color: UDNSColor.text3, lines: 1) }
        let head = heading(String(localized: "类别"))
        head.setContentHuggingPriority(.init(1), for: .horizontal)
        var rows = [line(head, columns.map(heading), height: 26)]
        for (group, name) in classes.enumerated() {
            let label = UDLabel(name, lines: 1, yieldsWidth: true)
            rows.append(line(label, columns.enumerated().map { column, title in
                let index = group * 3 + column
                let box = UDCheckboxView("", isOn: bits[index])
                box.onChange = { [weak self] in
                    self?.bits[index] = $0
                    self?.showMode()
                }
                box.setAccessibilityLabel(String(localized: "\(name) \(title)", comment: "无障碍标签：权限类别 + 读 / 写 / 执行"))
                return box
            }, height: 34))
        }
        return BorderedBox(UDDialogStack.group(rows, spacing: 0), insets: NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 4), radius: 9)
    }

    private func showMode() {
        octal.text = POSIXPermissionBits.octal(bits)
        symbolic.text = POSIXPermissionBits.symbolic(bits, typeChar: POSIXPermissionBits.typeChar(for: entry))
    }
}
