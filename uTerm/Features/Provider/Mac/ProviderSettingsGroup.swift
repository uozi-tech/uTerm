import AppKit
import UDesignKit

/// 「Provider」页的管理面板（`ProviderPane` 的齿轮）：添加 / 重新授权 / 移除 Provider，以及打开前要不要验证本机。
/// 添加的那几步在 App 级的 `ProviderEnrollment` 里：切走这一页、或从 `uterm://provider` 链接进来，进度都还在。
final class ProviderSettingsGroup: SettingsSectionView {
    private let directory: ProviderDirectory
    private let enrollment: ProviderEnrollment
    private let startsAdding: Bool
    private let address = UDTextFieldView(placeholder: "https://").pinned(width: 220)
    private let addButton = UDButtonView("", style: .secondary)

    /// - Parameter startsAdding: 从「添加 Provider」进来：地址框直接拿到焦点。
    init(directory: ProviderDirectory, enrollment: ProviderEnrollment, startsAdding: Bool = false) {
        self.directory = directory
        self.enrollment = enrollment
        self.startsAdding = startsAdding
        super.init()
        let confirms = toggle(get: { directory.requiresLocalConfirm }, set: { directory.requiresLocalConfirm = $0 })
        let docs = UDButtonView(String(localized: "查看文档"), style: .secondary, systemImage: "arrow.up.right") { NSWorkspace.shared.open(ProviderCopy.protocolDocURL) }
        let addRow = addRow(), step = SlotView()
        let fixed: [NSView] = [
            UDSettingsRowView(String(localized: "控制前验证本机"), hint: String(localized: "打开可控制的目标前验证触控 ID 或登录密码，五分钟内有效。"), trailing: confirms),
            UDSettingsRowView(String(localized: "协议文档"), hint: String(localized: "Provider 协议是公开的，可照文档自行实现，或用 uterm-provider 技能交给 AI。"), trailing: docs),
        ]
        let group = UDSettingsGroupView(title: String(localized: "Provider", comment: "设置分组：提供远程目标的服务"), rows: [addRow, step] + fixed,
                                        footer: String(localized: "Provider 列出你可远程控制的设备，并转送画面与输入。"))
        install([group])
        // 添加排在最前：已有的账户再多，也不用往下滚才找得到。
        observe({ (directory.accounts, directory.problems, enrollment.isBusy) }, apply: { [weak self] accounts, problems, _ in
            guard let self else { return }
            group.setRows([addRow, step] + accounts.flatMap { account in
                [self.accountRow(account)] + (problems[account.id].map { [UDSettingsNoteView(tone: .warning, text: $0)] } ?? [])
            } + fixed)
        })
        observe({ enrollment.step }, apply: { [weak self] in
            addRow.isHidden = self?.show($0, in: step) == false
        })
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard startsAdding, window != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.address.focus() }
    }

    // MARK: - 账户

    private func accountRow(_ account: ProviderAccount) -> NSView {
        let needsAttention = !account.isAuthorized || directory.problems[account.id] != nil
        var trailing: [NSView] = []
        if !account.isAuthorized, let endpoint = account.endpoint {
            let authorize = UDButtonView(String(localized: "重新授权"), style: .secondary) { [enrollment] in enrollment.start(endpoint: endpoint, openBrowser: Self.openBrowser) }
            authorize.isEnabled = !enrollment.isBusy
            trailing.append(authorize)
        }
        trailing.append(UDMoreButtonView(help: String(localized: "更多")) { [weak self] in
            [
                UDMenuItem(label: String(localized: "默认 sudo 密码…"), systemImage: "lock.shield") {
                    guard let self else { return }
                    ProviderSudoForm(directory: self.directory, scope: .account(account)).present(on: self.window)
                },
                UDMenuItem(label: String(localized: "移除…", comment: "移除 Provider 的菜单项"), systemImage: "trash", danger: true) {
                    self?.confirm(String(localized: "移除「\(account.name)」？", comment: "移除 Provider 的确认标题"), String(localized: "这台设备的授权将被撤销，目标从列表中移除。"),
                                  action: String(localized: "移除", comment: "确认移除 Provider 的按钮"), destructive: true) {
                        Task { await self?.directory.remove(account) }
                    }
                },
            ]
        })
        return UDSettingsListRowView(icon: .symbol("server.rack"), tint: needsAttention ? UDNSColor.caution : UDNSColor.accentInk,
                                     title: account.name, subtitle: Self.subtitle(for: account), trailing: trailing)
    }

    private static func subtitle(for account: ProviderAccount) -> String {
        let status = if !account.isAuthorized {
            String(localized: "需要重新授权")
        } else if let name = account.accountName, !name.isEmpty {
            String(localized: "已授权给「\(name)」", comment: "Provider 账户：批准这台设备的账户名")
        } else {
            String(localized: "已授权", comment: "Provider 账户的状态")
        }
        return String(localized: "\(account.host) · \(status)", comment: "Provider 账户：主机名 · 状态")
    }

    // MARK: - 添加

    private func addRow() -> NSView {
        address.setAccessibilityLabel(String(localized: "添加 Provider"))
        address.onSubmit = { [weak self] in self?.add() }
        address.onChange = { [weak self] _ in self?.refreshAdd() }
        addButton.onPress = { [weak self] in self?.add() }
        return UDSettingsRowView(String(localized: "添加 Provider"), hint: ProviderCopy.trustNotice, trailing: UDDialogStack.row([address, addButton], spacing: 8))
    }

    private var trimmedAddress: String { address.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func refreshAdd() {
        let isContacting = enrollment.step == .contacting
        address.isEnabled = !isContacting
        addButton.title = isContacting ? String(localized: "正在连接…") : String(localized: "添加", comment: "添加 Provider 的按钮")
        addButton.isLoading = isContacting
        addButton.isEnabled = !trimmedAddress.isEmpty && !isContacting
    }

    private func add() {
        guard !trimmedAddress.isEmpty, !enrollment.isBusy else { return }
        enrollment.start(address: trimmedAddress, openBrowser: Self.openBrowser)
    }

    /// 返回还要不要摆出地址那一行。
    private func show(_ step: ProviderEnrollment.Step, in slot: SlotView) -> Bool {
        defer { refreshAdd() }
        let cancel = UDButtonView(String(localized: "取消"), style: .secondary) { [enrollment] in enrollment.cancel() }
        switch step {
        case .confirming(let host):
            let title = UDLabel(String(localized: "添加 Provider「\(host)」？"), style: .emphasis, yieldsWidth: true)
            title.isSelectable = true
            let add = UDButtonView(String(localized: "添加", comment: "添加 Provider 的按钮")) { [enrollment] in enrollment.confirm() }
            slot.show(SettingsCenteredBlockView([title, UDDialogStack.row([cancel, add], spacing: 8)], caption: ProviderCopy.trustNotice))
            return false
        case .awaitingApproval(let userCode, let url, let host, let name):
            let code = UDLabel(userCode, style: UDTextStyle(size: 26, line: 34, weight: .semibold, isMonospaced: true), lines: 1)
            code.isSelectable = true
            code.setAccessibilityLabel(String(localized: "核对码 \(userCode)"))
            let open = url.map { url in UDButtonView(String(localized: "打开浏览器"), style: .secondary, systemImage: "safari") { Self.openBrowser(url) } }
            slot.show(SettingsCenteredBlockView([code, UDDialogStack.row([open, cancel].compactMap(\.self), spacing: 8)],
                                                caption: String(localized: "在浏览器中登录「\(name)」（\(host)），核对代码一致后批准。")))
            return false
        case .failed(let message): slot.show(UDSettingsNoteView(tone: .danger, text: message))
        case .done:
            slot.show(nil)
            address.text = ""
            DispatchQueue.main.async { [enrollment] in enrollment.reset() }
        case .idle, .contacting: slot.show(nil)
        }
        return true
    }

    private static func openBrowser(_ url: URL) { NSWorkspace.shared.open(url) }
}
