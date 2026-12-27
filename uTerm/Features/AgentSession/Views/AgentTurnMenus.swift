import SwiftUI
import UDesignKit

/// 输入框工具栏里的模型、审批方式：Code 会话和 bot 用同一套。放不下时先截短模型名。
struct AgentTurnMenus: View {
    let place: AgentModelPlace
    let code: CodeTabModel
    @Binding var options: AgentdTurnOptions
    /// 派出的任务沿用派活时定的，只能换模型。
    var isTask = false
    var offersPlan = true
    /// 正在跑一轮：菜单里说明从下一条起生效。
    var isBusy = false
    /// 从旧控制台迁来、和原来不一样时，原来的那种（`BotDriver.originalApproval`）。
    var originalApproval: AgentdApprovalMode? = nil
    /// 用户点了一种审批方式，点现在这一种也算。
    var onApproval: (AgentdApprovalMode) -> Void = { _ in }
    private var tool: AgentHistoryTool { place.tool }

    @Environment(\.scenePhase) private var scenePhase

    private var shown: AgentModelShown { code.shownModel(options, at: place) }

    var body: some View {
        let shown = shown
        // 放不下时先收审批方式，模型名和强度留到最后。
        ViewThatFits(in: .horizontal) {
            menus(shown)
            menus(shown, approvalWidth: 84)
            menus(shown, approvalWidth: 0)
            menus(shown, modelWidth: 96, approvalWidth: 0)
            menus(shown, modelWidth: 56, approvalWidth: 0)
        }
        .task(id: Refresh(query: place.query(options), approval: place.approvalQuery(options), canAsk: code.canAskModel, isActive: scenePhase == .active, isBusy: isBusy)) {
            await code.askModel(options, at: place)
        }
    }

    /// 哪样变了要再问一遍：换了会话、选了别的、连上了、回到 App（设置可能改过）、一轮结束。
    private struct Refresh: Equatable {
        var query: AgentModelQuery
        var approval: AgentModelQuery?
        var canAsk, isActive, isBusy: Bool
    }

    /// `approvalWidth`：0 = 只留图标。
    private func menus(_ shown: AgentModelShown, modelWidth: CGFloat? = nil, approvalWidth: CGFloat? = nil) -> some View {
        HStack(spacing: 2) {
            modelMenu(shown, width: modelWidth)
            if !isTask { approvalMenu(width: approvalWidth) }
        }
        .fixedSize()
    }

    // MARK: 模型

    private var models: [AgentdModel] { code.models(for: tool) }

    private func modelMenu(_ shown: AgentModelShown, width: CGFloat?) -> some View {
        UDDropdown(anchor: .leading) { open in
            UDComposerGhostLabel(open: open) { AgentModelLabel(shown: shown, width: width) }
        } content: {
            AgentTurnModelMenu(place: place, code: code, options: $options, offersEffort: !isTask)
        }
        .fixedSize()
        .help(AgentSessionText.help(shown, tool: tool))
        .accessibilityLabel(Text("模型"))
        .accessibilityValue(Text(verbatim: AgentSessionText.help(shown, tool: tool)))
    }

    // MARK: 审批方式

    private func approvalMenu(width: CGFloat?) -> some View {
        UDDropdown(anchor: .leading) { open in
            UDComposerGhostLabel(open: open) {
                HStack(spacing: 5) {
                    if originalApproval != nil || refused != nil { Circle().fill(UD.warning).frame(width: 6, height: 6) }
                    Group {
                        if width == 0 { Image(systemName: "checkmark.shield").font(.system(size: 12)) } else {
                            Text(approvalName).lineLimit(1).frame(maxWidth: width)
                        }
                    }
                    .foregroundStyle(options.isPlanning ? UD.accentInk : (refused ?? options.approvalMode) == .fullAccess ? UD.warning : UD.text2)
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 4) {
                AgentApprovalNote(original: originalApproval, isBusy: isBusy, refusal: refusal) { choose($0) }
                UDMenu(width: AgentApprovalNote.width, items: tool.approvalModes.map { item in
                    UDMenuItem(key: item.rawValue, label: AgentSessionText.menuTitle(item), active: options.approvalMode == item) { choose(item) }
                } + planItems)
            }
        }
        .fixedSize()
        .help(options.isPlanning ? AgentSessionText.planModeHint : originalApproval.map(AgentSessionText.approvalChanged) ?? refusal
            ?? (width == 0 ? AgentSessionText.menuTitle(options.approvalMode) : String(localized: "审批方式", comment: "Code 会话输入框：哪些操作要先问")))
        .accessibilityLabel(Text("审批方式", comment: "Code 会话输入框：哪些操作要先问"))
        .accessibilityValue(Text(verbatim: [approvalName, originalApproval.map(AgentSessionText.approvalChanged), refusal]
            .compactMap { $0 }.joined(separator: " ")))
    }

    /// 编码工具没照选的做：实际是哪种。
    private var refused: AgentdApprovalMode? { code.effectiveApproval(options, at: place) }
    private var refusal: String? { refused.map { AgentSessionText.approvalRefused(options.approvalMode, runs: $0, tool: tool) } }
    private var approvalName: String { options.isPlanning ? AgentSessionText.planMode : AgentSessionText.name(refused ?? options.approvalMode) }

    private func choose(_ mode: AgentdApprovalMode) {
        options.approvalMode = mode
        onApproval(mode)
    }

    private var planItems: [UDMenuItem] {
        guard offersPlan, code.takesTurnOptions || options.isPlanning else { return [] }
        return [UDMenuItem(label: "", isDivider: true),
                UDMenuItem(key: "plan", label: AgentSessionText.planMode, checked: options.isPlanning) { options.isPlanning.toggle() }]
    }
}

/// 「Opus · 高」：窄的时候截短名字，强度总看得到。实际用的和要的不一样时标一个点，悬停说明写原因。
struct AgentModelLabel: View {
    let shown: AgentModelShown
    var width: CGFloat?

