import AppKit
import UDesignKit

/// Provider 编辑表单。
/// - name / kind / baseURL 字段绑到 SwiftData @Model（自动持久）。
/// - 模型不在这里选：Agent 输入区的模型下拉把所有 provider 的 `/v1/models` 列表合在一起，
///   在那里直接切换（`AgentModelDirectory`）。这里的「测试连接」就是拉一次模型列表。
/// - kind 切换若 baseURL 当前等于另一 kind 的预置，自动替为本 kind 的预置；
///   用户已自定义的 baseURL 不动。
/// - apiKey 不在 SwiftData：草稿、保存与测试连接的状态在共享的 `ProviderDraftModel`
///   （iOS 编辑页同一份），「保存 Key」写钥匙串。
final class ProviderEditPage: SettingsSectionView {
    private let provider: AIProvider
    private let draft: ProviderDraftModel

    init(provider: AIProvider) {
        self.provider = provider
        draft = ProviderDraftModel(provider: provider)
        super.init()
        let title = UDLabel(style: .page), summary = UDLabel(style: .note, color: UDNSColor.text3)
        observe {
            title.text = provider.name.isEmpty ? String(localized: "未命名") : provider.name
            summary.text = ProviderManagement.summary(provider)
        }
        let header = UDDialogStack.group([title, summary], spacing: 4)
        fill(with: UDSettingsPageView(sections: [header, basicGroup(), keyGroup(), diagnosticsGroup()]))
    }

    /// 必填；远程端点须 HTTPS，loopback 开发服务可用 HTTP。
    private var baseURLError: String? { ProviderManagement.baseURLError(provider.baseURL, kind: provider.kind) }

    private func basicGroup() -> NSView {
        let provider = self.provider
        let hint = String(localized: "只填域名和端口，不含 /v1 等路径。")
        let nameTitle = String(localized: "名称", comment: "模型服务的名称")
        let name = field(placeholder: nameTitle, label: nameTitle, minWidth: 140, maxWidth: 240)
        name.onChange = { provider.name = $0 }
        observe { [weak name] in
            name?.text = provider.name
            name?.errorMessage = ProviderManagement.nameError(provider.name)
        }
        let url = field(placeholder: String(localized: "如 https://api.openai.com"), label: "Base URL", minWidth: 160, maxWidth: 360)
        url.toolTip = hint
        url.onChange = { provider.baseURL = $0 }
        observe { [weak self, weak url] in
            url?.text = provider.baseURL
            url?.errorMessage = self?.baseURLError
        }
        let kind = UDSegmentedView(selection: provider.kindSelection, options: ProviderKind.allCases.map { ($0, $0.displayName) }) {
            provider.kindSelection = $0
        }
        observe { [weak kind] in kind?.selection = provider.kindSelection }
        return UDSettingsGroupView(title: String(localized: "基本", comment: "设置分组：基本信息"), rows: [
            UDSettingsRowView(nameTitle, trailing: name),
            UDSettingsRowView(String(localized: "类型", comment: "模型服务的类型"), trailing: kind),
            UDSettingsRowView("Base URL", trailing: url),
        ], footer: hint)
    }

    private func keyGroup() -> NSView {
        let draft = self.draft
        let key = field(placeholder: String(localized: "粘贴新 Key"), label: "API Key", minWidth: 140, maxWidth: 280, isSecure: true)
        key.onChange = { draft.keyDraft = $0 }
        let save = UDButtonView(String(localized: "保存", comment: "保存按钮")) { draft.saveKey() }
        let note = SlotView(), problem = SlotView()
        let group = UDSettingsGroupView(title: "API Key", rows: [
            UDSettingsRowView("API Key", trailing: UDDialogStack.row([key, save], spacing: 8)), note, problem,
        ])
        observe { [weak key, weak save, weak group] in
            key?.text = draft.keyDraft
            save?.isEnabled = draft.canSaveKey
            group?.footer = draft.hasKey ? String(localized: "已保存 API Key。保存新 Key 会替换它。") : String(localized: "尚未设置 API Key。")
        }
        observe {
            note.show(draft.keySaved ? UDSettingsNoteView(tone: .success, text: String(localized: "已保存到钥匙串")) : nil)
            problem.show(draft.keySaveError.map { UDSettingsNoteView(tone: .danger, text: $0) })
        }
        return group
    }

    private func diagnosticsGroup() -> NSView {
        let draft = self.draft
        let result = SlotView()
        observe {
            if draft.testInFlight {
                result.show(UDIndeterminateBarView().pinned(width: 72))
            } else {
                result.show(draft.testResult.map {
                    UDSettingsStatusView(symbol: $0.ok ? "checkmark.circle.fill" : "xmark.octagon.fill", tone: $0.ok ? .success : .danger,
                                         text: $0.message)
                })
            }
        }
        let test = UDButtonView(String(localized: "测试连接"), style: .secondary) { Task { await draft.testConnection() } }
        observe { [weak self, weak test] in test?.isEnabled = !draft.testInFlight && self?.baseURLError == nil }
        return UDSettingsGroupView(title: String(localized: "诊断", comment: "设置分区"), rows: [
            UDSettingsRowView(String(localized: "测试连接"), trailing: UDDialogStack.row([result, test], spacing: 10)),
        ], footer: String(localized: "模型在 Agent 输入区的模型菜单中切换。"))
    }

    /// 宽度在范围内随窗口伸缩：标签先占满自己的一行，窄的时候缩的是输入框。
    private func field(placeholder: String, label: String, minWidth: CGFloat, maxWidth: CGFloat, isSecure: Bool = false) -> UDTextFieldView {
        let field = UDTextFieldView(placeholder: placeholder, isSecure: isSecure, revealable: isSecure)
        field.setAccessibilityLabel(label)
        let wide = field.widthAnchor.constraint(equalToConstant: maxWidth)
        wide.priority = .init(240)   // 低于行标题的抗压缩
        NSLayoutConstraint.activate([field.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
                                     field.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth), wide])
        return field
    }
}
