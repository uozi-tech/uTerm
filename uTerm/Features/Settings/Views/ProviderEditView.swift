import UDesignKit
import SwiftUI

/// Provider 编辑表单。
/// - name / kind / baseURL 字段绑到 SwiftData @Model（自动持久）。
/// - 模型不在这里选：Agent 输入区的模型下拉把所有 provider 的 `/v1/models` 列表合在一起，
///   在那里直接切换（`AgentModelDirectory`）。这里的「测试连接」就是拉一次模型列表。
/// - kind 切换若 baseURL 当前等于另一 kind 的预置，自动替为本 kind 的预置；
///   用户已自定义的 baseURL 不动。
/// - apiKey 不在 SwiftData：草稿、保存与测试连接的状态在共享的 `ProviderDraftModel`
///   （iOS 编辑页同一份），「保存 Key」写钥匙串。
struct ProviderEditView: View {
    @Bindable var provider: AIProvider
    @State private var draft: ProviderDraftModel?

    /// 显式 String 而非字面量 —— `help(_:)` 有 LocalizedStringKey / StringProtocol
    /// 两个 overload，字面量 prefer LocalizedStringKey，会把 `https://...` 当
    /// markdown URL 解析成 attributed string 触发 runtime warning：
    /// "Only unstyled text can be used with help(_:)"
    /// 已知 String 类型走 StringProtocol overload 跳过 markdown 解析。
    private let baseURLHelpText: String =
        String(localized: "只填到域名（和端口），不含 /v1 等路径。OpenAI 兼容端点同理，如 https://api.deepseek.com、http://localhost:11434。")

    /// Base URL 必填；远程端点须 HTTPS，loopback 开发服务可用 HTTP。
    private var baseURLError: String? {
        ProviderManagement.baseURLError(provider.baseURL, kind: provider.kind)
    }

    /// 名称必填；空时返回错误文案。
    private var nameError: String? {
        ProviderManagement.nameError(provider.name)
    }

    var body: some View {
        SettingsScroll {
            SettingsPageHeader(title: provider.name.isEmpty ? String(localized: "未命名") : provider.name,
                               subtitle: ProviderManagement.summary(provider))

            SettingsGroup(title: String(localized: "基本", comment: "设置分组：基本信息"), footer: baseURLHelpText) {
                SettingsRow(label: String(localized: "名称", comment: "模型服务的名称")) {
                    UDTextField(placeholder: String(localized: "名称", comment: "模型服务的名称"),
                                text: $provider.name,
                                errorMessage: nameError)
                        .frame(minWidth: 140, maxWidth: 240)
                        .accessibilityLabel("名称")
                        .accessibilityValue(nameError ?? provider.name)
                }
                SettingsRow(label: String(localized: "类型", comment: "模型服务的类型")) {
                    UDSegmented(
                        selection: kindBinding,
                        options: ProviderKind.allCases.map { (value: $0, label: $0.displayName) }
                    )
                }
                SettingsRow(label: "Base URL") {
                    UDTextField(placeholder: String(localized: "如 https://api.openai.com"),
                                text: $provider.baseURL,
                                errorMessage: baseURLError)
                        .frame(minWidth: 160, maxWidth: 360)
                        .help(baseURLHelpText)
                        .accessibilityLabel("Base URL")
                        .accessibilityValue(baseURLError ?? provider.baseURL)
                }
            }

            // 草稿（读钥匙串）在 `.task(id:)` 里建，不在 init：父视图每输入一个字就会重建本视图一次。
            if let draft {
                ProviderKeySections(draft: draft, baseURLError: baseURLError)
            }
        }
        .id(provider.id)              // 切换选中行时重建本视图，清空 keyDraft 等本地状态。
        .task(id: provider.id) {
            if let draft { draft.reset(to: provider) } else { draft = ProviderDraftModel(provider: provider) }
        }
    }

    /// kind 改时若 baseURL 是另一 kind 的预置，自动同步过来；用户已自定义的 baseURL 不动。
    private var kindBinding: Binding<ProviderKind> {
        Binding(
            get: { provider.kind },
            set: { ProviderManagement.setKind($0, on: provider) })
    }
}

/// API Key 与诊断两组：草稿建好之后才出现（见 `ProviderEditView.draft`）。
private struct ProviderKeySections: View {
    @Bindable var draft: ProviderDraftModel
    let baseURLError: String?

    var body: some View {
        SettingsGroup(title: "API Key", footer: keyFootnote) {
            SettingsRow(label: "API Key") {
                HStack(spacing: 8) {
                    UDTextField(
                        placeholder: String(localized: "粘贴新 Key"),
                        text: $draft.keyDraft,
                        isSecure: true,
                        revealable: true
                    )
                    .frame(minWidth: 140, maxWidth: 280)
                    .accessibilityLabel("API Key")
                    .accessibilityValue(draft.canSaveKey ? String(localized: "已输入新 Key") : String(localized: "未输入", comment: "API Key 输入框：还没输入新 Key"))
                    UDButton(title: String(localized: "保存", comment: "保存按钮"), style: .primary) { draft.saveKey() }
                        .disabled(!draft.canSaveKey)
                }
            }
            if draft.keySaved {
                SettingsInlineNote(tone: .success, text: String(localized: "已保存到钥匙串"))
            }
            if let err = draft.keySaveError {
                SettingsInlineNote(tone: .danger, text: err)
            }
        }

        SettingsGroup(title: String(localized: "诊断", comment: "设置分区"),
                      footer: String(localized: "在 Agent 输入区的模型菜单里切换模型 —— 那里列出所有服务的全部可用模型（取自各自的 /v1/models）。")) {
            SettingsRow(label: String(localized: "测试连接"), hint: String(localized: "用上面的 Base URL 与 API Key 请求一次模型列表")) {
                HStack(spacing: 10) {
                    if draft.testInFlight {
                        UDIndeterminateBar()
                            .frame(width: 72)
                    } else if let r = draft.testResult {
                        SettingsStatusLabel(symbol: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill",
                                            tone: r.ok ? .success : .danger, text: r.message)
                            .frame(maxWidth: 220, alignment: .trailing)
                    }
                    UDButton(title: String(localized: "测试连接"), style: .secondary) {
                        Task { await draft.testConnection() }
                    }
                    .disabled(draft.testInFlight || baseURLError != nil)
                }
            }
        }
    }

    private var keyFootnote: String {
        draft.hasKey
            ? String(localized: "钥匙串里已有 API Key。粘贴新 Key 并保存会替换它。")
            : String(localized: "尚未设置 API Key。粘贴后点「保存」写入钥匙串。")
    }
}
