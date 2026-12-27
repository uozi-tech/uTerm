import SwiftUI
import UDesignKit

/// 输入框工具栏里的模型、审批方式：Code 会话和 bot 用同一套（Mac 上是 `AgentTurnMenus`）。放不下时先截短。
struct MobileAgentTurnMenus: View {
    let tab: ClaudeHistoryTab
    let place: AgentModelPlace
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

    @Environment(\.scenePhase) private var scenePhase
    private var tool: AgentHistoryTool { place.tool }
    private var host: AgentdHost? { tab.chatHost?.host }
    private var models: [AgentdModel] { host?.models[tool] ?? [] }
    private var takesTurnOptions: Bool { host?.takesTurnOptions == true }

    private func shown(_ options: AgentdTurnOptions, at place: AgentModelPlace) -> AgentModelShown {
        host?.shownModel(options, at: place) ?? AgentModelShown(options, at: place, models: [], answers: [place.query(options): .unavailable])
    }

    /// 哪样变了要再问一遍：换了会话、选了别的、连上了、回到 App（设置可能改过）、一轮结束。
    private struct Refresh: Equatable {
        var query: AgentModelQuery
        var approval: AgentModelQuery?
        var canAsk, isActive, isBusy: Bool
    }

    var body: some View {
        let shown = shown(options, at: place)
        // 放不下时先收审批方式，模型名和强度留到最后。
        ViewThatFits(in: .horizontal) {
            menus(shown, width: 210, approvalWidth: 150)
            menus(shown, width: 210, approvalWidth: 96)
            menus(shown, width: 210, approvalWidth: 0)
            menus(shown, width: 160, approvalWidth: 0)
            menus(shown, width: 130, approvalWidth: 0)
        }
        .task(id: Refresh(query: place.query(options), approval: place.approvalQuery(options), canAsk: host?.canAskModel == true, isActive: scenePhase == .active, isBusy: isBusy)) {
            await host?.loadModels(for: tool)
            await host?.askModel(options, at: place)
        }
    }

    private func menus(_ shown: AgentModelShown, width: CGFloat, approvalWidth: CGFloat) -> some View {
        HStack(spacing: 2) {
            modelMenu(shown, width: width)
            if !isTask { approvalMenu(width: approvalWidth) }
        }
        .fixedSize()
    }

    /// 没选时第一项打勾，写明会用哪个；点了哪个就固定用哪个，点第一项是取消。
    private func modelMenu(_ shown: AgentModelShown, width: CGFloat) -> some View {
        var unused = place
        unused.inUse = nil
        let standard = self.shown(AgentdTurnOptions(), at: unused)
        let current = models.model(options.model ?? shown.id)
        let efforts = isTask || !takesTurnOptions ? [] : current?.efforts ?? []
        let isUnlisted = options.model != nil && current == nil
        return MMenu {
            Picker(selection: Binding { options.model } set: { options.choose($0, from: models, following: standard.id) }) {
                Text(verbatim: AgentSessionText.following(standard, keeps: place.keptSession != nil)).tag(String?.none)
                if isUnlisted, let id = options.model { Text(verbatim: id).tag(String?.some(id)) }
                ForEach(models) { Text(verbatim: $0.name).tag(String?.some($0.id)) }
            } label: { Text("模型") }
            .pickerStyle(.inline)
            // 能选哪几档由模型定。
            if !efforts.isEmpty {
                Picker(selection: $options.effort) {
                    Text(verbatim: AgentSessionText.followingEffort(self.shown(AgentdTurnOptions(model: options.model), at: unused).effort)).tag(String?.none)
                    ForEach(efforts, id: \.self) { Text(verbatim: AgentSessionText.effort($0)).tag(String?.some($0)) }
                } label: { Text("推理强度", comment: "Code 会话：模型想多久") }
                .pickerStyle(.menu)
            }
            // 手机上没有悬停：为什么不是选的那个写在菜单里。
            if shown.asked != nil { Section { Text(verbatim: AgentSessionText.help(shown, tool: tool)) } }
        } label: {
            // 强度总看得到，名字不够宽时截短。
            HStack(spacing: 4) {
                if shown.asked != nil { Circle().fill(M.warning).frame(width: 7, height: 7) }
                HStack(spacing: 0) {
                    Text(verbatim: shown.state == .known ? shown.name : shown.text).truncationMode(.tail)
                    if shown.state == .known, let effort = shown.effortText { Text(verbatim: " · " + effort).fixedSize() }
                }
                .font(M.sans(13.5, weight: .medium)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(shown.state == .known ? M.text2 : M.text3)
            .padding(.horizontal, 10)
            .frame(maxWidth: width, minHeight: M.minTarget)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("模型"))
        .accessibilityValue(Text(verbatim: AgentSessionText.help(shown, tool: tool)))
    }

    private func approvalMenu(width: CGFloat) -> some View {
        // 编码工具没照选的做：写实际的，菜单里说原因。
        let refused = host?.effectiveApproval(options, at: place)
        let refusal = refused.map { AgentSessionText.approvalRefused(options.approvalMode, runs: $0, tool: tool) }
        let actual = refused ?? options.approvalMode
        let name = options.isPlanning ? AgentSessionText.planMode : AgentSessionText.name(actual)
        let color = options.isPlanning ? M.accentInk : actual == .fullAccess ? M.warning : M.text2
        return MMenu {
            if let originalApproval {
                Section {
                    Button(AgentSessionText.restoreApproval(originalApproval)) { choose(originalApproval) }
                    Button(AgentSessionText.keepAsking) { choose(.ask) }
                } header: { Text(AgentSessionText.approvalChanged(originalApproval)) }
            }
            Section {
                Picker(selection: Binding { options.approvalMode } set: { choose($0) }) {
                    ForEach(tool.approvalModes, id: \.self) { Text(verbatim: AgentSessionText.menuTitle($0)).tag($0) }
                } label: { Text("审批方式", comment: "Code 会话输入框：哪些操作要先问") }
                .pickerStyle(.inline)
            } header: {
                if let refusal { Text(verbatim: refusal) } else if isBusy { Text(AgentSessionText.fromNextTurn) }
            }
            if offersPlan, takesTurnOptions || options.isPlanning {
                Toggle(isOn: $options.isPlanning) {
                    Text(AgentSessionText.planMode)
                    Text(AgentSessionText.planModeHint)
                }
            }
        } label: { label(name, color: color, width: width, isMarked: originalApproval != nil || refused != nil) }
            .accessibilityLabel(Text("审批方式", comment: "Code 会话输入框：哪些操作要先问"))
            .accessibilityValue(Text(verbatim: [name, originalApproval.map(AgentSessionText.approvalChanged), refusal].compactMap { $0 }.joined(separator: " ")))
    }

    private func choose(_ mode: AgentdApprovalMode) {
        options.approvalMode = mode
        onApproval(mode)
    }

    private func label(_ text: String, color: Color, width: CGFloat, isMarked: Bool = false) -> some View {
        HStack(spacing: 4) {
            if isMarked { Circle().fill(M.warning).frame(width: 7, height: 7) }
            if width == 0 { Image(systemName: "checkmark.shield").font(.system(size: 15)) } else {
                Text(verbatim: text).font(M.sans(13.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
            }
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .frame(minWidth: M.minTarget, maxWidth: width == 0 ? nil : width, minHeight: M.minTarget)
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
            MobileAgentTurnMenus(tab: tab, place: AgentModelPlace(tool: tool, directory: info.directory, inUse: info.inUse), options: Binding { chosen ?? current } set: { choose($0) },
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
