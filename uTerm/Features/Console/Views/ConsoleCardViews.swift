import AppKit
import SwiftUI
import UDesignKit

/// 计划卡片：每一项一行，带「批准 / 跳过 / 改措辞」；要在几样里选一样的项是一排选项按钮（代替「批准」）。
/// 点按钮发一个 `plan_action` 给 Claude，不在这里执行任何事：批准的是「做哪几项」，真正的操作由 Claude 照它的规则
/// 去做，做完回 `update_plan_item` 改这一项的状态。
struct ConsolePlanCardView: View {
    let item: ConsoleChatItem
    let hub: ConsoleChatHub
    @State private var editing: ConsolePlanItem?
    /// 正在给哪一项写自己的答复（「其他」）。
    @State private var answering: ConsolePlanItem?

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
                                       onAction: { action, option in
                                           if action == .edit {
                                               editing = planItem
                                           } else {
                                               hub.planAction(itemID: item.id, key: planItem.key, action: action,
                                                              option: option)
                                           }
                                       },
                                       onOther: { answering = planItem })
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                }
            }
            .background(UD.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(UD.border) }
            .sheet(item: $editing) { planItem in
                ConsoleDraftEditor(planItem: planItem,
                                   current: item.itemStates?[planItem.key]?.draft ?? planItem.draft ?? "") { text in
                    hub.planAction(itemID: item.id, key: planItem.key, action: .edit, editedDraft: text)
                }
            }
            .sheet(item: $answering) { planItem in
                ConsoleDraftEditor(planItem: planItem, current: "", purpose: .answer) { text in
                    hub.planAnswer(itemID: item.id, key: planItem.key, text: text)
                }
            }
        }
    }

    /// 处理了几项（不再是「待批准」的）/ 一共几项。
    private func progress(_ plan: ConsolePlanCard) -> some View {
        let done = ConsoleCopy.handledCount(plan, states: item.itemStates)
        return Text(verbatim: "\(done)/\(plan.items.count)")
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(done == plan.items.count ? UD.success : UD.text3)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .overlay(Capsule().strokeBorder(UD.border))
    }
}

private struct ConsolePlanItemRow: View {
    let planItem: ConsolePlanItem
    let state: ConsoleItemState?
    /// 按了什么；`choose` 带选项 id。
    let onAction: (ConsoleWire.PlanAction, String?) -> Void
    /// 按了选项最后那一行「其他」：打开输入框自己写。
    let onOther: () -> Void
    @State private var expanded = false

    private var status: String { state?.status ?? ConsoleWire.ItemStatus.pending }
    private var draft: String? { state?.draft ?? planItem.draft }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // 编号和状态一行、说明另起一行（同 iOS）：三样并排时长编号把说明挤成右边一窄列。
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: planItem.key)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(UD.text3)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    ConsoleStatusBadge(status: status, contested: planItem.contested == true, choice: planItem.isChoice,
                                       answered: state?.answer != nil)
                }
                Text(verbatim: planItem.summary).font(.system(size: 14)).lineSpacing(3).foregroundStyle(UD.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let chosen = planItem.option(state?.option) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(UD.accent)
                    // 说明另起一行、和「选了…」左对齐（同 iOS）：并排时说明挤在右边一窄列里折行。
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ConsoleCopy.chosen(chosen.label)).font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(UD.text)
                        if let detail = chosen.detail {
                            Text(detail).font(.system(size: 12)).foregroundStyle(UD.text3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if let answer = state?.answer {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "text.bubble.fill").font(.system(size: 11)).foregroundStyle(UD.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ConsoleCopy.ownAnswer).font(.system(size: 12, weight: .medium)).foregroundStyle(UD.text3)
                        Text(verbatim: answer).font(.system(size: 12.5)).foregroundStyle(UD.text)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if isPending, let options = planItem.options, !options.isEmpty {
                ConsolePlanOptions(options: options, enabled: planItem.contested != true,
                                   onChoose: { onAction(.choose, $0) }, onOther: onOther)
            } else if isPending, planItem.contested == true {
                Text(ConsoleCopy.contestedItem).font(UD.caption).foregroundStyle(UD.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = state?.note, !note.isEmpty {
                ConsoleMarkdown(text: note, size: 12.5).foregroundStyle(UD.text2).textSelection(.enabled)
            }
            if hasDetail || isPending {
                HStack(spacing: 8) {
                    if hasDetail {
                        Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.forward")
                                    .font(.system(size: 9, weight: .semibold))
                                    .disclosureChevronRotation(expanded)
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
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(UD.border))
                    }
                }
                .padding(.leading, 14)
            }
        }
    }

    private var hasDetail: Bool { planItem.detail != nil || draft != nil }
    private var isPending: Bool { ConsoleCopy.isPending(status) }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 6) {
            if draft != nil {
                UDButton(title: String(localized: "改措辞", comment: "计划卡片：修改要发出的草稿"), style: .ghost,
                         height: 24) { onAction(.edit, nil) }
            }
            UDButton(title: String(localized: "跳过", comment: "计划卡片：跳过这一项"), style: .secondary,
                     height: 24) { onAction(.skip, nil) }
            if planItem.contested != true, !planItem.isChoice {
                UDButton(title: String(localized: "批准", comment: "计划卡片：批准这一项"), height: 24) {
                    onAction(.approve, nil)
                }
            }
        }
    }
}

