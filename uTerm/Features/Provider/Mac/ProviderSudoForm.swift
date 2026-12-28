import AppKit
import UDesignKit

/// Provider 的「命令行自动 sudo」（`utermctl run --sudo`）：一个目标的授权与 sudo 密码（目标卡片的右键菜单），或一个
/// 账户的默认 sudo 密码（管理面板里账户的「更多」菜单）。开关与密码框同主机编辑表单里的那一节。
///
/// 存进账户在本机钥匙串里的那一条（`ProviderSudoSettings`），移除 Provider 时一起删掉。授权只能一个目标一个目标地开：
/// 默认密码只给已经打开了的目标用，Provider 以后新列出来的目标不会因为有了默认密码就能被命令行 sudo。
final class ProviderSudoForm: SheetPage {
    enum Scope {
        case target(ProviderDirectory.Row)
        case account(ProviderAccount)
    }

    private let directory: ProviderDirectory
    private let scope: Scope
    private let allow = UDToggleView(accessibilityName: String(localized: "命令行自动 sudo"))
    private let password = UDTextFieldView(placeholder: "••••••••", isSecure: true, revealable: true)
    /// 打开表单那一刻的值：保存只写真正改过的字段，别把别处刚改的盖掉。
    private var original = (granted: false, password: "")

    init(directory: ProviderDirectory, scope: Scope) {
        self.directory = directory
        self.scope = scope
        super.init(width: 480)
        let problem = FormParts.problem()
        // 账户有没有默认 sudo 密码（目标的密码框提示用）。
        var hasSharedPassword = false
        do {
            let settings = try directory.sudoSettings(for: accountID)
            hasSharedPassword = settings.shared != nil
            original = switch scope {
            case .target(let row): (settings.allows(row.hostID), settings.ownPassword(for: row.hostID) ?? "")
            case .account: (false, settings.shared ?? "")
            }
        } catch {
            FormParts.show(String(localized: "读取钥匙串失败：\(FriendlyError.describe(error))"), in: problem)
        }
        allow.isOn = original.granted
        password.text = original.password

        let title: String, section: NSView
        switch scope {
        case .target(let row):
            title = row.target.name
            let explain = Self.note(String(localized: "允许命令行（utermctl run --sudo）在这个目标上用 sudo 执行命令，密码由 uTerm 自动输入，不会交给调用方。只对这台 Mac 生效。"))
            let field = FormParts.field(String(localized: "sudo 密码"), hint: hasSharedPassword ? String(localized: "可选，留空则用这个 Provider 的默认 sudo 密码")
                                                                                                : String(localized: "可选，留空则只能用于免密 sudo"), password)
            let notice = Self.note(Self.passwordNotice)
            let refresh = { (isOn: Bool) in
                explain.isHidden = isOn
                field.isHidden = !isOn
                notice.isHidden = !isOn
            }
            allow.onChange = refresh
            refresh(allow.isOn)
            section = FormParts.section(String(localized: "命令行自动 sudo"), [explain, field, notice], trailing: allow)
        case .account(let account):
            title = account.name
            section = FormParts.section(String(localized: "命令行自动 sudo"), [
                FormParts.field(String(localized: "默认 sudo 密码"), hint: String(localized: "可选"), password),
                Self.note(String(localized: "打开了「命令行自动 sudo」、又没有单独填 sudo 密码的目标用这个密码。每个目标仍要在 Provider 页里右键单独打开。")), Self.note(Self.passwordNotice),
            ])
        }

        let cancel = cancelButton()
        cancel.trailingHint = "esc"
        let save = UDButtonView(String(localized: "保存"), trailingHint: "⌘↵") { [weak self] in self?.save() }
        save.keyEquivalent = "\r"
        save.keyEquivalentModifierMask = .command
        let body = NSView(), footer = NSView()
        body.fill(with: UDDialogStack.group([section, problem], spacing: 14), insets: NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22))
        footer.fill(with: Self.buttons([cancel, save]), insets: NSEdgeInsets(top: 12, left: 18, bottom: 12, right: 18))
        fill(with: UDDialogStack.group([FormParts.sheetTitle(title) { [weak self] in self?.dismiss() }, FillView.hairline(), body, FillView.hairline(), footer], spacing: 0))
    }

    private var accountID: UUID {
        switch scope {
        case .target(let row): row.account.id
        case .account(let account): account.id
        }
    }

    /// 和 `ProviderCopy.trustNotice` 一个意思，落到 sudo 密码上：它经 Provider 的命令通道送到目标。
    private static var passwordNotice: String {
        String(localized: "密码经 Provider 送到目标，Provider 的运营者看得到。只保存在这台 Mac 的钥匙串里。")
    }

    private static func note(_ text: String) -> UDLabel { UDLabel(text, style: .note, color: UDNSColor.text2, yieldsWidth: true) }

    private func save() {
        let granted = allow.isOn, password = password.text, original = original
        do {
            try directory.updateSudoSettings(for: accountID) { settings in
                switch scope {
                case .target(let row):
                    if granted != original.granted { settings.setAllowed(granted, for: row.hostID) }
                    if password != original.password { settings.setOwnPassword(password, for: row.hostID) }
                case .account:
                    if password != original.password { settings.sharedPassword = password.isEmpty ? nil : password }
                }
            }
            dismiss()
        } catch {
            explain(String(localized: "保存失败"), FriendlyError.describe(error))
        }
    }
}
