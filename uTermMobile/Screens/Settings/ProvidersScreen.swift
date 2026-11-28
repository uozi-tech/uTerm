import SwiftUI
import SwiftData

/// 设置 › 模型服务：AI provider 列表（对齐 macOS 设置的「模型服务」页）。
/// 左滑删除、编辑模式拖动排序（排序即 Agent 输入区模型菜单的分组顺序）、点行进编辑页。
/// 增删排序与校验走共享的 `ProviderManagement`，两端同一份逻辑。
///
/// 从 Agent 输入区「管理模型服务…」以 sheet 打开时传 `showsDone: true`，自带一层导航栈。
/// 模型服务列表往下推的页。这一页既挂在设置的栈里、也自带一层栈（sheet），所以目的地登记在本页上。
enum ProvidersRoute: Hashable {
    case edit(AIProvider)
}

struct ProvidersScreen: View {
    var showsDone = false

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: [SortDescriptor(\AIProvider.sortOrder)]) private var providers: [AIProvider]
    @State private var adding = false
    /// 删不掉（钥匙串锁着、存不进去）时的说明；行和 API Key 都还在。
    @State private var deleteError: String?

    var body: some View {
        if showsDone {
            NavigationStack { content }
        } else {
            content
        }
    }

    private var content: some View {
        Group {
            if providers.isEmpty {
                MEmptyState(icon: "spark", title: String(localized: "还没有模型服务"),
                            message: String(localized: "添加 Anthropic 或 OpenAI 兼容服务，Agent 就能协助你操作主机。"),
                            actionTitle: String(localized: "添加模型服务"), action: { adding = true })
            } else {
                list
            }
        }
        .background(M.canvas)
        .navigationTitle("模型服务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
            }
            if !providers.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { adding = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("添加模型服务")
            }
        }
        .sheet(isPresented: $adding) { NewProviderSheet().mSheetContentMargins(.form) }
        .alert("无法删除模型服务", item: $deleteError) { _ in
            Button("好", role: .cancel) {}
        } message: { message in
            Text(verbatim: message)
        }
        .onAppear { AgentModelDirectory.refresh(providers) }
        // 挂在 List 外面：懒加载容器里的 navigationDestination 只在那一行建出来时才登记。
        .navigationDestination(for: ProvidersRoute.self) { route in
            switch route {
            case .edit(let provider): ProviderEditScreen(provider: provider)
            }
        }
    }

    private func remove(_ provider: AIProvider) {
        do {
            try ProviderManagement.delete(provider, in: context)
        } catch {
            deleteError = error.localizedDescription
        }
    }

    private var list: some View {
        List {
            Section {
                ForEach(providers) { provider in
                    NavigationLink(value: ProvidersRoute.edit(provider)) {
                        ProviderListRow(provider: provider)
                    }
                    .listRowBackground(M.card)
                    // 左滑按钮只放图标；系统 .onDelete 的左滑带「删除」文字，它只留给编辑模式的减号。
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            remove(provider)
                        } label: { Image(systemName: "trash") }
                            .accessibilityLabel("删除")
                    }
                }
                .onDelete { offsets in
                    for provider in offsets.map({ providers[$0] }) { remove(provider) }
                }
                .onMove { source, destination in
                    ProviderManagement.move(providers, fromOffsets: source, toOffset: destination, in: context)
                }
            } footer: {
                Text("顺序即 Agent 模型菜单里的分组顺序。具体用哪个模型，在 Agent 输入区的模型菜单里切换——那里列出所有服务的全部可用模型。")
            }
        }
        .scrollContentBackground(.hidden)
    }
}

/// 列表行：首字母头像 + 名称 + 类型 · 地址 + 缺 Key 时的警示。不显示模型（见 `ProviderManagement.summary`）。
private struct ProviderListRow: View {
    let provider: AIProvider
    @Environment(\.mAccent) private var accent

