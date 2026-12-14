import SwiftUI

/// 设置 › 远程控制 › Provider：已添加的 Provider、添加新的、打开前验证本机。
///
/// 添加走设备授权：这里显示核对码，用户到浏览器里批准后回到 App。`ProviderEnrollment` 在后台一直等批准，
/// 页面只照着它的 `step` 画，所以从浏览器回来时直接就是最新的状态。
struct ProviderSettingsScreen: View {
    /// 从链接进来时要添加的地址：页面一出现就开始，用户已经在确认框里看过主机名。
    var initialEndpoint: ProviderEndpoint?

    @Environment(ProviderDirectory.self) private var directory

    var body: some View {
        ProviderSettingsContent(directory: directory, initialEndpoint: initialEndpoint)
    }
}

private struct ProviderSettingsContent: View {
    let directory: ProviderDirectory
    let initialEndpoint: ProviderEndpoint?

    @State private var enrollment: ProviderEnrollment
    @State private var address = ""
    @State private var removing: ProviderAccount?
    @State private var startedInitial = false
    @FocusState private var addressFocused: Bool
    @Environment(\.openURL) private var openURL

    init(directory: ProviderDirectory, initialEndpoint: ProviderEndpoint?) {
        self.directory = directory
        self.initialEndpoint = initialEndpoint
        _enrollment = State(initialValue: ProviderEnrollment(directory: directory))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if !directory.isEmpty { accountsGroup }
                addGroup
                confirmGroup
            }
            .padding(.top, 8)
            .frame(maxWidth: M.readableWidth)
            .frame(maxWidth: .infinity)
        }
        .background(M.canvas)
        .navigationTitle("Provider")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let initialEndpoint, !startedInitial {
                startedInitial = true
                enrollment.start(endpoint: initialEndpoint, openBrowser: openBrowser)
            }
        }
        .onChange(of: enrollment.step) { _, step in
            guard step == .done else { return }
            address = ""
            enrollment.reset()
        }
        .confirmationDialog(removalTitle, isPresented: removalPresented, titleVisibility: .visible,
                            presenting: removing) { account in
            Button("移除", role: .destructive) {
                Task { await directory.remove(account) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("这台设备在这个 Provider 上的授权会被撤销，它的目标从列表里消失。以后要用得重新添加。")
        }
    }

    private func openBrowser(_ url: URL) {
        openURL(url)
    }

    // MARK: - 已添加的

    private var accountsGroup: some View {
        let accounts = directory.accounts
        return MInsetGroup(header: String(localized: "已添加", comment: "已添加的 Provider 列表的标题")) {
            ForEach(accounts) { account in
                ProviderRow(symbol: "server.rack", title: account.name,
                            lines: [account.host, status(of: account)],
                            dimmed: !account.isAuthorized, last: account.id == accounts.last?.id) {
                    accountMenu(account)
                }
            }
        }
    }

    private func status(of account: ProviderAccount) -> String {
        if let problem = directory.problems[account.id] { return problem }
        guard account.isAuthorized else { return String(localized: "需要重新授权") }
        guard let name = account.accountName, !name.isEmpty else { return String(localized: "已授权") }
        return String(localized: "已由「\(name)」授权")
    }

    private func accountMenu(_ account: ProviderAccount) -> some View {
        Menu {
            if !account.isAuthorized, let endpoint = account.endpoint {
                Button {
                    enrollment.start(endpoint: endpoint, openBrowser: openBrowser)
                } label: {
                    Label("重新授权", systemImage: "arrow.clockwise")
                }
                .disabled(enrollment.isBusy)
            }
            Button(role: .destructive) {
                removing = account
            } label: {
                Label("移除…", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 20))
                .foregroundStyle(M.text3)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("\(account.name) 的操作"))
    }

    private var removalPresented: Binding<Bool> {
        Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
    }

    private var removalTitle: String {
        String(localized: "移除「\(removing?.name ?? "")」？")
    }

    // MARK: - 添加

    private var addGroup: some View {
        MInsetGroup(header: String(localized: "添加 Provider"), footer: ProviderCopy.trustNotice) {
            VStack(alignment: .leading, spacing: 12) {
                switch enrollment.step {
                case .idle, .done:
                    addressForm(error: nil)
                case .failed(let message):
                    addressForm(error: message)
                case .contacting:
                    contacting
                case .awaitingApproval(let userCode, let url, let host, let name):
                    awaitingApproval(userCode: userCode, url: url, host: host, name: name)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func addressForm(error: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(text: $address, prompt: Text(verbatim: "https://")) {
                Text("Provider 地址")
            }
                .focused($addressFocused)
                .font(M.mono(15))
                .foregroundStyle(M.text)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit(add)
                .padding(.horizontal, 13).padding(.vertical, 11)
                .background(M.inputBg)
                .clipShape(RoundedRectangle(cornerRadius: MRadius.lg))
            if let error {
                Text(error)
                    .font(M.sans(13))
                    .foregroundStyle(M.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            MBtn(title: String(localized: "添加", comment: "添加 Provider 的按钮"), icon: "plus", kind: .tinted, full: true,
                 height: 44, disabled: trimmedAddress.isEmpty, action: add)
        }
    }

    private var trimmedAddress: String {
        address.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func add() {
        guard !trimmedAddress.isEmpty else { return }
        addressFocused = false
        enrollment.start(address: trimmedAddress, openBrowser: openBrowser)
    }

    private var contacting: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView()
                Text("正在联系 Provider…")
                    .font(M.sans(15))
                    .foregroundStyle(M.text2)
            }
            MBtn(title: String(localized: "取消"), kind: .secondary, full: true, height: 44) { enrollment.cancel() }
        }
    }

    private func awaitingApproval(userCode: String, url: URL?, host: String, name: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(M.sans(16, weight: .semibold))
                    .foregroundStyle(M.text)
                Text(host)
                    .font(M.mono(12))
                    .foregroundStyle(M.text3)
            }
            Text("在浏览器里确认页面上的代码与下面一致，然后批准这台设备。批准后回到这里即可。")
                .font(M.sans(13))
                .foregroundStyle(M.text2)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: userCode)
                .font(.system(size: 34, weight: .semibold, design: .monospaced))
                .foregroundStyle(M.text)
                .tracking(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(M.inputBg)
                .clipShape(RoundedRectangle(cornerRadius: MRadius.lg))
                .accessibilityLabel(Text("核对码 \(userCode)"))
            HStack(spacing: 8) {
                ProgressView()
                Text("等待批准…")
                    .font(M.sans(13))
                    .foregroundStyle(M.text3)
            }
            MAdaptiveStack(spacing: 10) {
                if let url {
                    MBtn(title: String(localized: "再次打开批准页面"), icon: "globe", kind: .tinted, full: true, height: 44) {
                        openURL(url)
                    }
                }
                MBtn(title: String(localized: "取消"), kind: .secondary, full: true, height: 44) { enrollment.cancel() }
            }
        }
    }

    // MARK: - 本机验证

    private var confirmGroup: some View {
        let biometry = MobileBiometry.describe()
        return MInsetGroup(footer: String(localized: "打开可以控制的目标之前，先用面容 ID、触控 ID 或设备密码确认是你本人；五分钟内不再重复验证。这是这台设备自己的保护，Provider 看不到也代替不了。只能观看的目标不验证。")) {
            MInsetRow(icon: biometry.icon, label: String(localized: "控制前验证本机"), last: true,
                      trailing: MSwitch(String(localized: "控制前验证本机"), on: Bindable(directory).requiresLocalConfirm))
        }
    }
}
