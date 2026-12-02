import SwiftData
import SwiftUI
import UDesignKit

/// 新建 / 编辑一个前置 VPN（macOS）。外观同主机表单（`ServerFormView`）；字段、校验、写回在共享的 `VPNDraft`。
struct VPNFormView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    /// nil = 新建。
    let editing: VPNProfile?
    /// 保存成功后（主机表单里新建 VPN 时据此选中它）。
    var onSaved: ((VPNProfile) -> Void)? = nil

    @State private var draft = VPNDraft()
    @State private var original: VPNDraft?
    /// 测试连接用的 ID：新建时还没有 VPN，固定一个，免得每次测试换一条隧道键。
    @State private var testID = UUID()
    @State private var testTask: Task<Void, Never>?
    @State private var testGeneration = 0
    @State private var testInFlight = false
    @State private var testResult: (ok: Bool, message: String)?
    @State private var approval = VPNCertificateApproval()
    @State private var importing: ImportTarget?
    @State private var importError: String?
    @State private var saveError: VPNDraftSaveError?

    private enum ImportTarget: Identifiable {
        case client, authority
        var id: Self { self }
    }

    private let keychain = KeychainStore()

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Rectangle().fill(UD.border).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    kindSection
                    serverSection
                    credentialSection
                    if draft.serverUsesCertificate { serverTrustSection }
                }
                .padding(.horizontal, 22).padding(.vertical, 20)
            }
            Rectangle().fill(UD.border).frame(height: 1)
            footer
        }
        .frame(width: 540)
        .frame(maxHeight: 680)
        .background(UD.bg)
        .background { WorkspaceWindowAppearance() }
        .onAppear(perform: load)
        .onDisappear {
            testTask?.cancel()
            approval.answer(false)
        }
        .fileImporter(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } }),
                      allowedContentTypes: importing == .authority ? VPNCertificateFile.authorityTypes
                                                                   : VPNCertificateFile.clientTypes) { result in
            handleImport(result)
        }
        .alert("信任这台服务器的证书？", item: Binding(get: { approval.request }, set: { _ in })) { request in
            Button("信任") {
                // 记进草稿：保存后正式连接直接放行这张证书。
                draft.pinnedFingerprints.insert(request.problem.fingerprintKey)
                approval.answer(true)
            }
            Button("取消", role: .cancel) { approval.answer(false) }
        } message: { request in
            Text(request.problem.explanation)
        }
        .alert("导入失败", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("好") { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .alert("保存失败", item: $saveError) { error in
            Button("好") {
                saveError = nil
                if error.profileWasSaved { dismiss() }
            }
        } message: { error in
            Text(error.localizedDescription)
        }
    }

    // MARK: - 标题栏

    private var titleBar: some View {
        ZStack {
            Text(editing == nil ? String(localized: "新建 VPN") : String(localized: "编辑 VPN"))
                .font(.system(size: 13, weight: .medium)).foregroundStyle(UD.text)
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

    // MARK: - 各节

    private var kindSection: some View {
        DarkFormSection(title: String(localized: "类型")) {
            VStack(spacing: 6) {
                ForEach(VPNKind.allCases, id: \.self) { kind in
                    VPNKindRow(kind: kind, selected: draft.kind == kind) { draft.kind = kind }
                }
            }
        }
    }

    private var serverSection: some View {
        DarkFormSection(title: String(localized: "服务器")) {
            DarkFormField(label: String(localized: "名称", comment: "VPN 名称")) {
                UDTextField(placeholder: String(localized: "例如：公司 VPN"), text: $draft.name)
            }
            DarkFormField(label: String(localized: "服务器地址")) {
                UDTextField(placeholder: "vpn.example.com", text: $draft.server, monospaced: true)
            }
            if draft.kind != .ciscoIPSec {
                DarkFormField(label: String(localized: "服务器标识"),
                              hint: draft.serverUsesCertificate ? String(localized: "可选，默认核对服务器地址")
                                                                     : String(localized: "可选")) {
                    UDTextField(placeholder: "vpn.example.com", text: $draft.remoteIdentifier, monospaced: true)
                }
            }
        }
    }

    @ViewBuilder
    private var credentialSection: some View {
        DarkFormSection(title: String(localized: "登录")) {
            switch draft.kind {
            case .ikev2SharedSecret:
                sharedSecretField(label: String(localized: "共享密钥"))
                localIdentifierField(hint: String(localized: "可选"))
            case .ikev2Password:
                usernameField(hint: nil)
                passwordField
                sharedSecretField(label: String(localized: "共享密钥"),
                                  hint: String(localized: "可选，服务器用共享密钥证明自己时填（如 FortiGate）"))
                localIdentifierField(hint: String(localized: "可选，默认用用户名"))
            case .ikev2Certificate:
                clientCertificateField
                DarkFormField(label: String(localized: "证书密码"), hint: String(localized: "仅保存在系统钥匙串")) {
                    UDTextField(placeholder: "••••••••", text: $draft.certificatePassword, isSecure: true, revealable: true)
                }
                localIdentifierField(hint: String(localized: "可选，默认用证书的主题"))
            case .ciscoIPSec:
                DarkFormField(label: String(localized: "组名"), hint: String(localized: "可选，留空走 Main Mode")) {
                    UDTextField(placeholder: "vpn-group", text: $draft.localIdentifier, monospaced: true)
                }
                sharedSecretField(label: String(localized: "组密码"))
                usernameField(hint: String(localized: "可选，服务器要求 XAuth 时填"))
                if !draft.trimmedUsername.isEmpty { passwordField }
            }
        }
    }

    private var serverTrustSection: some View {
        DarkFormSection(title: String(localized: "服务器证书")) {
            DarkFormField(label: String(localized: "根证书"),
                          hint: String(localized: "可选，服务器证书不是公共机构签发的时导入")) {
                certificateRow(
                    title: draft.trustedCertificate.flatMap(VPNCertificateSummary.subject(der:)),
                    placeholder: String(localized: "使用系统信任的证书"),
                    importTitle: String(localized: "导入…"),
                    onImport: { importing = .authority },
                    onRemove: draft.trustedCertificate == nil ? nil : { draft.trustedCertificate = nil })
            }
            if !draft.pinnedFingerprints.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal").foregroundStyle(UD.success)
                    Text("已信任 \(draft.pinnedFingerprints.count) 张服务器证书")
                        .font(.system(size: 12)).foregroundStyle(UD.text2)
                    Spacer()
                    UDButton(title: String(localized: "清除"), style: .secondary) { draft.pinnedFingerprints = [] }
                }
            }
        }
    }

    // MARK: - 字段

    private func sharedSecretField(label: String, hint: String = String(localized: "仅保存在系统钥匙串")) -> some View {
        DarkFormField(label: label, hint: hint) {
            UDTextField(placeholder: "••••••••", text: $draft.sharedSecret, isSecure: true, revealable: true)
        }
    }

    private func usernameField(hint: String?) -> some View {
        DarkFormField(label: String(localized: "用户名"), hint: hint) {
            UDTextField(placeholder: "alice", text: $draft.username, monospaced: true)
        }
    }

    private var passwordField: some View {
        DarkFormField(label: String(localized: "密码"), hint: String(localized: "仅保存在系统钥匙串")) {
            UDTextField(placeholder: "••••••••", text: $draft.password, isSecure: true, revealable: true)
        }
    }

    private func localIdentifierField(hint: String) -> some View {
        DarkFormField(label: String(localized: "本机标识"), hint: hint) {
            UDTextField(placeholder: "client@example.com", text: $draft.localIdentifier, monospaced: true)
        }
    }

    private var clientCertificateField: some View {
        DarkFormField(label: String(localized: "客户端证书"), hint: String(localized: "带私钥的 .p12 文件")) {
            certificateRow(
                title: draft.certificate == nil ? nil : String(localized: "已导入"),
                placeholder: String(localized: "未导入"),
                importTitle: draft.certificate == nil ? String(localized: "导入…") : String(localized: "替换…"),
                onImport: { importing = .client },
                onRemove: nil)
        }
    }

    private func certificateRow(title: String?, placeholder: String, importTitle: String,
                                onImport: @escaping () -> Void, onRemove: (() -> Void)?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: title == nil ? "doc.badge.plus" : "checkmark.seal.fill")
                .foregroundStyle(title == nil ? UD.text4 : UD.accent)
            Text(title ?? placeholder)
                .font(.system(size: 12.5))
                .foregroundStyle(title == nil ? UD.text4 : UD.text)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if let onRemove {
                UDButton(title: String(localized: "移除"), style: .secondary, action: onRemove)
            }
            UDButton(title: importTitle, style: .secondary, action: onImport)
        }
        .padding(.horizontal, 10).frame(height: 36)
        .background { RoundedRectangle(cornerRadius: 7).fill(UD.fillFaint) }
    }

    // MARK: - 页脚

    private var footer: some View {
        HStack(spacing: 10) {
            UDButton(title: testInFlight ? String(localized: "取消测试") : String(localized: "测试连接"), style: .secondary) {
                if testInFlight { cancelTest() } else { startTest() }
            }
            .disabled(!testInFlight && !draft.isValid)
            .help("用已填写的设置建一次 VPN，看能不能连上，无需先保存")

            if testInFlight {
                UDIndeterminateBar().frame(width: 60)
            } else if let result = testResult {
                Label(result.message, systemImage: result.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(UD.caption)
                    .foregroundStyle(result.ok ? UD.success : UD.danger)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: 240, alignment: .leading)
                    .help(result.message)
            } else if let missing = draft.missingField {
                Text(missing).font(UD.caption).foregroundStyle(UD.text4)
            }

            Spacer(minLength: 8)
            UDButton(title: String(localized: "取消"), style: .secondary, trailingHint: "esc") { dismiss() }
                .keyboardShortcut(.cancelAction)
            UDButton(title: String(localized: "保存"), trailingHint: "⌘↵") { save() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!draft.isValid)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(UD.panel)
    }

    // MARK: - 动作

    private func load() {
        guard let editing else { return }
        draft = VPNDraft(from: editing, keychain: keychain)
        original = draft
        testID = editing.id
    }

    private func save() {
        do {
            if let vpn = try draft.save(original: original, to: editing, context: modelContext, keychain: keychain) {
                onSaved?(vpn)
            }
            dismiss()
        } catch {
            saveError = error
        }
    }

    private func handleImport(_ result: Result<URL, Error>) {
        let target = importing
        importing = nil
        guard case .success(let url) = result else { return }
        do {
            switch target {
            case .client: draft.certificate = try VPNCertificateFile.read(url)
            case .authority: draft.trustedCertificate = try VPNCertificateFile.readAuthority(url)
            case nil: break
            }
        } catch {
            importError = FriendlyError.describe(error)
        }
    }

    private func startTest() {
        testGeneration &+= 1
        let generation = testGeneration
        testResult = nil
        testInFlight = true
        let snapshot = draft.snapshot(id: testID)
        let secrets = draft.secretReader
        let approver = approval.approver
        testTask = Task {
            let outcome: (Bool, String)
            do {
                let success = try await VPNTester.run(snapshot, secrets: secrets, approve: approver)
                outcome = (true, success.message)
            } catch let error as VPNConnectError {
                outcome = (false, error.detail)
            } catch {
                outcome = (false, FriendlyError.describe(error))
            }
            guard generation == testGeneration, !Task.isCancelled else { return }
            testInFlight = false
            testResult = outcome
        }
    }

    private func cancelTest() {
        testGeneration &+= 1
        testTask?.cancel()
        testTask = nil
        approval.answer(false)
        testInFlight = false
        testResult = nil
    }
}

/// 选 VPN 类型的一行：单选圆点 + 名字 + 一句说明。
private struct VPNKindRow: View {
    let kind: VPNKind
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 13))
                    .foregroundStyle(selected ? UD.accent : UD.text4)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(UD.text)
                    Text(kind.detail).font(.system(size: 11.5)).foregroundStyle(UD.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background { RoundedRectangle(cornerRadius: 7).fill(selected ? UD.accentSoft : UD.fillFaint) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}