    var body: some View {
        HStack(spacing: 0) {
            if shown.asked != nil { Circle().fill(UD.warning).frame(width: 6, height: 6).padding(.trailing, 5) }
            if shown.state == .known {
                Text(verbatim: shown.name).lineLimit(1).truncationMode(.tail).frame(maxWidth: width)
                if let effort = shown.effortText { Text(verbatim: " · " + effort).lineLimit(1).fixedSize() }
            } else {
                Text(verbatim: shown.text).lineLimit(1).foregroundStyle(UD.text3)
            }
        }
    }
}

/// 选模型、强度。没选时第一项亮着，写明会用哪个，下面对应的那个打勾；点了哪个就固定用哪个，点第一项是取消。
struct AgentTurnModelMenu: View {
    let place: AgentModelPlace
    let code: CodeTabModel
    @Binding var options: AgentdTurnOptions
    var offersEffort = true

    var body: some View {
        UDMenu(width: 260, items: items)
            .task {
                await code.loadModels(for: place.tool)
                await code.askModel(options, at: place, connects: true)
            }
    }

    private var items: [UDMenuItem] {
        let models = code.models(for: place.tool), shown = code.shownModel(options, at: place)
        var following = AgentdTurnOptions(), unused = place
        unused.inUse = nil
        let standard = code.shownModel(following, at: unused)
        following.model = options.model
        let current = models.model(options.model ?? shown.id)
        var items = [UDMenuItem(key: "follow", label: AgentSessionText.following(standard, keeps: place.keptSession != nil), active: options.model == nil) {
            options.choose(nil, from: models, following: standard.id)
        }]
        var listed = models.map { ($0.id, $0.name) }
        // 列表里没有的（从旧版迁来的、设置里自己写的）也列着。
        if current == nil, let id = options.model ?? shown.id { listed.insert((id, options.model == nil ? shown.name : id), at: 0) }
        items += listed.map { id, name in
            UDMenuItem(key: "model:" + id, label: name, active: options.model == id, checked: options.model == nil && (current?.id ?? shown.id) == id) {
                options.choose(id, from: models)
            }
        }
        let efforts = current?.efforts ?? []
        guard offersEffort, code.takesTurnOptions, !efforts.isEmpty else { return items }
        let free = code.shownModel(following, at: unused).effort
        items.append(UDMenuItem(label: "", isDivider: true))
        items.append(UDMenuItem(key: "effort:", label: AgentSessionText.followingEffort(free), checked: options.effort == nil) { options.effort = nil })
        items += efforts.map { effort in
            UDMenuItem(key: "effort:" + effort, label: AgentSessionText.effort(effort), checked: options.effort == effort || options.effort == nil && shown.effort == effort) {
                options.effort = effort
            }
        }
        return items
    }
}

/// 审批方式菜单上面的一块说明：迁移后和原来不一样了（恢复 / 保持），改了什么时候生效。都没有就不占位。
struct AgentApprovalNote: View {
    static let width: CGFloat = 230

    let original: AgentdApprovalMode?
    let isBusy: Bool
    /// 选的那种没生效的原因。
    var refusal: String?
    let onChoose: (AgentdApprovalMode) -> Void
    @Environment(\.udMenuDismiss) private var dismiss

    var body: some View {
        if original != nil || isBusy || refusal != nil {
            VStack(alignment: .leading, spacing: 8) {
                if let original {
                    Text(AgentSessionText.approvalChanged(original)).foregroundStyle(UD.text)
                    VStack(alignment: .leading, spacing: 6) {
                        button(AgentSessionText.restoreApproval(original), original)
                        button(AgentSessionText.keepAsking, .ask)
                    }
                }
                if let refusal { Text(refusal).foregroundStyle(UD.text) }
                if isBusy { Text(AgentSessionText.fromNextTurn).foregroundStyle(UD.text3) }
            }
            .font(.system(size: 11.5))
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .frame(width: Self.width, alignment: .leading)
            .background(UD.overlay, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(UD.border) }
        }
    }

    private func button(_ title: String, _ mode: AgentdApprovalMode) -> some View {
        UDButton(title: title, style: .secondary, height: 24) {
            onChoose(mode)
            dismiss()
        }
    }
}
