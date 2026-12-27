import AppKit
import SwiftUI
import UDesignKit

/// 窗口右下角「打开」的提示，短暂出现、可以关，没有提示的地方鼠标穿过去。常驻的「正在同步 N 个文件」在状态栏
///（`ExternalSyncChipView`），不放这里：会压住右侧 Agent 输入框、详情里的按钮。
final class ToastStack: SettingsSectionView {
    private let stack = NSStackView()

    init(coordinator: ExternalOpenCoordinator) {
        super.init()
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -34),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 14),
        ])
        observe({ coordinator.toasts }, apply: { [stack] toasts in
            stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for toast in toasts { stack.addArrangedSubview(ToastView(toast, coordinator)) }
        })
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self || hit === stack ? nil : hit
    }
}

private final class ToastView: FloatingCard {
    init(_ toast: ExternalOpenCoordinator.Toast, _ coordinator: ExternalOpenCoordinator) {
        var rows: [NSView] = [UDLabel(toast.title, style: UDTextStyle(size: 13, line: 18, weight: .semibold), lines: 2, yieldsWidth: true)]
        if let detail = toast.detail {
            let label = UDLabel(detail, style: .note, color: UDNSColor.text3, lines: 3, yieldsWidth: true)
            label.isSelectable = true
            label.toolTip = detail
            rows.append(label)
        }
        if let session = toast.retrySessionID {
            let retry = UDButtonView(String(localized: "重试"), style: .link) { coordinator.retry(session) }
            rows.append(UDDialogStack.row([retry, UDDialogStack.spacer()]))
        }
        var views = [Self.icon(toast.kind), UDDialogStack.group(rows, spacing: 3)]
        if toast.kind != .progress {
            let close = UDIconButtonView(systemImage: "xmark", side: 18, accessibilityName: String(localized: "关闭")) { coordinator.dismissToast(toast.id) }
            close.toolTip = String(localized: "关闭")
            views.append(close)
        }
        let row = UDDialogStack.row(views, spacing: 10)
        row.alignment = .top
        super.init(row, radius: 10, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
        _ = pinned(width: 300)
    }

    private static func icon(_ kind: ExternalOpenCoordinator.Toast.Kind) -> NSView {
        switch kind {
        case .progress:
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            return spinner
        case .success: return UDSymbolView("checkmark.circle.fill", size: 13, color: UDNSColor.success)
        case .info: return UDSymbolView("info.circle.fill", size: 13, color: UDNSColor.accentInk)
        case .failure: return UDSymbolView("exclamationmark.triangle.fill", size: 13, color: UDNSColor.danger)
        }
    }
}

/// 状态栏里的「正在同步 N 个外部编辑的文件」，点开是逐个文件的菜单。
final class ExternalSyncChipView: SettingsSectionView {
    init(coordinator: ExternalOpenCoordinator) {
        super.init()
        let icon = SlotView(), label = UDLabel(style: .label, color: UDNSColor.text2, lines: 1)
        label.setAccessibilityElement(false)
        let chip = HoverRow("")
        chip.onPress = { [weak chip] in
            guard let chip else { return }
            Self.menu(coordinator).popUp(positioning: nil, at: NSPoint(x: 0, y: chip.bounds.height + 4), in: chip)
        }
        chip.radius = 5
        chip.toolTip = String(localized: "用本机应用打开的文件，保存后自动上传回主机")
        chip.fill(with: UDDialogStack.row([icon, label], spacing: 6), insets: NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6))
        chip.setContentHuggingPriority(.required, for: .horizontal)
        fill(with: chip.pinned(height: 22))
        setContentHuggingPriority(.required, for: .horizontal)
        observe { [weak self] in
            let sessions = coordinator.sessions, hasFailure = sessions.contains { if case .failed = $0.state { true } else { false } }
            icon.show(UDSymbolView(hasFailure ? "exclamationmark.arrow.triangle.2.circlepath" : "arrow.triangle.2.circlepath", size: 11,
                                   color: hasFailure ? UDNSColor.danger : UDNSColor.accentInk))
            label.text = String(localized: "正在同步 \(sessions.count) 个外部编辑的文件")
            chip.setAccessibilityLabel(label.text)
            self?.isHidden = sessions.isEmpty
        }
    }

    private static func menu(_ coordinator: ExternalOpenCoordinator) -> NSMenu {
        let menu = NSMenu()
        menu.items = coordinator.sessions.map { session in
            let state = switch session.state {
            case .watching: String(localized: "监听中", comment: "外部编辑的文件：正在监听本地改动")
            case .uploading: String(localized: "上传中…")
            case .failed: String(localized: "上传失败")
            }
            let item = NSMenuItem(title: "\(session.fileName)  ·  \(state)", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            if case .failed = session.state { submenu.addItem(.run(String(localized: "重新上传")) { coordinator.retry(session.id) }) }
            submenu.addItem(.run(String(localized: "在 Finder 中显示本地副本")) { coordinator.revealInFinder(session.id) })
            submenu.addItem(.separator())
            submenu.addItem(.run(String(localized: "停止同步")) { coordinator.stopSync(session.id) })
            item.submenu = submenu
            return item
        }
        return menu
    }
}