/// 一项的选项：一个选项一个按钮，竖着排（标题下面一行说这样做会怎样，读完就能按）。几个按钮画成一样的，Claude 建议的
/// 那个只多一枚「建议」：画成强调色像是已经选中了，按下去倒像「再点一次才算选」（2026-11-29 用户报）。
/// 按下就是带着这个选项批准，不再二次确认（同「批准」按钮）。有争议时按不了。
/// 最后一行「其他」不是 Claude 给的：按了打开输入框，自己写怎么处理（2026-12-06 用户提）。
private struct ConsolePlanOptions: View {
    let options: [ConsolePlanOption]
    let enabled: Bool
    let onChoose: (String) -> Void
    let onOther: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(options) { option in
                ConsolePlanOptionButton(option: option) { onChoose(option.id) }
            }
            ConsolePlanOptionButton(option: ConsolePlanOption(id: "other", label: ConsoleCopy.otherOption,
                                                              detail: ConsoleCopy.otherOptionDetail),
                                    symbol: "square.and.pencil", action: onOther)
            if !enabled {
                Text(ConsoleCopy.contestedChoice).font(UD.caption).foregroundStyle(UD.text3)
            }
        }
        .disabled(!enabled)
        .padding(.leading, 14)
    }
}

private struct ConsolePlanOptionButton: View {
    let option: ConsolePlanOption
    /// 右边那枚图标：选项是「按下即定」的箭头，「其他」是「打开输入框」的笔。
    var symbol = "chevron.forward"
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    private var recommended: Bool { option.recommended == true }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(option.label).font(.system(size: 13, weight: .semibold)).foregroundStyle(UD.text)
                        if recommended {
                            Text(ConsoleCopy.recommended)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(UD.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(UD.accentSoft, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                    }
                    if let detail = option.detail, !detail.isEmpty {
                        Text(detail).font(.system(size: 12)).foregroundStyle(UD.text3)
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(hovering ? UD.text2 : UD.text4)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(UD.border))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.5)
        .onHover { hovering = $0 }
        .pointerStyle(isEnabled ? .link : nil)
    }

    /// 平时只有一圈线（控制台里少用灰底，用线分区）；悬停时只铺一层浅底，线不变色（蓝线叠灰底不好看）。
    private var background: Color { hovering && isEnabled ? UD.fillFaint : .clear }
}

/// 一项的状态。
private struct ConsoleStatusBadge: View {
    let status: String
    let contested: Bool
    let choice: Bool
    var answered = false

    var body: some View {
        let (title, color) = presentation
        Text(title)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private var presentation: (String, Color) {
        let status = ConsoleCopy.itemStatus(status, contested: contested, choice: choice, answered: answered)
        return (status.title, status.tone.color)
    }
}

/// 改措辞：改完交给 Claude 替换这一项的草稿（不算批准）。自己写答复（「其他」）用的也是它：从空的写起，
/// 交出去就算这一项处理过了。
private struct ConsoleDraftEditor: View {
    enum Purpose {
        case wording, answer
    }

    let planItem: ConsolePlanItem
    let current: String
    var purpose = Purpose.wording
    let onSubmit: (String) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch purpose {
            case .wording:
                Text("改措辞").font(.headline)
                Text(verbatim: planItem.key).font(.system(size: 11, design: .monospaced)).foregroundStyle(UD.text3)
            case .answer:
                Text(ConsoleCopy.otherOptionDetail).font(.headline)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: planItem.key).font(.system(size: 11, design: .monospaced)).foregroundStyle(UD.text3)
                    Text(planItem.summary).font(.system(size: 12.5)).foregroundStyle(UD.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            TextEditor(text: $text)
                // 草稿是要原样发出去的英文（等宽，看得清空白）；答复是写给 Claude 的话。
                .font(.system(size: purpose == .wording ? 12.5 : 13, design: purpose == .wording ? .monospaced : .default))
                .frame(minWidth: 520, minHeight: purpose == .wording ? 240 : 120)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(UD.inputBg, in: RoundedRectangle(cornerRadius: 8))
            Group {
                switch purpose {
                case .wording: Text("改措辞不等于批准：Claude 换上新草稿后，这一项仍然等你批准。")
                case .answer: Text(ConsoleCopy.otherOptionHint)
                }
            }
            .font(UD.caption).foregroundStyle(UD.text3)
            HStack {
                Spacer()
                UDButton(title: String(localized: "取消"), style: .secondary) { dismiss() }
                UDButton(title: String(localized: "交给 Claude", comment: "改措辞：提交新草稿")) {
                    onSubmit(text)
                    dismiss()
                }
                .disabled(!ConsoleDraftEdit.isSubmittable(text, current: current))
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
        ConsoleCopy.permissionVerdict(verdict, tool: tool)
    }
}
