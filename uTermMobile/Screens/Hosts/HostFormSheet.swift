import SwiftUI
import SwiftData

/// 新建 / 编辑服务器表单（真实写入 SwiftData + 钥匙串）。
struct HostFormSheet: View {
    let host: ServerProfile?
    /// 新建成功后回调（用于「保存后自动连接」）；编辑不触发。
    var onSaved: ((ServerProfile) -> Void)? = nil

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mAccent) private var accent
    @Query(sort: [SortDescriptor(\SSHKey.createdAt, order: .reverse)]) private var keys: [SSHKey]
    @Query(sort: [SortDescriptor(\VPNProfile.sortOrder), SortDescriptor(\VPNProfile.createdAt)])
    private var vpns: [VPNProfile]

    /// 表单字段（校验与写回见 `HostDraft`）。新建默认密码认证。
    @State private var draft = HostDraft()
    @State private var passwordRevealed = false
    /// 打开表单时读到的值。保存时只写用户真改过的字段：表单开着期间 CloudKit / 局域网
    /// 同步可能改了这台主机的分组、密钥等，整份写回会悄悄把它们改回旧值。
    @State private var original: HostDraft?
    @FocusState private var passwordFocused: Bool
    /// 保存出错（数据库写不进 / 钥匙串锁着存不了密码）。弹出说明；主机已存下的那种，确认后关表单。
    @State private var saveError: HostDraftSaveError?
    @State private var keyPickerOpen = false

    private var isEdit: Bool { host != nil }

    /// 「密钥」那一行右侧显示的值。
    private var selectedKeyLabel: String {
        guard let id = draft.keyID else { return String(localized: "未选择密钥") }
        // 引用的密钥被删了（或还没从 iCloud 同步过来）。
        return keys.first { $0.id == id }?.name ?? String(localized: "所选的密钥不存在")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    MInsetGroup(header: String(localized: "连接", comment: "主机表单分组：连接参数")) {
                        formInput(String(localized: "名称"), String(localized: "例如：prod-web-01"), $draft.name, autocap: .sentences)
                        formInput(String(localized: "主机地址"), String(localized: "example.com 或 10.0.0.1"), $draft.host,
                                  error: draft.hostError)
                        formInput(String(localized: "端口"), "22", $draft.port, keyboard: .numberPad,
                                  error: draft.portError, last: false)
                        formInput(String(localized: "用户名"), "root", $draft.username, last: true)
                    }

                    MInsetGroup(header: String(localized: "认证", comment: "主机表单分组：认证方式")) {
                        Picker("方式", selection: $draft.auth) {
                            Text("密码").tag(AuthMethod.password)
                            Text("SSH 密钥").tag(AuthMethod.privateKey)
                        }
                        .pickerStyle(.segmented)
                        .padding(12)

                        if draft.auth == .password {
                            MRowDivider()
                            HStack(spacing: 4) {
                                Text("密码").font(M.sans(15)).foregroundStyle(M.text)
                                Spacer()
                                Group {
                                    if passwordRevealed {
                                        TextField("••••••••", text: $draft.password)
                                    } else {
                                        SecureField("••••••••", text: $draft.password)
                                    }
                                }
                                .font(M.mono(14)).multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($passwordFocused)
                                .frame(maxWidth: 180)

                                MRevealButton(revealed: passwordRevealed, action: togglePasswordReveal)
                            }
                            .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 11)
                        } else {
                            MRowDivider()
                            if keys.isEmpty {
                                MInsetRow(label: String(localized: "未找到密钥"), sub: String(localized: "先在「设置 › SSH 密钥」中添加"), last: true)
                            } else {
                                // 只放一行，点进去再选：密钥多的时候平铺会把整个表单撑长（同 Mac 的下拉框）。
                                MInsetRow(icon: "key",
                                          label: String(localized: "hostForm.key", defaultValue: "密钥",
                                                        comment: "主机表单字段：选用的那一把 SSH 密钥（单数）"),
                                          value: selectedKeyLabel, chevron: true, last: true,
                                          onTap: { keyPickerOpen = true })
                            }
                        }
                    }

                    MInsetGroup(header: String(localized: "选项", comment: "主机表单分组")) {
                        formInput(String(localized: "分组", comment: "主机所属分组"), String(localized: "如 prod / dev（可空）"), $draft.group, autocap: .never, last: false)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("仅 SFTP").font(M.sans(15)).foregroundStyle(M.text)
                                Text("禁用终端，只允许文件浏览").font(M.sans(12)).foregroundStyle(M.text3)
                            }
                            Spacer()
                            MSwitch(String(localized: "仅 SFTP"), on: $draft.sftpOnly)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 9)
                    }

                    componentsGroup

                    // 前置 VPN 不往前摆：放在最后，而且要先在「设置 › 连接 › VPN」里加过 VPN 才出现。
                    if !vpns.isEmpty || draft.vpnID != nil { vpnGroup }
                }
                .padding(.top, 8).padding(.bottom, 40)
                .mReadableColumn()
            }
            .background(M.canvas)
            .navigationDestination(isPresented: $keyPickerOpen) {
                HostKeyPickerScreen(keys: keys, selection: $draft.keyID)
            }
            .navigationTitle(isEdit ? "编辑主机" : "新建主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }.disabled(!draft.isValid).fontWeight(.semibold)
                }
            }
        }
        .onAppear(perform: load)
        .alert("保存失败", item: $saveError) { error in
            Button("好") {
                saveError = nil
                // 主机已存下（只是密码没存上）：留着表单再点保存会被当成新建，存出第二台。
                if error.profileWasSaved { dismiss() }
            }
        } message: { error in
            Text(error.localizedDescription)
        }
    }

    /// 「前置 VPN」：连这台主机之前先建的 IPSec 隧道（在「设置 › 连接 › VPN」里管理）。
    /// 「主机组件」：uTerm 往这台主机上装东西前怎么处理（`RemoteInstallConsentStore`，只存本机），随「保存」写入。
    private var componentsGroup: some View {
        // Code 的执行程序目前只有 Mac 用。
        let items = RemoteInstallItem.allCases.filter { $0 != .agentRunner }
        return MInsetGroup(header: String(localized: "主机组件"), footer: RemoteInstallItem.settingsFootnote) {
            ForEach(items, id: \.self) { item in
                MInsetRow(label: item.displayName, sub: item.settingsHint, subMono: false,
                          last: item == items.last, trailing: decisionMenu(item))
            }
        }
    }

    private func decisionMenu(_ item: RemoteInstallItem) -> some View {
        MMenu {
            ForEach(RemoteInstallDecision.allCases, id: \.self) { decision in
                Button(decision.label) { draft.installDecisions[item] = decision }
            }
        } label: {
            HStack(spacing: 4) {
                Text(draft.installDecision(item).label).font(M.sans(15)).foregroundStyle(M.text2)
                MIcon(name: "chev-down", size: 11, color: M.text4)
            }
        }
    }

    private var vpnGroup: some View {
        MInsetGroup(header: String(localized: "前置 VPN"),
                    footer: vpns.isEmpty ? String(localized: "在「设置 › 连接 › VPN」里添加 VPN。") : nil) {
            vpnRow(id: nil, label: String(localized: "不经 VPN"), sub: nil, last: vpns.isEmpty && draft.vpnID == nil)
            ForEach(Array(vpns.enumerated()), id: \.element.id) { index, vpn in
                vpnRow(id: vpn.id, label: vpn.name, sub: vpn.summary, last: index == vpns.count - 1)
            }
            if let id = draft.vpnID, !vpns.contains(where: { $0.id == id }) {
                // 引用的 VPN 被删了（或还没从 iCloud 同步过来）：连接时当作没有。
                vpnRow(id: id, label: String(localized: "所选的 VPN 不存在"), sub: nil, last: true)
            }
        }
    }

    private func vpnRow(id: UUID?, label: String, sub: String?, last: Bool) -> some View {
        let selected = draft.vpnID == id
        let check = selected ? MIcon(name: "check", size: 15, color: accent) : nil
        return MInsetRow(label: label, sub: sub, last: last, trailing: check, onTap: { draft.vpnID = id })
            .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// 掩码 ⇄ 明文。`SecureField` 与 `TextField` 是两个不同的 UIKit 视图，换一个必然丢焦点
    /// —— 原来在编辑就等这拍界面更新落地后把焦点还回去，键盘不收。
    private func togglePasswordReveal() {
        let wasFocused = passwordFocused
        passwordRevealed.toggle()
        guard wasFocused else { return }
        Task {
            await Task.yield()
            passwordFocused = true
        }
    }

    @ViewBuilder
    private func formInput(_ label: String, _ placeholder: String, _ binding: Binding<String>,
                           keyboard: UIKeyboardType = .default,
                           autocap: TextInputAutocapitalization = .never,
                           error: String? = nil,
                           last: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack {
                // 不定宽：英 / 日 / 韩的「Host Address」「ホストアドレス」放不进 78pt。
                Text(label).font(M.sans(15)).foregroundStyle(M.text)
                    .fixedSize(horizontal: true, vertical: false)
                TextField(placeholder, text: binding)
                    .font(M.sans(15)).foregroundStyle(M.text)
                    .keyboardType(keyboard).textInputAutocapitalization(autocap)
                    .autocorrectionDisabled().multilineTextAlignment(.trailing)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            // 填错的地址 / 端口当场说明，保存按钮随之不可点（`HostDraft.isValid`）。
            if let error {
                Text(error)
                    .font(M.sans(12.5)).foregroundStyle(M.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }
            if !last { MRowDivider() }
        }
    }

    private func load() {
        guard let host else { return }
        draft = HostDraft(from: host)
        original = draft
    }

    private func save() {
        // 只写改过的字段；主机在表单打开期间被同步删掉时什么都不写（返回 nil）。
        do {
            let saved = try draft.save(original: original, to: host, context: context)
            if host == nil, let saved { onSaved?(saved) }
            dismiss()
        } catch {
            // 密码没存上时不触发「保存后自动连接」：没有密码连了也是认证失败。
            saveError = error
        }
    }
}

/// 主机表单「密钥」那一行点进去的一页：列出密钥库里的全部密钥，点一把即选中并返回。
struct HostKeyPickerScreen: View {
    let keys: [SSHKey]
    @Binding var selection: UUID?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.mAccent) private var accent

    var body: some View {
        ScrollView {
            MInsetGroup {
                ForEach(Array(keys.enumerated()), id: \.element.id) { index, key in
                    row(key, last: index == keys.count - 1)
                }
            }
            .padding(.top, 8).padding(.bottom, 40)
            .mReadableColumn()
        }
        .background(M.canvas)
        .navigationTitle("SSH 密钥")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ key: SSHKey, last: Bool) -> some View {
        let selected = selection == key.id
        let check = selected ? MIcon(name: "check", size: 15, color: accent) : nil
        // 选中只靠对勾图标（读屏读不到），补上「已选」状态。
        return MInsetRow(icon: "key", label: key.name, sub: key.typeLabel,
                         last: last, trailing: check, onTap: {
                             selection = key.id
                             dismiss()
                         })
            .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}
