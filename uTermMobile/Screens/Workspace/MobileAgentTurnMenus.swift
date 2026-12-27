import SwiftUI
import UDesignKit

/// 输入框工具栏里的模型、审批方式：Code 会话和 bot 用同一套（Mac 上是 `AgentTurnMenus`）。放不下时先截短。
struct MobileAgentTurnMenus: View {
    let tab: ClaudeHistoryTab
    let tool: AgentHistoryTool
    @Binding var options: AgentdTurnOptions
    /// 派出的任务沿用派活时定的，只能换模型。
    var isTask = false
    var offersPlan = true
    /// 正在跑一轮：菜单里说明从下一条起生效。
    var isBusy = false
    /// 从旧控制台迁来、和原来不一样时，原来的那种。
    var originalApproval: AgentdApprovalMode? = nil
    /// 用户点了一种审批方式，点现在这一种也算。
    var onApproval: (AgentdApprovalMode) -> Void = { _ in }

    private var models: [AgentdModel] { tab.chatHost?.host.models[tool] ?? [] }
    private var takesTurnOptions: Bool { tab.chatHost?.host.takesTurnOptions == true }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            menus(width: 150)
            menus(width: 116)
            menus(width: 92)
        }
        .task(id: tool) { await tab.chatHost?.host.loadModels(for: tool) }
    }

    private func menus(width: CGFloat) -> some View {
        HStack(spacing: 2) {
            modelMenu(width: width)
            if !isTask { approvalMenu(width: width) }
        }
        .fixedSize()
    }

    private func modelMenu(width: CGFloat) -> some View {
        let name = AgentSessionText.model(options, among: models)
        let efforts = isTask || !takesTurnOptions ? [] : models.efforts(of: options.model)
        return MMenu {
            Picker(selection: Binding { options.model } set: { options.choose($0, from: models) }) {
                Text("默认模型", comment: "模型选择器：用编码工具自己的设置").tag(String?.none)
                ForEach(models) { Text(verbatim: $0.name).tag(String?.some($0.id)) }
            } label: { Text("模型") }
            .pickerStyle(.inline)
            // 能选哪几档由模型定。
            if !efforts.isEmpty {
                Picker(selection: $options.effort) {
                    Text(AgentSessionText.defaultEffort).tag(String?.none)
                    ForEach(efforts, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
                } label: { Text("推理强度", comment: "Code 会话：模型想多久") }
                .pickerStyle(.menu)
            }
        } label: { label(name, color: M.text2, width: width) }
            .accessibilityLabel(Text("模型"))
            .accessibilityValue(Text(verbatim: name))
    }

    private func approvalMenu(width: CGFloat) -> some View {
        let name = options.isPlanning ? AgentSessionText.planMode : AgentSessionText.name(options.approvalMode)
        let color = options.isPlanning ? M.accentInk : options.approvalMode == .fullAccess ? M.warning : M.text2
        return MMenu {
            if let originalApproval {
                Section {
                    Button(AgentSessionText.restoreApproval(originalApproval)) { choose(originalApproval) }
                    Button(AgentSessionText.keepAsking) { choose(.ask) }
                } header: { Text(AgentSessionText.approvalChanged(originalApproval)) }
            }
            Section {
                Picker(selection: Binding { options.approvalMode } set: { choose($0) }) {
                    ForEach(tool.approvalModes, id: \.self) { Text(AgentSessionText.name($0)).tag($0) }
                } label: { Text("审批方式", comment: "Code 会话输入框：哪些操作要先问") }
                .pickerStyle(.inline)
            } header: { if isBusy { Text(AgentSessionText.fromNextTurn) } }
            if offersPlan, takesTurnOptions || options.isPlanning {
                Toggle(isOn: $options.isPlanning) {
                    Text(AgentSessionText.planMode)
                    Text(AgentSessionText.planModeHint)
                }
            }
        } label: { label(name, color: color, width: width, isMarked: originalApproval != nil) }
            .accessibilityLabel(Text("审批方式", comment: "Code 会话输入框：哪些操作要先问"))
            .accessibilityValue(Text(verbatim: [name, originalApproval.map(AgentSessionText.approvalChanged)].compactMap { $0 }.joined(separator: " ")))
    }

    private func choose(_ mode: AgentdApprovalMode) {
        options.approvalMode = mode
        onApproval(mode)
    }

    private func label(_ text: String, color: Color, width: CGFloat, isMarked: Bool = false) -> some View {
        HStack(spacing: 4) {
            if isMarked { Circle().fill(M.warning).frame(width: 7, height: 7) }
            Text(verbatim: text).font(M.sans(13.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .frame(maxWidth: width, minHeight: M.minTarget)
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Rectangle())
    }
}

/// bot 的那一份：选了交给 Mac，Mac 推回来之前先照选的显示。
struct MobileBotTurnMenus: View {
    let tab: ClaudeHistoryTab
    let chat: ConsoleRemoteChat
    let info: RemoteConsoleInfo
    @State private var chosen: AgentdTurnOptions?

    private var current: AgentdTurnOptions {
        AgentdTurnOptions(model: info.options?.model, effort: info.options?.effort,
                          approvalMode: info.options?.approvalMode.flatMap(AgentdApprovalMode.init(rawValue:)) ?? .ask)
    }

    var body: some View {
        if let tool = info.tool.flatMap(AgentHistoryTool.init(rawValue:)), info.options != nil {
            MobileAgentTurnMenus(tab: tab, tool: tool, options: Binding { chosen ?? current } set: { choose($0) },
                                 offersPlan: false, isBusy: info.working == true,
                                 originalApproval: info.originalApproval.flatMap(AgentdApprovalMode.init(rawValue:)),
                                 onApproval: { mode in send(.init(approvalMode: mode.rawValue)) })
                .onChange(of: info.options) { _, _ in chosen = nil }
        }
    }

    /// 审批方式由 `onApproval` 交：点现在这一种也要交（= 保持）。
    private func choose(_ options: AgentdTurnOptions) {
        let last = chosen ?? current
        chosen = options
        if options.model != last.model || options.effort != last.effort { send(.init(model: options.model, effort: options.effort)) }
    }

    private func send(_ options: RemoteConsoleInfo.Options) {
        Task { if await !chat.configure(options) { chosen = nil } }
    }
}
