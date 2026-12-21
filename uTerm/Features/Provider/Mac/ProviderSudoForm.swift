import SwiftUI
import UDesignKit

/// Provider 的「命令行自动 sudo」（`utermctl run --sudo`）：一个目标的授权与 sudo 密码（目标卡片的右键菜单），或一个
/// 账户的默认 sudo 密码（管理面板里账户的「更多」菜单）。开关与密码框同主机编辑表单里的那一节。
///
/// 存进账户在本机钥匙串里的那一条（`ProviderSudoSettings`），移除 Provider 时一起删掉。授权只能一个目标一个目标地开：
/// 默认密码只给已经打开了的目标用，Provider 以后新列出来的目标不会因为有了默认密码就能被命令行 sudo。
struct ProviderSudoForm: View {
    enum Scope {
        case target(ProviderDirectory.Row)
        case account(ProviderAccount)
    }

    let directory: ProviderDirectory
    let scope: Scope

    @Environment(\.dismiss) private var dismiss
    @State private var granted = false
    @State private var password = ""
    /// 打开表单那一刻的值：保存只写真正改过的字段，别把别处刚改的盖掉。
    @State private var original: (granted: Bool, password: String) = (false, "")
    /// 账户有没有默认 sudo 密码（目标的密码框提示用）。
    @State private var hasSharedPassword = false
    @State private var loadError: String?
    @State private var saveError: String?

    private var accountID: UUID {
        switch scope {
        case .target(let row): row.account.id
        case .account(let account): account.id
        }
    }

    private var title: String {
        switch scope {
        case .target(let row): row.target.name
        case .account(let account): account.name
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Rectangle().fill(UD.border).frame(height: 1)
            VStack(alignment: .leading, spacing: 14) {
                switch scope {
                case .target: targetSection
                case .account: accountSection
                }
                if let loadError {
                    Text(loadError)
                        .font(.system(size: 11.5)).foregroundStyle(UD.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 20)
            Rectangle().fill(UD.border).frame(height: 1)
            footer
        }
        .frame(width: 480)
        .background(UD.bg)
        .onAppear(perform: load)
        .alert("保存失败", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("好") { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
    }

    private var titleBar: some View {
        ZStack {
            Text(verbatim: title)
                .font(.system(size: 13, weight: .medium)).foregroundStyle(UD.text)
                .lineLimit(1)
                .padding(.horizontal, 44)
            HStack {
                Spacer()
                UDIconButton(systemImage: "xmark") { dismiss() }
                    .accessibilityLabel("关闭")
                    .help("关闭")
            }
            .padding(.trailing, 10)
        }
        .frame(height: 44)
    }

    private var targetSection: some View {
        DarkFormSection(title: String(localized: "命令行自动 sudo"), trailing: {
            UDToggle($granted)
        }) {
            if !granted {
                note(String(localized: "允许命令行（utermctl run --sudo）在这个目标上用 sudo 执行命令，密码由 uTerm 自动输入，不会交给调用方。只对这台 Mac 生效。"))
            } else {
                DarkFormField(label: String(localized: "sudo 密码"),
                              hint: hasSharedPassword ? String(localized: "可选，留空则用这个 Provider 的默认 sudo 密码")
                                                      : String(localized: "可选，留空则只能用于免密 sudo")) {
                    UDTextField(placeholder: "••••••••", text: $password, isSecure: true, revealable: true)
                }
                note(Self.passwordNotice)
            }
        }
    }

    private var accountSection: some View {
        DarkFormSection(title: String(localized: "命令行自动 sudo")) {
            DarkFormField(label: String(localized: "默认 sudo 密码"), hint: String(localized: "可选")) {
                UDTextField(placeholder: "••••••••", text: $password, isSecure: true, revealable: true)
            }
            note(String(localized: "打开了「命令行自动 sudo」、又没有单独填 sudo 密码的目标用这个密码。每个目标仍要在 Provider 页里右键单独打开。"))
            note(Self.passwordNotice)
        }
    }

    /// 和 `ProviderCopy.trustNotice` 一个意思，落到 sudo 密码上：它经 Provider 的命令通道送到目标。
    private static var passwordNotice: String {
        String(localized: "密码经 Provider 送到目标，Provider 的运营者看得到。只保存在这台 Mac 的钥匙串里。")
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5)).foregroundStyle(UD.text4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 8)
            UDButton(title: String(localized: "取消"), style: .secondary, trailingHint: "esc") { dismiss() }
                .keyboardShortcut(.cancelAction)
            UDButton(title: String(localized: "保存"), trailingHint: "⌘↵") { save() }
                .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(UD.panel)
    }

    // MARK: - 载入 / 保存

    private func load() {
        let settings: ProviderSudoSettings
        do {
            settings = try directory.sudoSettings(for: accountID)
        } catch {
            loadError = String(localized: "读取钥匙串失败：\(FriendlyError.describe(error))")
            return
        }
        hasSharedPassword = settings.shared != nil
        switch scope {
        case .target(let row):
            granted = settings.allows(row.hostID)
            password = settings.ownPassword(for: row.hostID) ?? ""
        case .account:
            password = settings.shared ?? ""
        }
        original = (granted, password)
    }

    private func save() {
        let granted = granted, password = password, original = original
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
            saveError = FriendlyError.describe(error)
        }
    }
}
