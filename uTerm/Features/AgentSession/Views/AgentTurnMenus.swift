import SwiftUI
import UDesignKit

/// 输入框工具栏里的模型、审批方式：Code 会话和 bot 用同一套。放不下时先截短模型名。
struct AgentTurnMenus: View {
    let tool: AgentHistoryTool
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

    var body: some View {
        ViewThatFits(in: .horizontal) {
            menus(modelWidth: 190)
            menus(modelWidth: 110)
            menus(modelWidth: 64, approvalWidth: 84)
        }
    }

    private func menus(modelWidth: CGFloat, approvalWidth: CGFloat? = nil) -> some View {
        HStack(spacing: 2) {
            modelMenu(width: modelWidth)
            if !isTask { approvalMenu(width: approvalWidth) }
        }
        .fixedSize()
    }

    // MARK: 模型

    private var models: [AgentdModel] { code.models(for: tool) }

    private func modelMenu(width: CGFloat) -> some View {
        UDDropdown(anchor: .leading) { open in
            UDComposerGhostLabel(open: open) {
                Text(verbatim: AgentSessionText.model(options, among: models))
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: width)
            }
        } content: {
            UDMenu(width: 240, items: [modelItem(nil, AgentSessionText.model(.init(), among: []))]
                + models.map { modelItem($0.id, $0.name) } + effortItems)
                .task { await code.loadModels(for: tool) }
        }
        .fixedSize()
        .help(String(localized: "模型"))
        .accessibilityLabel(Text("模型"))
    }

    private func modelItem(_ id: String?, _ name: String) -> UDMenuItem {
        UDMenuItem(key: id ?? "default", label: name, active: options.model == id) { options.choose(id, from: models) }
    }

    /// 推理强度接在模型下面：能选哪几档由模型定。
    private var effortItems: [UDMenuItem] {
        let efforts = models.efforts(of: options.model)
        guard !isTask, code.takesTurnOptions, !efforts.isEmpty else { return [] }
        return [UDMenuItem(label: "", isDivider: true),
                UDMenuItem(key: "effort:", label: AgentSessionText.defaultEffort, checked: options.effort == nil) { options.effort = nil }]
            + efforts.map { effort in
                UDMenuItem(key: "effort:" + effort, label: effort, checked: options.effort == effort) { options.effort = effort }
            }
    }

    // MARK: 审批方式

    private func approvalMenu(width: CGFloat?) -> some View {
        UDDropdown(anchor: .leading) { open in
            UDComposerGhostLabel(open: open) {
                HStack(spacing: 5) {
                    if originalApproval != nil { Circle().fill(UD.warning).frame(width: 6, height: 6) }
                    Text(options.isPlanning ? AgentSessionText.planMode : AgentSessionText.name(options.approvalMode))
                        .foregroundStyle(options.isPlanning ? UD.accentInk : options.approvalMode == .fullAccess ? UD.warning : UD.text2)
                        .lineLimit(1).frame(maxWidth: width)
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 4) {
                AgentApprovalNote(original: originalApproval, isBusy: isBusy) { choose($0) }
                UDMenu(width: AgentApprovalNote.width, items: tool.approvalModes.map { item in
                    UDMenuItem(key: item.rawValue, label: AgentSessionText.name(item), active: options.approvalMode == item) { choose(item) }
                } + planItems)
            }
        }
        .fixedSize()
        .help(options.isPlanning ? AgentSessionText.planModeHint : originalApproval.map(AgentSessionText.approvalChanged)
            ?? String(localized: "审批方式", comment: "Code 会话输入框：哪些操作要先问"))
        .accessibilityLabel(Text("审批方式", comment: "Code 会话输入框：哪些操作要先问"))
        .accessibilityValue(Text(verbatim: [AgentSessionText.name(options.approvalMode), originalApproval.map(AgentSessionText.approvalChanged)]
            .compactMap { $0 }.joined(separator: " ")))
    }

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

/// 审批方式菜单上面的一块说明：迁移后和原来不一样了（恢复 / 保持），改了什么时候生效。都没有就不占位。
struct AgentApprovalNote: View {
    static let width: CGFloat = 230

    let original: AgentdApprovalMode?
    let isBusy: Bool
    let onChoose: (AgentdApprovalMode) -> Void
    @Environment(\.udMenuDismiss) private var dismiss

    var body: some View {
        if original != nil || isBusy {
            VStack(alignment: .leading, spacing: 8) {
                if let original {
                    Text(AgentSessionText.approvalChanged(original)).foregroundStyle(UD.text)
                    VStack(alignment: .leading, spacing: 6) {
                        button(AgentSessionText.restoreApproval(original), original)
                        button(AgentSessionText.keepAsking, .ask)
                    }
                }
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
