import AppKit
import UDesignKit

/// 导入密钥面板（与 `KeyGeneratorPage` 同处右详情区）。私钥正文可以直接粘贴，
/// 也可以「从文件读取…」或把文件拖进编辑框——三条路最后都落到同一个编辑框里，
/// 用户导入前能看到、能改。加密私钥会露出口令框。
///
/// 解析、查重、写钥匙串都在两端共用的 `KeyImport` 里，成功后经 `onCreate` 交回
/// 未插入的 `SSHKey` 由窗口落库。
final class KeyImportPage: SettingsSectionView {
    @MainActor @Observable
    fileprivate final class State {
        var name = ""
        var keyText = ""
        var passphrase = ""
        /// 解析器明确要求口令时置位（`looksEncrypted` 判不出的格式兜底）。
        var passphraseRequested = false
        var importing = false
        var problem: String?

        var normalizedText: String { KeyPasteText.normalize(keyText) }

        /// 换了正文：上一次的报错和口令要求作废。
        func setKeyText(_ text: String) {
            guard text != keyText else { return }
            keyText = text
            problem = nil
            passphraseRequested = false
        }
    }

    private let state = State()
    private let existingKeys: () -> [SSHKey]
    private let onCreate: (SSHKey) -> Void
    /// 解析中的任务：点「取消」、面板被换掉时取消它（同 iOS 的 `KeyImportSheet`）。
    nonisolated(unsafe) private var task: Task<Void, Never>?

    /// - Parameter existingKeys: 已有密钥，用来拦重复导入（按指纹）。
    init(existingKeys: @escaping () -> [SSHKey], onCancel: @escaping () -> Void, onCreate: @escaping (SSHKey) -> Void) {
        self.existingKeys = existingKeys
        self.onCreate = onCreate
        super.init()
        let state = self.state
        let name = UDTextFieldView(placeholder: String(localized: "例如：prod-deploy")) { state.name = $0 }
        let editor = UDTextAreaView(placeholder: String(localized: "-----BEGIN OPENSSH PRIVATE KEY-----\n在此粘贴私钥内容…\n-----END OPENSSH PRIVATE KEY-----"),
                                    monospaced: true, minHeight: 200, maxHeight: 300) { state.setKeyText($0) }
        editor.setAccessibilityLabel(String(localized: "私钥内容"))
        let drop = FileDropView(editor)
        drop.onDrop = { [weak self] urls in if let url = urls.first { self?.load(url) } }
        let passphrase = UDTextFieldView(placeholder: String(localized: "私钥口令（不是主机登录密码）"), isSecure: true, revealable: true) { state.passphrase = $0 }
        let passphraseRow = FormParts.field(String(localized: "口令", comment: "私钥口令"), hint: String(localized: "此私钥已加密"), passphrase)
        let paste = UDButtonView(String(localized: "粘贴"), style: .ghost, systemImage: "doc.on.clipboard", height: 26) {
            if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                state.setKeyText(text)
            } else {
                state.problem = String(localized: "剪贴板里没有文本")
            }
        }
        let choose = UDButtonView(String(localized: "从文件读取…"), style: .ghost, systemImage: "folder", height: 26) { [weak self] in self?.chooseFile() }
        let formats = UDLabel(String(localized: "支持 OpenSSH / PEM / PKCS#8，也可把文件拖进上面的框"), style: .label, color: UDNSColor.text3, yieldsWidth: true)
        let problem = FormParts.problem()
        let cancel = UDButtonView(String(localized: "取消"), style: .secondary) { [weak self] in
            self?.task?.cancel()
            onCancel()
        }
        let run = UDButtonView("") { [weak self] in self?.runImport() }

        fill(with: FormParts.page([
            FormParts.header(String(localized: "导入密钥"),
                             String(localized: "粘贴私钥内容，或从文件读取。私钥保存在钥匙串，开启 iCloud 钥匙串后会同步到你的其他设备。")),
            FormParts.section(String(localized: "基础", comment: "表单分组：基础信息"), [
                FormParts.field(String(localized: "名称"), hint: String(localized: "留空则用文件名或 imported-key"), name),
            ]),
            FormParts.section(String(localized: "私钥"), [drop, UDDialogStack.row([formats, paste, choose], spacing: 6), passphraseRow]),
            problem,
            UDDialogStack.row([UDDialogStack.spacer(), cancel, run], spacing: 10),
        ]))
        observe {
            name.text = state.name
            editor.text = state.keyText
            let text = state.normalizedText
            passphraseRow.isHidden = !(state.passphraseRequested || KeyPasteText.looksEncrypted(text))
            FormParts.show(state.problem, in: problem)
            run.title = state.importing ? String(localized: "导入中…") : String(localized: "导入密钥")
            run.isLoading = state.importing
            run.isEnabled = !text.isEmpty && !state.importing
        }
    }

    deinit { task?.cancel() }

    // MARK: - 来源

    private func chooseFile() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = String(localized: "选择 SSH 私钥文件")
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url { self?.load(url) }
        }
    }

    private func load(_ url: URL) {
        do {
            state.setKeyText(try String(contentsOf: url, encoding: .utf8))
            if state.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                state.name = url.deletingPathExtension().lastPathComponent
            }
        } catch {
            state.problem = KeyImport.fileReadMessage(fileName: url.lastPathComponent, error: error)
        }
    }

    // MARK: - 导入

    private func runImport() {
        let state = self.state, text = state.normalizedText
        guard !text.isEmpty else { return }
        state.importing = true
        state.problem = nil
        let existing = existingKeys()
        task = Task { [weak self] in
            let result = await KeyImport.run(normalizedText: text, name: state.name, passphrase: state.passphrase, existingKeys: existing)
            state.importing = false
            switch result {
            case .success(let key):
                // 解析期间点了取消：钥匙串已写入，撤掉，免得留下没有记录的孤儿私钥（同 iOS）。
                guard !Task.isCancelled, let self else {
                    KeyStore().delete(keyID: key.id)
                    return
                }
                onCreate(key)
            case .failure(let failure):
                if case .needsPassphrase = failure { state.passphraseRequested = true }
                state.problem = failure.message
            }
        }
    }
}
