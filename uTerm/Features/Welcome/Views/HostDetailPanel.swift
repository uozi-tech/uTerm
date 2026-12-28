import AppKit
import SwiftUI
import UDesignKit

/// 选中主机的详情：名称、端点（点哪段拷贝哪段）、端口 / 认证 / 上次连接 / 跳板机，底部是几种打开方式。
///
/// 「仅 SFTP」的主机：主操作换成 SFTP，终端入口换成一句「已禁用」。
final class HostDetailPanel: SettingsSectionView {
    private let copied = CopyFeedback()

    init(profile: ServerProfile, model: WelcomeModel, store: UserDefaults = .standard) {
        super.init()
        let avatar = HostAvatarView(size: 28)
        let name = CopyChip(style: UDTextStyle(size: 15, line: 20, weight: .semibold), color: UDNSColor.text, radius: 5, truncation: .byTruncatingTail)
        let badge = SlotView()
        badge.setHuggingPriority(.required, for: .horizontal)
        badge.widthAnchor.constraint(lessThanOrEqualToConstant: ServerRowLayout.groupChipMaxWidth).isActive = true
        let header = UDDialogStack.row([avatar, name, UDDialogStack.spacer(), badge], spacing: 6)

        let user = CopyChip(style: .code, color: UDNSColor.text2, radius: 4), host = CopyChip(style: .code, color: UDNSColor.text, radius: 4)
        let at = UDLabel("@", style: .code, color: UDNSColor.text3, lines: 1), port = UDLabel(style: .code, color: UDNSColor.text3, lines: 1)
        for label in [at, port] { label.setContentCompressionResistancePriority(.required, for: .horizontal) }
        // 一个地址拼成的几段，从右到左的界面语言下也从左往右排；地址太长截的是用户名和主机，端口不截。
        let address = UDDialogStack.row([user, at, host, port], spacing: 0)
        address.userInterfaceLayoutDirection = .leftToRight
        let copyAll = SlotView()
        copyAll.setHuggingPriority(.required, for: .horizontal)
        let endpoint = UDDialogStack.row([address, UDDialogStack.spacer(), copyAll], spacing: 6)
        for chip in [name, user, host] { chip.onCopy = { [copied] in copied.copy($0) } }
        observe({ [copied] in (copied.isShown, profile.endpointWithPort) }, apply: { [copied] isShown, text in
            copyAll.show(isShown ? Self.copiedMark() : Self.copyButton(text) { copied.copy(text) })
        })

        let portCell = DetailMeta(String(localized: "端口"), isMonospaced: true)
        let last = DetailMeta(String(localized: "上次连接")), jump = DetailMeta(String(localized: "跳板机"))
        let actions = SlotView(), second = SlotView()
        observe({ profile.sftpOnly }, apply: { filesOnly in
            let cell = filesOnly ? DetailMeta(String(localized: "协议", comment: "主机详情字段")) : DetailMeta(String(localized: "认证", comment: "主机详情字段：认证方式"))
            cell.show(filesOnly ? String(localized: "仅 SFTP") : profile.authMethod.label)
            second.show(cell)
            actions.show(Self.actions(profile, filesOnly: filesOnly, store: store) { model.perform($0, on: profile) })
        })
        observe { [weak second] in
            let method = profile.authMethod.label
            if !profile.sftpOnly { (second?.arrangedSubviews.first as? DetailMeta)?.show(method) }
        }
        observe {
            let tint = profile.group.flatMap { model.groupColors[$0] }
            avatar.show(monogram: profile.monogram, tint: tint, key: HostEndpointKey(profile))
            badge.show(profile.sftpOnly ? UDBadgeView(chip: String(localized: "仅 SFTP"), tint: UDNSColor.accentInk)
                                        : UDBadgeView(chip: profile.groupLabel, tint: tint))
            name.show(profile.name)
            user.show(profile.username)
            host.show(profile.host)
            port.text = ":\(String(profile.port))"
            portCell.show(String(profile.port))
            last.show(UTermFormat.relative(profile.lastConnectedAt))
            jump.show(profile.jumpHost.map(\.name).flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "无", comment: "没有跳板机"))
        }

