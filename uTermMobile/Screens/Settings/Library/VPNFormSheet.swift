import SwiftData
import SwiftUI

/// 新建 / 编辑一个前置 VPN（iOS）。字段、校验、写回在共享的 `VPNDraft`；「测试连接」建一次隧道就断开，
/// 服务器证书不受信任时弹确认框，信任后指纹记进这个 VPN 的设置。
struct VPNFormSheet: View {
    let vpn: VPNProfile?

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mAccent) private var accent

    @State private var draft = VPNDraft()
    @State private var original: VPNDraft?
    @State private var testID = UUID()
    @State private var testTask: Task<Void, Never>?
    @State private var testGeneration = 0
    @State private var testInFlight = false
    @State private var testResult: (ok: Bool, message: String)?
    @State private var approval = VPNCertificateApproval()
    @State private var importing: ImportTarget?
    @State private var importError: String?
    @State private var saveError: VPNDraftSaveError?
    @State private var confirmingDelete = false

    private enum ImportTarget { case client, authority }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    MInsetGroup(header: String(localized: "类型")) {
                        Picker(String(localized: "类型"), selection: $draft.kind) {
                            ForEach(VPNKind.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.menu)
                        .tint(accent)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        MRowDivider()
                        Text(draft.kind.detail)
                            .font(M.sans(12.5)).foregroundStyle(M.text3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                    }

                    MInsetGroup(header: String(localized: "服务器")) {
                        input(String(localized: "名称", comment: "VPN 名称"), String(localized: "例如：公司 VPN"), $draft.name,
                              autocap: .sentences)
                        input(String(localized: "服务器地址"), "vpn.example.com", $draft.server,
                              last: draft.kind == .ciscoIPSec)
                        if draft.kind != .ciscoIPSec {
                            input(String(localized: "服务器标识"), String(localized: "可选"), $draft.remoteIdentifier, last: true)
                        }
                    }

                    credentialGroup

                    if draft.serverUsesCertificate { trustGroup }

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
                    Button("保存") { save() }.disabled(!draft.isValid).fontWeight(.semibold)
                }
            }
        }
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
        MInsetGroup(header: String(localized: "登录"),
                    footer: String(localized: "密钥和密码只保存在钥匙串，经 iCloud 钥匙串同步。")) {
            switch draft.kind {
            case .ikev2SharedSecret:
                secure(String(localized: "共享密钥"), $draft.sharedSecret)
                input(String(localized: "本机标识"), String(localized: "可选"), $draft.localIdentifier, last: true)
            case .ikev2Password:
                input(String(localized: "用户名"), "alice", $draft.username)
                secure(String(localized: "密码"), $draft.password)
                secure(String(localized: "共享密钥"), $draft.sharedSecret,
                       placeholder: String(localized: "可选（如 FortiGate）"))
                input(String(localized: "本机标识"), String(localized: "可选，默认用用户名"), $draft.localIdentifier, last: true)
            case .ikev2Certificate:
                MInsetRow(label: String(localized: "客户端证书"),
                          sub: draft.certificate == nil ? String(localized: "未导入（带私钥的 .p12）") : String(localized: "已导入"),
                          trailing: Text(draft.certificate == nil ? "导入" : "替换").font(M.sans(15)).foregroundStyle(accent),
                          onTap: { importing = .client })
                secure(String(localized: "证书密码"), $draft.certificatePassword)
                input(String(localized: "本机标识"), String(localized: "可选，默认用证书的主题"), $draft.localIdentifier, last: true)
            case .ciscoIPSec:
                input(String(localized: "组名"), String(localized: "可选，留空走 Main Mode"), $draft.localIdentifier)
                secure(String(localized: "组密码"), $draft.sharedSecret)
                input(String(localized: "用户名"), String(localized: "可选（XAuth）"), $draft.username,
                      last: draft.trimmedUsername.isEmpty)
                if !draft.trimmedUsername.isEmpty {
                    secure(String(localized: "密码"), $draft.password, last: true)
                }
            }
        }
    }

    private var trustGroup: some View {
        MInsetGroup(header: String(localized: "服务器证书"),
                    footer: String(localized: "服务器证书不是公共机构签发的时，导入签发它的根证书，或者点「测试连接」核对后信任它。")) {
            MInsetRow(label: String(localized: "根证书"),
                      sub: draft.trustedCertificate.flatMap(VPNCertificateSummary.subject(der:))
                          ?? String(localized: "使用系统信任的证书"),
                      last: draft.trustedCertificate == nil && draft.pinnedFingerprints.isEmpty,
                      trailing: Text(draft.trustedCertificate == nil ? "导入" : "替换").font(M.sans(15)).foregroundStyle(accent),
                      onTap: { importing = .authority })
            if draft.trustedCertificate != nil {
                MInsetRow(label: String(localized: "移除根证书"), danger: true,
                          last: draft.pinnedFingerprints.isEmpty,
                          onTap: { draft.trustedCertificate = nil })
            }
            if !draft.pinnedFingerprints.isEmpty {
                MInsetRow(label: String(localized: "已信任 \(draft.pinnedFingerprints.count) 张服务器证书"),
                          last: true, trailing: Text("清除").font(M.sans(15)).foregroundStyle(M.danger),
                          onTap: { draft.pinnedFingerprints = [] })
            }
        }
    }

    private var testGroup: some View {
        MInsetGroup(footer: draft.missingField) {
            HStack(spacing: 10) {
                Button {
                    if testInFlight { cancelTest() } else { startTest() }
                } label: {
                    Text(testInFlight ? "取消测试" : "测试连接").font(M.sans(15)).foregroundStyle(accent)
                }
                .disabled(!testInFlight && !draft.isValid)
                Spacer()
                if testInFlight { ProgressView() }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            if let result = testResult {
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
        guard count > 0 else { return String(localized: "删除这个 VPN？它的密钥和证书会从钥匙串里一并删掉。") }
        return String(localized: "有 \(count) 台主机用它做前置 VPN，删掉后这些主机改为直接连接。它的密钥和证书会从钥匙串里一并删掉。")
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

    // MARK: - 动作

    private func load() {
        guard let vpn else { return }
        draft = VPNDraft(from: vpn)
        original = draft
        testID = vpn.id
    }

    private func save() {
        do {
            try draft.save(original: original, to: vpn, context: context)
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
                outcome = (true, try await VPNTester.run(snapshot, secrets: secrets, approve: approver).message)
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
