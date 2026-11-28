import AppKit
import SwiftUI
import UDesignKit

/// 计划卡片：每一项一行，带「批准 / 跳过 / 改措辞」。点按钮发一个 `plan_action` 给 Claude，不在这里执行任何事：
/// 批准的是「做哪几项」，真正的操作由 Claude 照它的规则去做，做完回 `update_plan_item` 改这一项的状态。
struct ConsolePlanCardView: View {
    let item: ConsoleChatItem
    let hub: ConsoleChatHub
    @State private var editing: ConsolePlanItem?

    var body: some View {
        if let plan = item.plan {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "checklist").font(.system(size: 13, weight: .medium)).foregroundStyle(UD.accent)
                    Text(plan.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(UD.text)
                        .lineLimit(2)
                    progress(plan)
                    Spacer(minLength: 8)
                    Text(item.date, style: .time).font(UD.caption).foregroundStyle(UD.text4)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                if !item.text.isEmpty, item.text != plan.title {
                    ConsoleMarkdown(text: item.text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }
                ForEach(plan.items) { planItem in
                    Rectangle().fill(UD.border).frame(height: 1)
                    ConsolePlanItemRow(planItem: planItem, state: item.itemStates?[planItem.key],
                                       onAction: { action in
                                           if action == .edit {
                                               editing = planItem
                                           } else {
                                               hub.planAction(itemID: item.id, key: planItem.key, action: action)
                                           }
                                       })
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                }
            }
            .background(UD.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(UD.border))
            .sheet(item: $editing) { planItem in
                ConsoleDraftEditor(planItem: planItem,
                                   current: item.itemStates?[planItem.key]?.draft ?? planItem.draft ?? "") { text in
                    hub.planAction(itemID: item.id, key: planItem.key, action: .edit, editedDraft: text)
                }
            }
        }
    }

    /// 处理了几项（不再是「待批准」的）/ 一共几项。
    private func progress(_ plan: ConsolePlanCard) -> some View {
        let done = plan.items.filter {
            (item.itemStates?[$0.key]?.status ?? ConsoleWire.ItemStatus.pending) != ConsoleWire.ItemStatus.pending
        }.count
        return Text(verbatim: "\(done)/\(plan.items.count)")
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(done == plan.items.count ? UD.success : UD.text3)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(UD.fillSoft, in: Capsule())
    }
}

private struct ConsolePlanItemRow: View {
    let planItem: ConsolePlanItem
    let state: ConsoleItemState?
    let onAction: (ConsoleWire.PlanAction) -> Void
    @State private var expanded = false

    private var status: String { state?.status ?? ConsoleWire.ItemStatus.pending }
    private var draft: String? { state?.draft ?? planItem.draft }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: planItem.key)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(UD.text3)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(UD.fillSoft, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                Text(planItem.summary).font(.system(size: 14)).lineSpacing(3).foregroundStyle(UD.text).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                ConsoleStatusBadge(status: status, contested: planItem.contested == true)
            }
            if let note = state?.note, !note.isEmpty {
                ConsoleMarkdown(text: note, size: 12.5).foregroundStyle(UD.text2).textSelection(.enabled)
            }
            if hasDetail || isPending {
                HStack(spacing: 8) {
                    if hasDetail {
                        Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .rotationEffect(.degrees(expanded ? 90 : 0))
                                Text("详情")
                            }
                            .font(UD.caption)
                            .foregroundStyle(UD.text3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 8)
                    if isPending { actions }
                }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let detail = planItem.detail {
                        ConsoleMarkdown(text: detail, size: 13).textSelection(.enabled)
                    }
                    if let draft {
                        Text("要发出的内容").font(UD.caption).foregroundStyle(UD.text3)
                        ConsoleMarkdown(text: draft, size: 13)
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(UD.fillSoft, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(.leading, 14)
            }
        }
    }

    private var hasDetail: Bool { planItem.detail != nil || draft != nil }
    private var isPending: Bool { status == ConsoleWire.ItemStatus.pending }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 6) {
            if draft != nil {
                UDButton(title: String(localized: "改措辞", comment: "计划卡片：修改要发出的草稿"), style: .ghost,
                         height: 24) { onAction(.edit) }
            }
            UDButton(title: String(localized: "跳过", comment: "计划卡片：跳过这一项"), style: .secondary,
                     height: 24) { onAction(.skip) }
            if planItem.contested != true {
                UDButton(title: String(localized: "批准", comment: "计划卡片：批准这一项"), height: 24) {
                    onAction(.approve)
                }
            }
        }
    }
}

