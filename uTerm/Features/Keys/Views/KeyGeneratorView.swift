import UDesignKit
import SwiftUI
import USSHKit

/// 生成新密钥面板（设计稿 `keys.jsx` 的 `KeyGenerator`）。按已定方案**不设口令**
/// —— 生成的私钥明文存钟匙串（系统加密 + iCloud e2e）。生成在后台线程跑（RSA
/// 4096 约 1 秒），完成回主线程经 `onCreate` 落库。
struct KeyGeneratorView: View {
    let onCancel: () -> Void
    let onCreate: (SSHKey) -> Void

    @State private var name = ""
    @State private var type: SSHKeyKind = .ed25519
    @State private var rsaBits = 4096
    // 不用 `Host.current()`：它要做本机名解析，DNS 不通时会卡住主线程；而 `@State` 初值每次重建视图都会再算一遍。
    @State private var comment = NSUserName() + "@" + LANSyncCoordinator.localDeviceName()
    @State private var generating = false
    @State private var errorText: String?
    @State private var nameTouched = false
    /// 生成中的任务：点「取消」、面板被换掉时取消它（`KeyGeneration` 被取消就不写钥匙串）。
    /// 改前没存，RSA-4096 生成的一两秒里点了取消，密钥照样写进钥匙串、插进列表、被选中。
    @State private var generation: Task<Void, Never>?

    private let keyStore = KeyStore()

    private enum KeyFamily: Hashable {
        case ed25519
        case rsa
        case ecdsa
    }

    private var familyBinding: Binding<KeyFamily> {
        Binding {
            switch type {
            case .ed25519: .ed25519
            case .rsa: .rsa
            case .ecdsaP256, .ecdsaP384, .ecdsaP521: .ecdsa
            }
        } set: { family in
            switch family {
            case .ed25519: type = .ed25519
            case .rsa: type = .rsa
            case .ecdsa: type = .ecdsaP256
            }
        }
    }

    private var isECDSA: Bool {
        switch type {
        case .ecdsaP256, .ecdsaP384, .ecdsaP521: true
        case .ed25519, .rsa: false
        }
    }

    private var nameEmpty: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var nameError: String? {
        (nameTouched && nameEmpty) ? String(localized: "名称不能为空") : nil
    }

    private var canGenerate: Bool {
        !nameEmpty && !generating
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("生成新密钥").font(.system(size: 17, weight: .medium)).foregroundStyle(UD.text)
                    Text("私钥保存在钥匙串，开启 iCloud 钥匙串后会同步到你的其他设备；拷贝公钥后，把它添加到主机的 ~/.ssh/authorized_keys。")
                        .font(.system(size: 12)).foregroundStyle(UD.text3)
                }

                    DarkFormSection(title: String(localized: "基础", comment: "表单分组：基础信息")) {
                    DarkFormField(label: String(localized: "名称"), hint: String(localized: "在 uTerm 内引用")) {
                        UDTextField(placeholder: String(localized: "例如：default"), text: $name,
                                    errorMessage: nameError)
                            .accessibilityValue(nameError ?? "")
                            .onChange(of: name) { _, _ in nameTouched = true }
                    }
                    DarkFormField(label: String(localized: "类型", comment: "SSH 密钥类型")) {
                        UDSegmented(selection: familyBinding, options: [
                            (.ed25519, String(localized: "Ed25519（推荐）")), (.rsa, "RSA"), (.ecdsa, "ECDSA"),
                        ])
                    }
                    if isECDSA {
                        DarkFormField(label: String(localized: "曲线", comment: "ECDSA 密钥的椭圆曲线")) {
                            UDSegmented(selection: $type, options: [
                                (.ecdsaP256, "P-256"), (.ecdsaP384, "P-384"), (.ecdsaP521, "P-521"),
                            ])
                        }
                    }
                    if type == .rsa {
                        DarkFormField(label: String(localized: "位数", comment: "RSA 密钥位数")) {
                            UDSegmented(selection: $rsaBits, options: [
                                (2048, "2048"), (3072, "3072"), (4096, "4096"),
                            ])
                        }
                    }
                    DarkFormField(label: String(localized: "注释", comment: "SSH 密钥的注释字段"), hint: String(localized: "附在公钥末尾，便于辨识")) {
                        UDTextField(placeholder: "", text: $comment, monospaced: true)
                    }
                }

                if let errorText {
                    Text(errorText).font(.system(size: 11.5)).foregroundStyle(UD.danger)
                }

                HStack(spacing: 10) {
                    Text(type == .rsa ? "生成约需 1 秒" : "立即生成")
                        .font(.system(size: 11)).foregroundStyle(UD.text4)
                    Spacer()
                    UDButton(title: String(localized: "取消"), style: .secondary, action: cancel)
                    UDButton(title: generating ? String(localized: "生成中…") : String(localized: "生成密钥"), action: generate)
                        .disabled(!canGenerate)
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 24)
        }
        .onDisappear { generation?.cancel() }
    }

    private func cancel() {
        generation?.cancel()
        onCancel()
    }

    private func generate() {
        generating = true
        errorText = nil
        let chosenType = type
        let bits = rsaBits
        let cmt = comment
        let nm = name

        generation = Task {
            let result = await KeyGeneration.run(
                kind: chosenType, bits: bits, name: nm, comment: cmt, keyStore: keyStore)
            generating = false
            switch result {
            case .success(let key):
                // 写完钥匙串的那一刻才取消：撤掉，别插进列表。
                guard !Task.isCancelled else {
                    keyStore.delete(keyID: key.id)
                    return
                }
                onCreate(key)
            case .failure(.cancelled):
                return
            case .failure(.failed(let message)):
                errorText = message
            }
        }
    }
}
