import AppKit
import SwiftUI
import UDesignKit

/// 「Provider」页的管理面板（`ProviderPane` 的齿轮）：添加 / 重新授权 / 移除 Provider，以及打开前要不要验证本机。
/// 添加的那几步在 App 级的 `ProviderEnrollment` 里：切走这一页、或从 `uterm://provider` 链接进来，进度都还在。
/// 预览与截图用例里没有注入时整组不显示。
struct ProviderSettingsGroup: View {
    @Environment(ProviderDirectory.self) private var directory: ProviderDirectory?
    @Environment(ProviderEnrollment.self) private var enrollment: ProviderEnrollment?

    var body: some View {
        if let directory, let enrollment {
            ProviderSettingsContent(directory: directory, enrollment: enrollment)
        }
    }
}

private struct ProviderSettingsContent: View {
    let directory: ProviderDirectory
    let enrollment: ProviderEnrollment

    @State private var address = ""
    /// `requiresLocalConfirm` 存在偏好里，读它不进观察跟踪：开关的显示值另记一份。
    @State private var confirmsLocally = true
    @State private var removing: ProviderAccount?
    /// 单独的开关：对话框收起时 `removing` 留着，标题不会在退场动画里变成空的。
    @State private var confirmingRemove = false

    var body: some View {
        SettingsGroup(title: String(localized: "Provider", comment: "设置分组：提供远程目标的服务"),
                      footer: String(localized: "Provider 是一项服务：它告诉 uTerm 你可以控制哪些远程设备，并转送它们的画面和你的输入。添加后它的目标出现在「Provider」页里。每台设备各自授权，移除时会通知 Provider 撤销这台设备。")) {
            ForEach(directory.accounts) { account in
                accountRow(account)
                if let problem = directory.problems[account.id] {
                    SettingsInlineNote(tone: .warning, text: problem)
                        .settingsDivider(inset: nil)
                }
            }
            enrollmentRows
            SettingsRow(label: String(localized: "控制前验证本机"),
                        hint: String(localized: "打开能控制的目标之前，先用 Touch ID 或这台 Mac 的登录密码确认是你本人，五分钟内不再问。这是这台 Mac 自己的保护，与 Provider 无关。")) {
                UDToggle(Binding(get: { confirmsLocally }, set: { value in
                    confirmsLocally = value
                    directory.requiresLocalConfirm = value
                }))
            }
        }
        .onAppear { confirmsLocally = directory.requiresLocalConfirm }
        .onChange(of: enrollment.step, initial: true) { _, step in
            if step == .done {
                address = ""
                enrollment.reset()
            }
        }
        .confirmationDialog(removeTitle, isPresented: $confirmingRemove, presenting: removing) { account in
            Button(String(localized: "移除", comment: "确认移除 Provider 的按钮"), role: .destructive) {
                Task { await directory.remove(account) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("这台设备在这个 Provider 上的授权会被撤销，它的目标也会从列表里消失。要再用就得重新添加并授权。")
        }
    }

    private var removeTitle: String {
        guard let removing else { return "" }
        return String(localized: "移除「\(removing.name)」？", comment: "移除 Provider 的确认标题")
    }

    // MARK: - 账户

    private func accountRow(_ account: ProviderAccount) -> some View {
        let attention = !account.isAuthorized || directory.problems[account.id] != nil
        return SettingsListRow(icon: "server.rack", tint: attention ? UD.caution : UD.accent,
                               title: account.name, subtitle: subtitle(for: account)) {
            HStack(spacing: 8) {
                if !account.isAuthorized, let endpoint = account.endpoint {
                    UDButton(title: String(localized: "重新授权"), style: .secondary) {
                        enrollment.start(endpoint: endpoint, openBrowser: openBrowser)
                    }
                    .disabled(enrollment.isBusy)
                }
                SettingsMoreMenu(items: [
                    UDMenuItem(label: String(localized: "移除…", comment: "移除 Provider 的菜单项"),
                               systemImage: "trash", danger: true) {
                        removing = account
                        confirmingRemove = true
                    },
                ])
            }
        }
    }

    private func subtitle(for account: ProviderAccount) -> String {
        let status: String
        if !account.isAuthorized {
            status = String(localized: "需要重新授权")
        } else if let name = account.accountName, !name.isEmpty {
            status = String(localized: "已授权给「\(name)」", comment: "Provider 账户：批准这台设备的账户名")
        } else {
            status = String(localized: "已授权", comment: "Provider 账户的状态")
        }
        return String(localized: "\(account.host) · \(status)", comment: "Provider 账户：主机名 · 状态")
    }

    // MARK: - 添加

    @ViewBuilder private var enrollmentRows: some View {
        switch enrollment.step {
        case .awaitingApproval(let userCode, let url, let host, let name):
            approvalBlock(userCode: userCode, url: url, host: host, name: name)
        case .idle, .contacting, .done:
            addRow
        case .failed(let message):
            addRow
            SettingsInlineNote(tone: .danger, text: message)
                .settingsDivider(inset: nil)
        }
    }

    private var addRow: some View {
        let contacting = enrollment.step == .contacting
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return SettingsRow(label: String(localized: "添加 Provider"), hint: ProviderCopy.trustNotice) {
            HStack(spacing: 8) {
                UDTextField(placeholder: "https://", text: $address)
                    .frame(width: 220)
                    .disabled(contacting)
                    .onSubmit { add() }
                UDButton(title: contacting ? String(localized: "正在连接…") : String(localized: "添加", comment: "添加 Provider 的按钮"),
                         style: .secondary, isLoading: contacting) { add() }
                    .disabled(trimmed.isEmpty || contacting)
            }
        }
    }

    private func add() {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !enrollment.isBusy else { return }
        enrollment.start(address: trimmed, openBrowser: openBrowser)
    }

    private func approvalBlock(userCode: String, url: URL?, host: String, name: String) -> some View {
        SettingsCenteredBlock(caption: String(localized: "在浏览器里登录「\(name)」（\(host)），核对页面上的代码与这里一致后批准。批准之前这里会一直等着。")) {
            VStack(spacing: 12) {
                Text(userCode)
                    .font(.system(size: 26, weight: .semibold, design: .monospaced))
                    .tracking(2)
                    .foregroundStyle(UD.text)
                    .textSelection(.enabled)
                    .accessibilityLabel(Text("核对码 \(userCode)"))
                HStack(spacing: 8) {
                    if let url {
                        UDButton(title: String(localized: "打开浏览器"), style: .secondary, systemImage: "safari") {
                            openBrowser(url)
                        }
                    }
                    UDButton(title: String(localized: "取消"), style: .secondary) { enrollment.cancel() }
                }
            }
        }
    }

    private func openBrowser(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}
