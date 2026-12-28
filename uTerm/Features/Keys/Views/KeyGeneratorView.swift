import AppKit
import UDesignKit
import USSHKit

/// 生成新密钥面板（设计稿 `keys.jsx` 的 `KeyGenerator`）。按已定方案**不设口令**
/// —— 生成的私钥明文存钥匙串（系统加密 + iCloud e2e）。生成在后台线程跑（RSA
/// 4096 约 1 秒），完成回主线程经 `onCreate` 落库。
final class KeyGeneratorPage: SettingsSectionView {
    private enum Family: Hashable {
        case ed25519
        case rsa
        case ecdsa
    }

    @MainActor @Observable
    fileprivate final class State {
        var name = ""
        var nameTouched = false
        var type: SSHKeyKind = .ed25519
        var rsaBits = 4096
        // 不用 `Host.current()`：它要做本机名解析，DNS 不通时会卡住主线程。
        var comment = NSUserName() + "@" + LANSyncCoordinator.localDeviceName()
        var generating = false
        var problem: String?

        var nameEmpty: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var isECDSA: Bool { type != .ed25519 && type != .rsa }
    }

    private let state = State()
    private let keyStore = KeyStore()
    private let onCreate: (SSHKey) -> Void
    /// 生成中的任务：点「取消」、面板被换掉时取消它（`KeyGeneration` 被取消就不写钥匙串）。
    nonisolated(unsafe) private var generation: Task<Void, Never>?

    init(onCancel: @escaping () -> Void, onCreate: @escaping (SSHKey) -> Void) {
        self.onCreate = onCreate
        super.init()
        let state = self.state
        let name = UDTextFieldView(placeholder: String(localized: "例如：default")) {
            state.name = $0
            state.nameTouched = true
        }
        let family = UDSegmentedView<Family>(selection: .ed25519, options: [
            (.ed25519, String(localized: "Ed25519（推荐）")), (.rsa, "RSA"), (.ecdsa, "ECDSA"),
        ]) { state.type = switch $0 { case .ed25519: .ed25519; case .rsa: .rsa; case .ecdsa: .ecdsaP256 } }
        let curve = UDSegmentedView<SSHKeyKind>(selection: .ecdsaP256, options: [
            (.ecdsaP256, "P-256"), (.ecdsaP384, "P-384"), (.ecdsaP521, "P-521"),
        ]) { state.type = $0 }
        let bits = UDSegmentedView(selection: 4096, options: [(2048, "2048"), (3072, "3072"), (4096, "4096")]) { state.rsaBits = $0 }
        let comment = UDTextFieldView(text: state.comment, monospaced: true) { state.comment = $0 }
        let curveRow = FormParts.field(String(localized: "曲线", comment: "ECDSA 密钥的椭圆曲线"), curve)
        let bitsRow = FormParts.field(String(localized: "位数", comment: "RSA 密钥位数"), bits)
        let problem = FormParts.problem()
        let hint = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        let cancel = UDButtonView(String(localized: "取消"), style: .secondary) { [weak self] in
            self?.generation?.cancel()
            onCancel()
        }
        let create = UDButtonView("") { [weak self] in self?.generate() }

        fill(with: FormParts.page([
            FormParts.header(String(localized: "生成新密钥"),
                             String(localized: "私钥保存在钥匙串，开启 iCloud 钥匙串后会同步到你的其他设备；拷贝公钥后，把它添加到主机的 ~/.ssh/authorized_keys。")),
            FormParts.section(String(localized: "基础", comment: "表单分组：基础信息"), [
                FormParts.field(String(localized: "名称"), hint: String(localized: "在 uTerm 内引用"), name),
                FormParts.field(String(localized: "类型", comment: "SSH 密钥类型"), family),
                curveRow, bitsRow,
                FormParts.field(String(localized: "注释", comment: "SSH 密钥的注释字段"), hint: String(localized: "附在公钥末尾，便于辨识"), comment),
            ]),
            problem,
            UDDialogStack.row([hint, cancel, create], spacing: 10),
        ]))
        observe {
            name.errorMessage = state.nameTouched && state.nameEmpty ? String(localized: "名称不能为空") : nil
            curveRow.isHidden = !state.isECDSA
            bitsRow.isHidden = state.type != .rsa
            if state.isECDSA { curve.selection = state.type }
            FormParts.show(state.problem, in: problem)
            hint.text = state.type == .rsa ? String(localized: "生成约需 1 秒") : String(localized: "立即生成")
            create.title = state.generating ? String(localized: "生成中…") : String(localized: "生成密钥")
            create.isEnabled = !state.nameEmpty && !state.generating
        }
    }

    deinit { generation?.cancel() }

    private func generate() {
        state.generating = true
        state.problem = nil
        let state = self.state, keyStore = self.keyStore
        generation = Task { [weak self] in
            let result = await KeyGeneration.run(kind: state.type, bits: state.rsaBits, name: state.name, comment: state.comment, keyStore: keyStore)
            state.generating = false
            switch result {
            case .success(let key):
                // 写完钥匙串的那一刻才取消：撤掉，别插进列表。
                guard !Task.isCancelled, let self else {
                    keyStore.delete(keyID: key.id)
                    return
                }
                onCreate(key)
            case .failure(.cancelled):
                return
            case .failure(.failed(let message)):
                state.problem = message
            }
        }
    }
}