/// 一项的状态。
private struct ConsoleStatusBadge: View {
    let status: String
    let contested: Bool

    var body: some View {
        let (title, color) = presentation
        Text(title)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }

    private var presentation: (String, Color) {
        switch status {
        case ConsoleWire.ItemStatus.approved: (String(localized: "已批准，待执行", comment: "计划项状态"), UD.accent)
        case ConsoleWire.ItemStatus.skipped: (String(localized: "已跳过", comment: "计划项状态"), UD.text3)
        case ConsoleWire.ItemStatus.executed: (String(localized: "已执行", comment: "计划项状态"), UD.success)
        case ConsoleWire.ItemStatus.failed: (String(localized: "执行失败", comment: "计划项状态"), UD.danger)
        case ConsoleWire.ItemStatus.expired: (String(localized: "已过期", comment: "计划项状态"), UD.text4)
        default:
            contested ? (String(localized: "有争议", comment: "计划项状态：验证有争议，不能直接批准"), UD.warning)
                : (String(localized: "待批准", comment: "计划项状态"), UD.text2)
        }
    }
}

/// 改措辞：改完交给 Claude 替换这一项的草稿（不算批准）。
private struct ConsoleDraftEditor: View {
    let planItem: ConsolePlanItem
    let current: String
    let onSubmit: (String) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("改措辞").font(.headline)
            Text(verbatim: planItem.key).font(.system(size: 11, design: .monospaced)).foregroundStyle(UD.text3)
            TextEditor(text: $text)
                .font(.system(size: 12.5, design: .monospaced))
                .frame(minWidth: 520, minHeight: 240)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(UD.inputBg, in: RoundedRectangle(cornerRadius: 8))
            Text("改措辞不等于批准：Claude 换上新草稿后，这一项仍然等你批准。")
                .font(UD.caption).foregroundStyle(UD.text3)
            HStack {
                Spacer()
                UDButton(title: String(localized: "取消"), style: .secondary) { dismiss() }
                UDButton(title: String(localized: "交给 Claude", comment: "改措辞：提交新草稿")) {
                    onSubmit(text)
                    dismiss()
                }
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .onAppear { text = current }
    }
}

/// Claude Code 的工具权限确认（终端里那个对话框的转发）。哪边先答算哪边。
struct ConsolePermissionView: View {
    let item: ConsoleChatItem
    let hub: ConsoleChatHub

    var body: some View {
        if let request = item.permission {
            if let verdict = item.verdict {
                HStack(spacing: 6) {
                    Image(systemName: verdict == "allow" ? "checkmark.shield" : verdict == "deny" ? "xmark.shield" : "shield")
                    Text(resolvedText(verdict, tool: request.toolName)).font(UD.caption)
                }
                .foregroundStyle(UD.text3)
            } else {
                UDAgentApprovalCard(
                    title: String(localized: "Claude 请求权限", comment: "控制台：工具权限确认的标题"),
                    toolName: request.toolName,
                    reason: request.description,
                    detail: request.inputPreview?.isEmpty == false ? request.inputPreview! : request.description,
                    allowForSessionTitle: nil,
                    onDeny: { hub.answerPermission(itemID: item.id, allow: false) },
                    onAllow: { hub.answerPermission(itemID: item.id, allow: true) })
            }
        }
    }

    private func resolvedText(_ verdict: String, tool: String) -> String {
        switch verdict {
        case "allow": String(localized: "已允许 \(tool)", comment: "控制台：权限确认的结果")
        case "deny": String(localized: "已拒绝 \(tool)", comment: "控制台：权限确认的结果")
        default: String(localized: "\(tool) 的权限确认已在终端里处理", comment: "控制台：权限确认的结果")
        }
    }
}
