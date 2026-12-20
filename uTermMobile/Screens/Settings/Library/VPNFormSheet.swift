import SwiftData
import SwiftUI

/// 新建 / 编辑一个前置 VPN（iOS）。字段、校验、写回在共享的 `VPNDraft`；「测试连接」建一次隧道就断开，
/// 服务器证书不受信任时弹确认框，信任后指纹记进这个 VPN 的设置。
struct VPNFormSheet: View {
    let vpn: VPNProfile?

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mAccent) private var accent

    @State private var model = VPNFormModel()
    @State private var confirmingDelete = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    MInsetGroup(header: String(localized: "类型")) {
                        Picker(String(localized: "类型"), selection: $model.draft.kind) {
                            ForEach(VPNKind.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.menu)
                        .tint(accent)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        MRowDivider()
                        Text(model.draft.kind.detail)
                            .font(M.sans(12.5)).foregroundStyle(M.text3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                    }

                    MInsetGroup(header: String(localized: "服务器")) {
                        input(String(localized: "名称", comment: "VPN 名称"), String(localized: "例如：公司 VPN"), $model.draft.name,
                              autocap: .sentences)
                        input(String(localized: "服务器地址"), "vpn.example.com", $model.draft.server,
                              last: model.draft.kind == .ciscoIPSec)
                        if model.draft.kind != .ciscoIPSec {
                            input(String(localized: "服务器标识"), String(localized: "可选"), $model.draft.remoteIdentifier, last: true)
                        }
                    }

                    credentialGroup

                    if model.draft.serverUsesCertificate { trustGroup }

                    testGroup

                    if vpn != nil {
                        MInsetGroup {
                            MInsetRow(label: String(localized: "删除 VPN"), danger: true, last: true,
                                      onTap: { confirmingDelete = true })
                        }
                    }
                }
                .padding(.top, 8).padding(.bottom, 40)
                .mReadableColumn()
            }
            .background(M.canvas)
            .navigationTitle(vpn == nil ? "新建 VPN" : "编辑 VPN")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if model.save(to: vpn, context: context) { dismiss() }
                    }
                    .disabled(!model.draft.isValid).fontWeight(.semibold)
                }
            }
        }
        .onAppear { model.load(from: vpn) }
        .onDisappear { model.cleanup() }
        .fileImporter(isPresented: Binding(get: { model.importing != nil }, set: { if !$0 { model.importing = nil } }),
                      allowedContentTypes: model.allowedImportTypes) { result in
            model.handleImport(result)
        }
        .alert("信任这台服务器的证书？", item: Binding(get: { model.approval.request }, set: { _ in })) { request in
            Button("信任") { model.approveServerCertificate(request) }
            Button("取消", role: .cancel) { model.rejectServerCertificate() }
        } message: { request in
            Text(request.problem.explanation)
        }
        .alert("导入失败", isPresented: Binding(get: { model.importError != nil }, set: { if !$0 { model.importError = nil } })) {
            Button("好") { model.importError = nil }
        } message: {
            Text(model.importError ?? "")
        }
        .alert("保存失败", item: $model.saveError) { error in
            Button("好") {
                model.saveError = nil
                if error.profileWasSaved { dismiss() }
            }
        } message: { error in
            Text(error.localizedDescription)
        }
        .confirmationDialog(deletePrompt, isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let vpn { VPNProfileStore(context: context).delete(vpn) }
                dismiss()
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - 分组

    @ViewBuilder private var credentialGroup: some View {
        MInsetGroup(header: String(localized: "登录")) {
            switch model.draft.kind {
            case .ikev2SharedSecret:
                secure(String(localized: "共享密钥"), $model.draft.sharedSecret)
                input(String(localized: "本机标识"), String(localized: "可选"), $model.draft.localIdentifier, last: true)
            case .ikev2Password:
                input(String(localized: "用户名"), "alice", $model.draft.username)
                secure(String(localized: "密码"), $model.draft.password)
                secure(String(localized: "共享密钥"), $model.draft.sharedSecret,
                       placeholder: String(localized: "可选（如 FortiGate）"))
                input(String(localized: "本机标识"), String(localized: "可选，默认用用户名"), $model.draft.localIdentifier, last: true)
            case .ikev2Certificate:
                MInsetRow(label: String(localized: "客户端证书"),
                          sub: model.draft.certificate == nil ? String(localized: "未导入（带私钥的 .p12）") : String(localized: "已导入"),
                          trailing: Text(model.draft.certificate == nil ? "导入" : "替换").font(M.sans(15)).foregroundStyle(accent),
                          onTap: { model.importing = .client })
                secure(String(localized: "证书密码"), $model.draft.certificatePassword)
                input(String(localized: "本机标识"), String(localized: "可选，默认用证书的主题"), $model.draft.localIdentifier, last: true)
            case .ciscoIPSec:
                input(String(localized: "组名"), String(localized: "可选，留空走 Main Mode"), $model.draft.localIdentifier)
                secure(String(localized: "组密码"), $model.draft.sharedSecret)
                input(String(localized: "用户名"), String(localized: "可选（XAuth）"), $model.draft.username,
                      last: model.draft.trimmedUsername.isEmpty)
                if !model.draft.trimmedUsername.isEmpty {
                    secure(String(localized: "密码"), $model.draft.password, last: true)
                }
            }
        }
    }

    private var trustGroup: some View {
        MInsetGroup(header: String(localized: "服务器证书"),
                    footer: String(localized: "证书非公共机构签发时，导入其根证书，或在「测试连接」中核对后信任。")) {
            MInsetRow(label: String(localized: "根证书"),
                      sub: model.draft.trustedCertificate.flatMap(VPNCertificateSummary.subject(der:))
                          ?? String(localized: "使用系统信任的证书"),
                      last: model.draft.trustedCertificate == nil && model.draft.pinnedFingerprints.isEmpty,
                      trailing: Text(model.draft.trustedCertificate == nil ? "导入" : "替换").font(M.sans(15)).foregroundStyle(accent),
                      onTap: { model.importing = .authority })
            if model.draft.trustedCertificate != nil {
                MInsetRow(label: String(localized: "移除根证书"), danger: true,
                          last: model.draft.pinnedFingerprints.isEmpty,
                          onTap: { model.draft.trustedCertificate = nil })
            }
            if !model.draft.pinnedFingerprints.isEmpty {
                MInsetRow(label: String(localized: "已信任 \(model.draft.pinnedFingerprints.count) 张服务器证书"),
                          last: true, trailing: Text("清除").font(M.sans(15)).foregroundStyle(M.danger),
                          onTap: { model.draft.pinnedFingerprints = [] })
            }
        }
    }

    private var testGroup: some View {
        MInsetGroup(footer: model.draft.missingField) {
            HStack(spacing: 10) {
                Button {
                    model.toggleTest()
                } label: {
                    Text(model.testInFlight ? "取消测试" : "测试连接").font(M.sans(15)).foregroundStyle(accent)
                }
                .disabled(!model.testInFlight && !model.draft.isValid)
                Spacer()
                if model.testInFlight { ProgressView() }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            if let result = model.testResult {
                MRowDivider()
                Label(result.message, systemImage: result.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(M.sans(13)).foregroundStyle(result.ok ? M.success : M.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
    }

    private var deletePrompt: String {
        let count = vpn.map { VPNProfileStore(context: context).hosts(using: $0.id).count } ?? 0
        guard count > 0 else { return String(localized: "删除这个 VPN？其密钥和证书将一并删除。") }
        return String(localized: "有 \(count) 台主机使用此 VPN，删除后将改为直接连接。其密钥和证书将一并删除。")
    }

    // MARK: - 行

    private func input(_ label: String, _ placeholder: String, _ binding: Binding<String>,
                       autocap: TextInputAutocapitalization = .never, last: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(label).font(M.sans(15)).foregroundStyle(M.text)
                    .fixedSize(horizontal: true, vertical: false)
                TextField(placeholder, text: binding)
                    .font(M.sans(15)).foregroundStyle(M.text)
                    .textInputAutocapitalization(autocap)
                    .autocorrectionDisabled().multilineTextAlignment(.trailing)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            if !last { MRowDivider() }
        }
    }

    private func secure(_ label: String, _ binding: Binding<String>, placeholder: String = "••••••••",
                        last: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(label).font(M.sans(15)).foregroundStyle(M.text)
                    .fixedSize(horizontal: true, vertical: false)
                SecureField(placeholder, text: binding)
                    .font(M.mono(14)).multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            if !last { MRowDivider() }
        }
    }
}
