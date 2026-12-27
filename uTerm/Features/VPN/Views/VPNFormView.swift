import AppKit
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

    @State private var model: VPNFormModel

    init(editing: VPNProfile?, onSaved: ((VPNProfile) -> Void)? = nil) {
        self.editing = editing
        self.onSaved = onSaved
        let model = VPNFormModel()
        model.load(from: editing)
        _model = State(initialValue: model)
    }

    var body: some View {
        AppKitHost {
            VPNFormPage(model: model, isNew: editing == nil, close: { dismiss() }) {
                if model.save(to: editing, context: modelContext, onSaved: onSaved) { dismiss() }
            }
        }
        .frame(width: 540)
        .frame(minHeight: 420, idealHeight: 680, maxHeight: 680)
        .background(UD.bg)
        .background { WorkspaceWindowAppearance() }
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
    }
}

private final class VPNFormPage: SettingsSectionView {
    private let model: VPNFormModel

    init(model: VPNFormModel, isNew: Bool, close: @escaping () -> Void, save: @escaping () -> Void) {
        self.model = model
        super.init()
        let form = ScrollColumn(UDDialogStack.group([kindSection(), serverSection(), loginSection(), trustSection()], spacing: 20),
                                insets: NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22))
        fill(with: UDDialogStack.group([
            FormParts.sheetTitle(isNew ? String(localized: "新建 VPN") : String(localized: "编辑 VPN"), onClose: close),
            FillView.hairline(), form, FillView.hairline(), footer(close, save),
        ], spacing: 0))
    }

    // MARK: - 各节

    private func kindSection() -> NSView {
        let cards = UDRadioCardsView(selection: model.draft.kind, options: VPNKind.allCases.map { ($0, $0.label, $0.detail) }) { [model] in
            model.draft.kind = $0
        }
        return FormParts.section(String(localized: "类型"), [cards])
    }

    private func serverSection() -> NSView {
        let identifier = text(\.remoteIdentifier, "vpn.example.com", monospaced: true)
        let certificateRow = FormParts.field(String(localized: "服务器标识"), hint: String(localized: "可选，默认核对服务器地址"), identifier)
        observe { [model] in certificateRow.isHidden = model.draft.kind == .ciscoIPSec }
        return FormParts.section(String(localized: "服务器"), [
            FormParts.field(String(localized: "名称", comment: "VPN 名称"), text(\.name, String(localized: "例如：公司 VPN"))),
            FormParts.field(String(localized: "服务器地址"), text(\.server, "vpn.example.com", monospaced: true)),
            certificateRow,
        ])
    }

    /// 各类型要填的不一样：全部建好，按类型显示。
    private func loginSection() -> NSView {
        let keychain = String(localized: "仅保存在系统钥匙串")
        func secret(_ title: String, _ hint: String) -> NSView { FormParts.field(title, hint: hint, text(\.sharedSecret, "••••••••", isSecure: true)) }
        func identifier(_ hint: String) -> NSView {
            FormParts.field(String(localized: "本机标识"), hint: hint, text(\.localIdentifier, "client@example.com", monospaced: true))
        }
        func username(_ hint: String?) -> NSView { FormParts.field(String(localized: "用户名"), hint: hint, text(\.username, "alice", monospaced: true)) }
        func password() -> NSView { FormParts.field(String(localized: "密码"), hint: keychain, text(\.password, "••••••••", isSecure: true)) }
        let ciscoPassword = password()
        let groups: [(VPNKind, NSView)] = [
            (.ikev2SharedSecret, UDDialogStack.group([secret(String(localized: "共享密钥"), keychain), identifier(String(localized: "可选"))], spacing: 12)),
            (.ikev2Password, UDDialogStack.group([
                username(nil), password(),
                secret(String(localized: "共享密钥"), String(localized: "可选，服务器用共享密钥证明自己时填（如 FortiGate）")),
                identifier(String(localized: "可选，默认用用户名")),
            ], spacing: 12)),
            (.ikev2Certificate, UDDialogStack.group([
                clientCertificate(),
                FormParts.field(String(localized: "证书密码"), hint: keychain, text(\.certificatePassword, "••••••••", isSecure: true)),
                identifier(String(localized: "可选，默认用证书的主题")),
            ], spacing: 12)),
            (.ciscoIPSec, UDDialogStack.group([
                FormParts.field(String(localized: "组名"), hint: String(localized: "可选，留空走 Main Mode"), text(\.localIdentifier, "vpn-group", monospaced: true)),
                secret(String(localized: "组密码"), keychain),
                username(String(localized: "可选，服务器要求 XAuth 时填")), ciscoPassword,
            ], spacing: 12)),
        ]
        observe { [model] in
            for (kind, group) in groups { group.isHidden = kind != model.draft.kind }
            ciscoPassword.isHidden = model.draft.trimmedUsername.isEmpty
        }
        return FormParts.section(String(localized: "登录"), groups.map(\.1))
    }

    private func clientCertificate() -> NSView {
        let slot = SlotView()
        observe { [model] in
            let imported = model.draft.certificate != nil
            slot.show(Self.certificateRow(title: imported ? String(localized: "已导入") : nil, placeholder: String(localized: "未导入"),
                                          importTitle: imported ? String(localized: "替换…") : String(localized: "导入…"),
                                          onImport: { model.importing = .client }))
        }
        return FormParts.field(String(localized: "客户端证书"), hint: String(localized: "带私钥的 .p12 文件"), slot)
    }

    private func trustSection() -> NSView {
        let slot = SlotView()
        observe { [model] in
            slot.show(Self.certificateRow(title: model.draft.trustedCertificate.flatMap(VPNCertificateSummary.subject(der:)),
                                          placeholder: String(localized: "使用系统信任的证书"), importTitle: String(localized: "导入…"),
                                          onImport: { model.importing = .authority },
                                          onRemove: model.draft.trustedCertificate == nil ? nil : { model.draft.trustedCertificate = nil }))
        }
        let trusted = UDLabel(style: .note, color: UDNSColor.text2, yieldsWidth: true)
        let pinned = UDDialogStack.row([UDSymbolView("checkmark.seal", size: 13, color: UDNSColor.success), trusted,
                                        UDButtonView(String(localized: "清除"), style: .secondary) { [model] in model.draft.pinnedFingerprints = [] }], spacing: 8)
        let section = FormParts.section(String(localized: "服务器证书"), [
            FormParts.field(String(localized: "根证书"), hint: String(localized: "可选，服务器证书不是公共机构签发的时导入"), slot), pinned,
        ])
        observe { [model] in
            section.isHidden = !model.draft.serverUsesCertificate
            pinned.isHidden = model.draft.pinnedFingerprints.isEmpty
            trusted.text = String(localized: "已信任 \(model.draft.pinnedFingerprints.count) 张服务器证书")
        }
        return section
    }

    // MARK: - 零件

    private func text(_ path: WritableKeyPath<VPNDraft, String>, _ placeholder: String, monospaced: Bool = false, isSecure: Bool = false) -> UDTextFieldView {
        let field = UDTextFieldView(placeholder: placeholder, monospaced: monospaced, isSecure: isSecure, revealable: isSecure) { [model] in
            model.draft[keyPath: path] = $0
        }
        observe { [weak field, model] in field?.text = model.draft[keyPath: path] }
        return field
    }

    private static func certificateRow(title: String?, placeholder: String, importTitle: String,
                                       onImport: @escaping () -> Void, onRemove: (() -> Void)? = nil) -> NSView {
        let empty = title == nil
        var views: [NSView] = [
            UDSymbolView(empty ? "doc.badge.plus" : "checkmark.seal.fill", size: 13, color: empty ? UDNSColor.text3 : UDNSColor.accentInk),
            UDLabel(title ?? placeholder, color: empty ? UDNSColor.text3 : UDNSColor.text, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true),
        ]
        if let onRemove { views.append(UDButtonView(String(localized: "移除"), style: .secondary, height: 26, onPress: onRemove)) }
        views.append(UDButtonView(importTitle, style: .secondary, height: 26, onPress: onImport))
        return BorderedBox(UDDialogStack.row(views, spacing: 8), insets: NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 6), radius: 7)
    }

    // MARK: - 页脚

    private func footer(_ close: @escaping () -> Void, _ save: @escaping () -> Void) -> NSView {
        let test = UDButtonView("", style: .secondary) { [model] in model.toggleTest() }
        test.toolTip = String(localized: "用已填写的设置建一次 VPN，看能不能连上，无需先保存")
        let cancel = UDButtonView(String(localized: "取消"), style: .secondary, trailingHint: "esc", onPress: close)
        cancel.keyEquivalent = "\u{1b}"
        let confirm = UDButtonView(String(localized: "保存"), trailingHint: "⌘↵", onPress: save)
        confirm.keyEquivalent = "\r"
        confirm.keyEquivalentModifierMask = .command
        let status = FormParts.TestStatus()
        observe { [model] in
            test.title = model.testInFlight ? String(localized: "取消测试") : String(localized: "测试连接")
            test.isEnabled = model.testInFlight || model.draft.isValid
            confirm.isEnabled = model.draft.isValid
            status.show(inFlight: model.testInFlight, result: model.testResult, idle: model.draft.missingField)
        }
        let bar = NSView()
        bar.fill(with: UDDialogStack.row([test, status, cancel, confirm], spacing: 10), insets: NSEdgeInsets(top: 12, left: 18, bottom: 12, right: 18))
        return bar
    }
}