        let top = UDDialogStack.group([header, endpoint, DetailMeta.grid([portCell, second, last, jump])], spacing: 6)
        top.setCustomSpacing(20, after: endpoint)
        for view in [top, actions] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
                                         view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20)])
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: topAnchor, constant: 22), actions.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            actions.topAnchor.constraint(greaterThanOrEqualTo: top.bottomAnchor, constant: 16),
        ])
    }

    /// 按键由 `WelcomeModel.handleKey` 接，这里只写提示。
    private static func actions(_ profile: ServerProfile, filesOnly: Bool, store: UserDefaults, perform: @escaping (WelcomeModel.HostAction) -> Void) -> NSView {
        if filesOnly {
            return DetailButton.stack([
                DetailButton(String(localized: "在 SFTP 中打开"), hint: "↵", fill: NSColor(UD.accent)) { perform(.openSFTP) },
                terminalDisabled(),
            ])
        }
        return DetailButton.stack([
            DetailButton(String(localized: "在工作区打开"), hint: "↵", fill: NSColor(UD.accent)) { perform(.connect) },
            DetailButtonPair([DetailButton(String(localized: "在终端中打开"), hint: "⌥↵") { perform(.openTerminalWindow) },
                              DetailButton(String(localized: "在 SFTP 中打开"), hint: "⌘↵") { perform(.openSFTP) }]),
            ToloHostEntry(server: profile.id, name: profile.installPromptName, store: store),
        ])
    }

    private static func terminalDisabled() -> NSView {
        let row = UDDialogStack.row([
            UDSymbolView("lock.fill", size: 11, color: UDNSColor.text3),
            UDLabel(String(localized: "终端会话已禁用"), style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true),
            UDLabel(String(localized: "仅文件传输"), style: .note, color: UDNSColor.text3, lines: 1),
        ], spacing: 9)
        return BorderedBox(row, insets: NSEdgeInsets(top: 0, left: 13, bottom: 0, right: 13), radius: 9).pinned(height: DetailButton.height)
    }

    private static func copiedMark() -> NSView {
        UDDialogStack.row([UDSymbolView("checkmark", size: 10, weight: .medium, color: UDNSColor.success),
                           UDLabel(String(localized: "已拷贝"), style: .label, color: UDNSColor.success, lines: 1)], spacing: 3).pinned(height: 20)
    }

    private static func copyButton(_ text: String, onPress: @escaping () -> Void) -> NSView {
        let button = UDIconButtonView(systemImage: "doc.on.doc", side: 20, accessibilityName: String(localized: "拷贝 \(text)"), onPress: onPress)
        button.toolTip = String(localized: "拷贝 \(text)")
        return button
    }
}

/// 点一下拷贝自己的文字，悬停时有浅底。
private final class CopyChip: HoverRow {
    var onCopy: ((String) -> Void)?
    private let label: UDLabel

    init(style: UDTextStyle, color: NSColor, radius: CGFloat, truncation: NSLineBreakMode = .byTruncatingMiddle) {
        label = UDLabel(style: style, color: color, lines: 1, truncation: truncation)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        super.init("")
        self.radius = radius
        label.setAccessibilityElement(false)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        fill(with: label, insets: NSEdgeInsets(top: 1, left: 3, bottom: 1, right: 3))
        onPress = { [weak self] in if let self { onCopy?(label.text) } }
    }

    func show(_ text: String) {
        label.text = text
        toolTip = String(localized: "点击拷贝：\(text)")
        setAccessibilityLabel(text)
        setAccessibilityHelp(toolTip)
    }
}

/// 「已拷贝」亮 1.4 秒；连着点时从最后一次算起。
@MainActor @Observable
final class CopyFeedback {
    private(set) var isShown = false
    @ObservationIgnored private var reset: Task<Void, Never>?

    func copy(_ text: String) {
        Pasteboard.copy(text)
        isShown = true
        reset?.cancel()
        reset = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(1.4))) != nil else { return }
            self?.isShown = false
        }
    }
}
