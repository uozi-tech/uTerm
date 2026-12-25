import AppKit
import SwiftUI
import UDesignKit

/// 计划卡片：每一项一行，带「批准 / 跳过 / 其他」；要在几样里选一样的项是一排选项按钮（代替「批准」）。
/// 点按钮发一个 `plan_action` 给 Claude，不在这里执行任何事：批准的是「做哪几项」，真正的操作由 Claude 照它的规则
/// 去做，做完回 `update_plan_item` 改这一项的状态。
struct ConsolePlanCardView: View {
    let item: ConsoleChatItem
    let hub: ConsoleChatHub
    /// 正在写的答复（「其他」）。
    let answers: ConsolePlanAnswers

    var body: some View {
        if let plan = item.plan {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "checklist").font(.system(size: 13, weight: .medium)).foregroundStyle(UD.accentInk)
                    Text(plan.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(UD.text)
                        .lineLimit(2)
                    progress(plan)
                    Spacer(minLength: 8)
                    Text(item.date, style: .time).font(UD.caption).foregroundStyle(UD.text4)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                if !item.text.isEmpty, item.text != plan.title {
                    MarkdownDocument(source: item.text, style: .consoleCard(), fitsContent: true)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }
                ForEach(plan.items) { planItem in
                    Rectangle().fill(UD.border).frame(height: 1)
                    ConsolePlanItemRow(planItem: planItem, state: item.itemStates?[planItem.key],
                                       onAction: { action, option in
                                           hub.planAction(itemID: item.id, key: planItem.key, action: action,
                                                          option: option)
                                       },
                                       answerID: .init(itemID: item.id, key: planItem.key), answers: answers,
                                       onAnswer: { hub.planAnswer(itemID: item.id, key: planItem.key, text: $0) })
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                }
            }
            .background(UD.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(UD.border) }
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
    /// 按了「其他」（选项最后那一行，或没有选项的项「跳过」左边的按钮）：就地展开输入框自己写。
    let answerID: ConsolePlanAnswers.ID
    let answers: ConsolePlanAnswers
    let onAnswer: (String) -> Bool
    @State private var expanded = false
    @Environment(\.consoleAgent) private var agent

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
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(UD.accentInk)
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
                    Image(systemName: "text.bubble.fill").font(.system(size: 11)).foregroundStyle(UD.accentInk)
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
                                   isAnswering: isAnswering, onChoose: { onAction(.choose, $0) },
                                   onOther: { answers.open(answerID) }) { answerField }
            } else if isPending, planItem.contested == true {
                Text(ConsoleCopy.contestedItem(agent: agent)).font(UD.caption).foregroundStyle(UD.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = state?.note, !note.isEmpty {
                MarkdownDocument(source: note, style: .consoleCard(size: 12.5, secondary: true), fitsContent: true)
            }
            if isPending, !planItem.isChoice, isAnswering { answerField }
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
                        MarkdownDocument(source: detail, style: .consoleCard(size: 13), fitsContent: true)
                    }
                    if let draft {
                        Text("要发出的内容").font(UD.caption).foregroundStyle(UD.text3)
                        MarkdownDocument(source: draft, style: .consoleCard(size: 13), fitsContent: true)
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
    private var isAnswering: Bool { answers.isOpen(answerID) }
    private var answerField: some View { ConsoleAnswerField(id: answerID, answers: answers, onSubmit: onAnswer) }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 6) {
            // 要选的项的「其他」在选项最后一行。不直接改草稿：写下想法，Claude 来改（2026-12-14 用户提）。
            if !planItem.isChoice, !isAnswering {
                UDButton(title: ConsoleCopy.otherOption, style: .ghost, height: 24) { answers.open(answerID) }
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
/// 最后一行「其他」不是 Claude 给的：按了那一行就地换成输入框，自己写怎么处理（2026-12-06 用户提；2026-12-20 起不弹窗）。
private struct ConsolePlanOptions<AnswerField: View>: View {
    let options: [ConsolePlanOption]
    let enabled: Bool
    let isAnswering: Bool
    let onChoose: (String) -> Void
    let onOther: () -> Void
    @ViewBuilder let answerField: () -> AnswerField
    @Environment(\.consoleAgent) private var agent

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(options) { option in
                ConsolePlanOptionButton(option: option) { onChoose(option.id) }
            }
            if isAnswering {
                answerField()
            } else {
                ConsolePlanOptionButton(option: ConsolePlanOption(id: "other", label: ConsoleCopy.otherOption,
                                                                  detail: ConsoleCopy.otherOptionDetail),
                                        symbol: "square.and.pencil", action: onOther)
            }
            if !enabled {
                Text(ConsoleCopy.contestedChoice(agent: agent)).font(UD.caption).foregroundStyle(UD.text3)
            }
        }
        .disabled(!enabled)
        .padding(.leading, 14)
    }
}

private struct ConsolePlanOptionButton: View {
    let option: ConsolePlanOption
    /// 右边那枚图标：选项是「按下即定」的箭头，「其他」是「自己写」的笔。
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
                                .foregroundStyle(UD.accentInk)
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

/// 自己写怎么处理这一项（「其他」）：就在卡片里写，交出去就算这一项处理过了。键同聊天的输入框：↩ 交出去，⌥↩ 换行，Esc 收起。
private struct ConsoleAnswerField: View {
    let id: ConsolePlanAnswers.ID
    let answers: ConsolePlanAnswers
    let onSubmit: (String) -> Bool
    @FocusState private var focused: Bool
    @State private var caret: TextSelection?
    @Environment(\.consoleAgent) private var agent
    /// 这一次焦点是程序给的：光标放到末尾。AppKit 默认全选，接着写之前的草稿时第一个字就把它冲掉。
    @State private var caretGoesToEnd = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            TextField(text: answers.text(id), selection: $caret,
                      prompt: Text(ConsoleCopy.otherOptionDetail).foregroundStyle(UD.text3), axis: .vertical) {
                Text(ConsoleCopy.otherOptionDetail)
            }
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(UD.text)
                .lineLimit(2...8)
                .focused($focused)
                .onSubmit(submit)
                .onExitCommand { answers.cancel(id) }
            HStack(alignment: .center, spacing: 6) {
                Text(ConsoleCopy.otherOptionHint(agent: agent)).font(UD.caption).foregroundStyle(UD.text3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                UDButton(title: String(localized: "取消"), style: .secondary, height: 24) { answers.cancel(id) }
                UDButton(title: String(localized: "交给 \(agent)", comment: "计划卡片：提交自己写的答复"), height: 24,
                         action: submit)
                    .disabled(!answers.canSubmit(id))
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(shape.strokeBorder(UD.border))
        .contentShape(shape)
        .onTapGesture(perform: focusAtEnd)
        .onChange(of: focused) { _, isFocused in
            guard isFocused, caretGoesToEnd else { return }
            caretGoesToEnd = false
            caret = TextSelection(insertionPoint: answers.text(id).wrappedValue.endIndex)
        }
        .modifier(ConsolePlanAnswerTracking(id: id, answers: answers, focused: $focused, takeFocus: focusAtEnd))
    }

    private func focusAtEnd() {
        guard !focused else { return }
        caretGoesToEnd = true
        focused = true
    }

    private func submit() {
        answers.submit(id) { onSubmit($0) }
    }
}

/// 工具权限确认。哪边先答算哪边。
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
                    title: String(localized: "\(hub.agentName) 请求权限", comment: "Code 会话：等用户批准一次操作；参数是 Claude Code / Codex"),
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