    var body: some View {
        let hasKey = ProviderManagement.hasKey(provider)
        HStack(spacing: 12) {
            Text(provider.name.prefix(1).uppercased())
                .font(M.mono(14, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 32, height: 32)
                .background { RoundedRectangle(cornerRadius: MRadius.sm).fill(accent.opacity(0.14)) }
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.name.isEmpty ? provider.kind.displayName : provider.name)
                    .font(M.sans(15, weight: .medium)).foregroundStyle(M.text).lineLimit(1)
                Text(ProviderManagement.summary(provider))
                    .font(M.sans(13)).foregroundStyle(M.text3).lineLimit(1)
            }
            Spacer(minLength: 8)
            if !hasKey {
                Label("缺少 API Key", systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(M.warning)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(hasKey ? "" : "尚未设置 API Key")
    }
}

// MARK: - 编辑

/// 编辑一条已存在的 provider：名称 / 类型 / Base URL 直接写进 `@Model`（自动持久，经
/// CloudKit 同步到 Mac），API Key 单独「保存」进钥匙串（经 iCloud 钥匙串同步，见 `AgentKeychain`）。
/// Key 草稿、保存与测试连接的状态在共享的 `ProviderDraftModel`（mac 编辑页同一份）。
struct ProviderEditScreen: View {
    @Bindable var provider: AIProvider

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ProviderDraftModel
    @State private var confirmingDelete = false
    /// 点了删除：先退出这一页，等页面真的不在了（`onDisappear`）再删。先删再 dismiss 的话，退场动画期间
    /// body 还会读已删除的模型（标题、提示里的名字），SwiftData 会直接崩（同 `HostsScreen` 里记的那次）。
    @State private var deleteOnDisappear = false

    init(provider: AIProvider) {
        self.provider = provider
        _draft = State(initialValue: ProviderDraftModel(provider: provider))
    }

    var body: some View {
        Form {
            ProviderBasicsSection(name: $provider.name, kind: $provider.kindSelection, baseURL: $provider.baseURL)

            Section {
                ProviderKeyField(text: $draft.keyDraft, placeholder: draft.hasKey ? String(localized: "粘贴新的 API Key 以替换") : "sk-…")
                Button("保存 API Key") { draft.saveKey(errorDescription: { $0.localizedDescription }) }
                    .disabled(!draft.canSaveKey)
            } header: {
                Text("API Key")
            } footer: {
                if draft.keySaved {
                    Label("已保存", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(M.success)
                } else if let error = draft.keySaveError {
                    Label(error, systemImage: "xmark.octagon.fill")
                        .foregroundStyle(M.danger)
                } else {
                    Text(draft.hasKey ? "已设置 API Key。保存在钥匙串，经 iCloud 钥匙串端到端加密同步。"
                                      : "尚未设置 API Key。保存在钥匙串，请求时只发送给该服务。")
                        .foregroundStyle(draft.hasKey ? M.text3 : M.warning)
                }
            }
            .listRowBackground(M.card)

            ProviderDiagnosticsSection(
                draft: draft,
                canTest: ProviderManagement.baseURLError(provider.baseURL, kind: provider.kind) == nil)

            Section {
                Button("删除模型服务", role: .destructive) { confirmingDelete = true }
            }
            .listRowBackground(M.card)
        }
        .scrollContentBackground(.hidden)
        .background(M.canvas)
        .navigationTitle(provider.name.isEmpty ? String(localized: "模型服务") : provider.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { draft.refreshHasKey() }
        .alert("删除「\(provider.name)」？", isPresented: $confirmingDelete) {
            Button("删除", role: .destructive) {
                deleteOnDisappear = true
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("钥匙串里的 API Key 一并删除，经 iCloud 同步的设备上也会删除。")
        }
        .onDisappear {
            guard deleteOnDisappear else { return }
            deleteOnDisappear = false
            // 页面已经退出去了，没有地方提示：记一条日志，行和 Key 还在，回到列表能再删一次。
            do {
                try ProviderManagement.delete(provider, in: context)
            } catch {
                AppLogger.error("删除模型服务失败：\(error)", category: "agent")
            }
        }
    }

}

// MARK: - 新建

/// 新建 provider：先在草稿里填好，保存时才落库 + 写钥匙串（取消不留空壳）。
/// 不在这里选模型——与 macOS 一致，模型在 Agent 输入区的模型菜单里选。
struct NewProviderSheet: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    /// 新建成功后回调（Agent 面板借此切到新服务）。
    var onCreated: (AIProvider) -> Void = { _ in }

    @State private var name = ""
    @State private var kind: ProviderKind = .anthropic
    @State private var baseURL = ProviderPreset.anthropicBaseURL
    /// 草稿阶段的 Key 与测试连接；`provider` 是不进库的临时对象，测试前换成最新草稿。
    @State private var draft = ProviderDraftModel(
        provider: AIProvider(name: "", kind: .anthropic, baseURL: ProviderPreset.anthropicBaseURL, model: ""))
    /// 保存时 Key 写不进钥匙串：报在 API Key 那一栏，面板不关（关了就是一条没有 Key 的服务、用户还以为存好了）。
    @State private var keySaveError: String?

    private var valid: Bool {
        ProviderManagement.nameError(name) == nil
            && ProviderManagement.baseURLError(baseURL, kind: kind) == nil
            && draft.canSaveKey
    }

    var body: some View {
        NavigationStack {
            Form {
                ProviderBasicsSection(name: $name, kind: $kind, baseURL: $baseURL,
                                      reportsEmptyName: false)
                Section {
                    ProviderKeyField(text: $draft.keyDraft, placeholder: "sk-…")
                } header: {
                    Text("API Key")
                } footer: {
                    if let keySaveError {
                        Label(keySaveError, systemImage: "xmark.octagon.fill")
                            .foregroundStyle(M.danger)
                    } else {
                        Text("保存在钥匙串（经 iCloud 钥匙串端到端加密同步），请求时仅发送给该服务。")
                    }
                }
                .listRowBackground(M.card)
                ProviderDiagnosticsSection(
                    draft: draft,
                    canTest: ProviderManagement.baseURLError(baseURL, kind: kind) == nil,
                    prepare: syncDraftProvider)
            }
            .scrollContentBackground(.hidden)
            .background(M.canvas)
            .onChange(of: draft.keyDraft) { keySaveError = nil }
            // Base URL 还是上一种的预置值就换成新类型的预置；`kind` 只有类型选择器会写。
            .onChange(of: kind) { old, new in
                baseURL = ProviderManagement.baseURL(baseURL, switchingFrom: old, to: new)
            }
            .navigationTitle("添加模型服务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save).disabled(!valid).fontWeight(.semibold)
                }
            }
        }
    }

    /// 试连前把表单草稿装进临时对象：它不进库，只为喂给共享的 `testConnection`。
    private func syncDraftProvider() {
        draft.provider = AIProvider(name: name, kind: kind, baseURL: baseURL, model: "")
    }

    private func save() {
        let provider = ProviderManagement.add(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                              kind: kind,
                                              baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                                              in: context)
        do {
            try ProviderManagement.saveKey(draft.keyDraft, for: provider)
        } catch {
            // 撤掉刚建的那条：不然留下一条没有 Key 的服务，再点保存又多建一条。
            // 撤不掉也只能这样：钥匙串的错误已经显示在 API Key 一栏。
            try? ProviderManagement.delete(provider, in: context)
            keySaveError = String(localized: "保存到钥匙串失败：\(error.localizedDescription)")
            return
        }
        keySaveError = nil
        onCreated(provider)
        dismiss()
    }
}

// MARK: - 表单片段

/// 名称 / 类型 / Base URL 三行（新建与编辑共用）。
private struct ProviderBasicsSection: View {
    @Binding var name: String
    @Binding var kind: ProviderKind
    @Binding var baseURL: String
    /// 新建表单一打开名称就是空的：那时不报「名称不能为空」（保存钮已经灰着），编辑页才报。
    var reportsEmptyName = true

    var body: some View {
        Section {
            LabeledContent("名称") {
                TextField("如 Claude / DeepSeek", text: $name)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.words)
            }
            Picker("类型", selection: $kind) {
                ForEach(ProviderKind.allCases) { Text($0.displayName).tag($0) }
            }
            LabeledContent("Base URL") {
                TextField(ProviderPreset.defaultBaseURL(for: kind), text: $baseURL)
                    .multilineTextAlignment(.trailing)
                    .font(M.mono(14))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        } header: {
            Text("基本")
        } footer: {
            if let error = (reportsEmptyName ? ProviderManagement.nameError(name) : nil)
                ?? ProviderManagement.baseURLError(baseURL, kind: kind) {
                Text(error).foregroundStyle(M.danger)
            } else {
                // verbatim：字面量会按 Markdown 解析，网址被渲染成可点的链接。
                Text(verbatim: "Base URL 不含路径段。OpenAI 兼容端点按同样规则填，如 https://api.deepseek.com。")
            }
        }
        .listRowBackground(M.card)
    }
}

/// 掩码 Key 输入 + 看原文的眼睛钮。
private struct ProviderKeyField: View {
    @Binding var text: String
    let placeholder: String
    @State private var revealed = false

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if revealed {
                    TextField(placeholder, text: $text)
                } else {
                    SecureField(placeholder, text: $text)
                }
            }
            .font(M.mono(14))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            MRevealButton(revealed: revealed) { revealed.toggle() }
        }
    }
}

/// 测试连接：拉一次 `/v1/models`（`ProviderDraftModel.testConnection`）。
private struct ProviderDiagnosticsSection: View {
    let draft: ProviderDraftModel
    let canTest: Bool
    /// 测试前的准备（新建表单借此把草稿装进临时对象）。
    var prepare: () -> Void = {}

    var body: some View {
        Section {
            Button {
                prepare()
                Task { await draft.testConnection() }
            } label: {
                HStack {
                    Text("测试连接")
                    Spacer()
                    if draft.testInFlight { ProgressView() }
                }
            }
            .disabled(draft.testInFlight || !canTest)
            if let result = draft.testResult {
                Label(result.message, systemImage: result.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(M.sans(13))
                    .foregroundStyle(result.ok ? M.success : M.danger)
            }
        } header: {
            Text("诊断")
        } footer: {
            Text("模型不在这里选：Agent 输入区的模型菜单会列出所有服务的全部可用模型（取自各自的 /v1/models）。")
        }
        .listRowBackground(M.card)
    }
}
