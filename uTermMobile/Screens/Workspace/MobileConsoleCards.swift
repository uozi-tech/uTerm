import PhotosUI
import SwiftData
import SwiftUI
import UDesignKit
import UIKit
import UniformTypeIdentifiers

// MARK: - 计划卡片

/// 计划卡片：每一项一行，带「批准 / 跳过 / 其他」。按钮只是告诉 Claude 做哪几项（同 Mac 的 `ConsolePlanCardView`）。
struct MobileConsolePlanCard: View {
    let item: ConsoleChatItem
    let chat: ConsoleRemoteChat
    /// 正在写的答复（「其他」）。
    let answers: ConsolePlanAnswers

    var body: some View {
        if let plan = item.plan {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "checklist").font(.system(size: 14, weight: .medium)).foregroundStyle(M.accentInk)
                    Text(verbatim: plan.title).font(M.sans(15.5, weight: .semibold)).foregroundStyle(M.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    let done = ConsoleCopy.handledCount(plan, states: item.itemStates)
                    Text(verbatim: "\(done)/\(plan.items.count)")
                        .font(M.sans(11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(done == plan.items.count ? M.success : M.text3)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .overlay(Capsule().strokeBorder(M.border))
                }
                .padding(14)
                if !item.text.isEmpty, item.text != plan.title {
                    MarkdownDocument(source: item.text, style: .consoleCard(), fitsContent: true)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                }
                ForEach(plan.items) { planItem in
                    Rectangle().fill(M.divider).frame(height: 1)
                    MobileConsolePlanItemRow(planItem: planItem, state: item.itemStates?[planItem.key],
                                             onAction: { action, option in
                                                 Task {
                                                     await chat.planAction(item: item, key: planItem.key,
                                                                           action: action, option: option)
                                                 }
                                             },
                                             answerID: .init(itemID: item.id, key: planItem.key), answers: answers,
                                             onAnswer: { await chat.planAnswer(item: item, key: planItem.key, text: $0) })
                    .padding(14)
                }
            }
            .background(M.card, in: RoundedRectangle(cornerRadius: MRadius.card, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: MRadius.card, style: .continuous).strokeBorder(M.border) }
        }
    }
}

private struct MobileConsolePlanItemRow: View {
    let planItem: ConsolePlanItem
    let state: ConsoleItemState?
    /// 按了什么；`choose` 带选项 id。
    let onAction: (ConsoleWire.PlanAction, String?) -> Void
    /// 按了「其他」（选项最后那一行，或没有选项的项「跳过」左边的按钮）：就地展开输入框自己写。
    let answerID: ConsolePlanAnswers.ID
    let answers: ConsolePlanAnswers
    let onAnswer: @MainActor (String) async -> Bool
    @State private var expanded = false

    private var status: String { state?.status ?? ConsoleWire.ItemStatus.pending }
    private var draft: String? { state?.draft ?? planItem.draft }
    private var isPending: Bool { ConsoleCopy.isPending(status) }
    private var hasDetail: Bool { planItem.detail != nil || draft != nil }
    private var isAnswering: Bool { answers.isOpen(answerID) }
    private var answerField: some View { MobileConsoleAnswerField(id: answerID, answers: answers, onSubmit: onAnswer) }

    @Environment(\.consoleAgent) private var agent

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: planItem.key)
                    .font(M.mono(11.5)).foregroundStyle(M.text3)
                Spacer(minLength: 4)
                let badge = ConsoleCopy.itemStatus(status, contested: planItem.contested == true, choice: planItem.isChoice,
                                                   answered: state?.answer != nil)
                Text(badge.title)
                    .font(M.sans(11.5, weight: .medium)).foregroundStyle(badge.tone.mColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(badge.tone.mColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            Text(verbatim: planItem.summary)
                .font(M.sans(15)).lineSpacing(3).foregroundStyle(M.text)
                .fixedSize(horizontal: false, vertical: true)
            if let chosen = planItem.option(state?.option) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(M.accentInk)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ConsoleCopy.chosen(chosen.label)).font(M.sans(14, weight: .medium)).foregroundStyle(M.text)
                        if let detail = chosen.detail {
                            Text(verbatim: detail).font(M.sans(13)).foregroundStyle(M.text3)
                        }
                    }
                }
            }
            if let answer = state?.answer {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "text.bubble.fill").font(.system(size: 13)).foregroundStyle(M.accentInk)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ConsoleCopy.ownAnswer).font(M.sans(13, weight: .medium)).foregroundStyle(M.text3)
                        Text(verbatim: answer).font(M.sans(14)).foregroundStyle(M.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let note = state?.note, !note.isEmpty {
                MarkdownDocument(source: note, style: .consoleCard(secondary: true), fitsContent: true)
            }
            if hasDetail {
                Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 10, weight: .semibold))
                            .disclosureChevronRotation(expanded)
                        Text("详情")
                    }
                    .font(M.sans(13)).foregroundStyle(M.text3)
                    // 点的范围上下各多 12pt（凑够 `M.minTarget`），但不占排版的高度：它常是一项的最后一行，
                    // 撑到 44pt 就在卡片里留下一大截空白（2026-11-29 用户报）。
                    .padding(.vertical, 12)
                    .padding(.trailing, 24)
                    .contentShape(Rectangle())
                    .padding(.vertical, -12)
                }
                .buttonStyle(.plain)
            }
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let detail = planItem.detail {
                        MarkdownDocument(source: detail, style: .consoleCard(), fitsContent: true)
                    }
                    if let draft {
                        Text("要发出的内容").font(M.sans(12.5)).foregroundStyle(M.text3)
                        MarkdownDocument(source: draft, style: .consoleCard(), fitsContent: true)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(M.border))
                    }
                }
            }
            if isPending, let options = planItem.options, !options.isEmpty {
                MobileConsolePlanOptions(options: options, enabled: planItem.contested != true,
                                         isAnswering: isAnswering, onChoose: { onAction(.choose, $0) },
                                         onOther: { answers.open(answerID) }) { answerField }
            } else if isPending, planItem.contested == true {
                Text(ConsoleCopy.contestedItem(agent: agent)).font(M.sans(13)).foregroundStyle(M.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isPending, !planItem.isChoice, isAnswering { answerField }
            if isPending {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    // 要选的项的「其他」在选项最后一行。不直接改草稿：写下想法，Claude 来改。
                    if !planItem.isChoice, !isAnswering {
                        MBtn(title: ConsoleCopy.otherOption, kind: .secondary, height: M.minTarget) { answers.open(answerID) }
                            .fixedSize()
                    }
                    MBtn(title: String(localized: "跳过", comment: "计划卡片：跳过这一项"), kind: .secondary, height: M.minTarget) {
                        onAction(.skip, nil)
                    }
                    .fixedSize()
                    if planItem.contested != true, !planItem.isChoice {
                        MBtn(title: String(localized: "批准", comment: "计划卡片：批准这一项"), height: M.minTarget) {
                            onAction(.approve, nil)
                        }
                        .fixedSize()
                    }
                }
            }
        }
    }
}

/// 一项的选项（同 Mac 的 `ConsolePlanOptions`）：一个选项一行整宽的按钮，标题下面一行说这样做会怎样。几个按钮画成
/// 一样的，Claude 建议的那个只多一枚「建议」（画成强调色像是已经选中了）。按下就是带着这个选项批准（同「批准」，
/// 不再二次确认）。有争议时按不了。最后一行「其他」不是 Claude 给的：按了那一行就地换成输入框，自己写怎么处理。
private struct MobileConsolePlanOptions<AnswerField: View>: View {
    let options: [ConsolePlanOption]
    let enabled: Bool
    let isAnswering: Bool
    let onChoose: (String) -> Void
    let onOther: () -> Void
    @ViewBuilder let answerField: () -> AnswerField

    @Environment(\.consoleAgent) private var agent

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(options) { option in
                Button { onChoose(option.id) } label: { label(option) }
                    .buttonStyle(MPressStyle())
            }
            if isAnswering {
                answerField()
            } else {
                Button(action: onOther) {
                    label(ConsolePlanOption(id: "other", label: ConsoleCopy.otherOption, detail: ConsoleCopy.otherOptionDetail),
                          symbol: "square.and.pencil")
                }
                .buttonStyle(MPressStyle())
            }
            if !enabled {
                Text(ConsoleCopy.contestedChoice(agent: agent)).font(M.sans(13)).foregroundStyle(M.text3)
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
    }

    /// `symbol`：右边那枚图标，选项是「按下即定」的箭头，「其他」是「自己写」的笔。
    private func label(_ option: ConsolePlanOption, symbol: String = "chevron.forward") -> some View {
        let recommended = option.recommended == true
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: option.label).font(M.sans(15, weight: .semibold)).foregroundStyle(M.text)
                    if recommended {
                        Text(ConsoleCopy.recommended)
                            .font(M.sans(11, weight: .medium)).foregroundStyle(M.accentInk)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(M.accentTint, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                if let detail = option.detail, !detail.isEmpty {
                    Text(verbatim: detail).font(M.sans(13)).foregroundStyle(M.text3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(M.text4)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: M.minTarget, alignment: .leading)
        .overlay(shape.strokeBorder(M.border))
        .contentShape(shape)
    }
}

/// 自己写怎么处理这一项（「其他」）：就在卡片里写，交出去就算这一项处理过了。接着键盘时键同聊天的输入框：↩ 交出去，
/// ⇧↩ / ⌥↩ 换行，Esc 收起。
private struct MobileConsoleAnswerField: View {
    let id: ConsolePlanAnswers.ID
    let answers: ConsolePlanAnswers
    let onSubmit: @MainActor (String) async -> Bool
    @FocusState private var focused: Bool
    @Environment(\.consoleAgent) private var agent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            TextField(ConsoleCopy.otherOptionDetail, text: answers.text(id), axis: .vertical)
                .font(M.sans(16)).foregroundStyle(M.text)
                .lineLimit(2...6)
                .focused($focused)
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.isDisjoint(with: [.shift, .option]) else { return .ignored }
                    submit()
                    return .handled
                }
                .onKeyPress(.escape) {
                    answers.cancel(id)
                    return .handled
                }
            Text(ConsoleCopy.otherOptionHint(agent: agent)).font(M.sans(12.5)).foregroundStyle(M.text3)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                MBtn(title: String(localized: "取消"), kind: .secondary, height: M.minTarget) { answers.cancel(id) }
                    .fixedSize()
                MBtn(title: String(localized: "交给 \(agent)", comment: "计划卡片：提交自己写的答复"), height: M.minTarget,
                     disabled: !answers.canSubmit(id), action: submit)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(shape.strokeBorder(M.border))
        .contentShape(shape)
        .onTapGesture { focused = true }
        .modifier(ConsolePlanAnswerTracking(id: id, answers: answers, focused: $focused))
    }

    private func submit() {
        answers.submit(id, through: onSubmit)
    }
}

// MARK: - 权限确认

/// 工具权限确认。哪边先答算哪边。
struct MobileConsolePermission: View {
    let item: ConsoleChatItem
    let chat: ConsoleRemoteChat

    var body: some View {
        if let request = item.permission {
            if let verdict = item.verdict {
                HStack(spacing: 6) {
                    Image(systemName: verdict == "allow" ? "checkmark.shield" : verdict == "deny" ? "xmark.shield" : "shield")
                    Text(ConsoleCopy.permissionVerdict(verdict, tool: request.toolName))
                }
                .font(M.sans(13)).foregroundStyle(M.text3)
            } else {
                MobilePermissionCard(title: String(localized: "\(chat.agentName) 请求权限", comment: "Code 会话：等用户批准一次操作；参数是 Claude Code / Codex"),
                                     toolName: request.toolName, reason: request.description, detail: request.inputPreview ?? "",
                                     sessionScope: request.sessionScope, takesFeedback: request.takesFeedback == true) { answer in
                    Task { await chat.answerPermission(item: item, answer) }
                }
            }
        }
    }
}

/// 等用户点头的一张卡：谁要做什么，允许或拒绝。bot 的聊天和 Code 的会话同一张。
struct MobilePermissionCard: View {
    let title: String
    let toolName: String
    let reason: String
    let detail: String
    /// 「本会话都允许」会放行什么；nil = 没有这个按钮。
    var sessionScope: String?
    /// 拒绝时可以写意见（计划）。
    var takesFeedback = false
    let onAnswer: (AgentdApproval.Answer) -> Void
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield").foregroundStyle(M.warning)
                Text(verbatim: title).font(M.sans(15, weight: .semibold)).foregroundStyle(M.text)
                Spacer(minLength: 4)
                Text(verbatim: toolName).font(M.mono(12.5)).foregroundStyle(M.text2)
            }
            if !reason.isEmpty {
                Text(verbatim: reason).font(M.sans(14.5)).foregroundStyle(M.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !detail.isEmpty, detail != reason {
                Text(verbatim: detail)
                    .font(M.mono(12.5)).foregroundStyle(M.text2)
                    .lineLimit(12)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(M.border))
            }
            if takesFeedback {
                TextField(AgentSessionText.feedbackPlaceholder, text: $feedback, axis: .vertical)
                    .font(M.sans(16)).lineLimit(1...4)
                    .padding(.horizontal, 12)
                    .frame(minHeight: M.minTarget)
                    .background(M.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if let sessionScope {
                Text(verbatim: sessionScope).font(M.sans(12.5)).foregroundStyle(M.text3).fixedSize(horizontal: false, vertical: true)
                MBtn(title: AgentSessionText.allowForSession, kind: .secondary, full: true, height: M.minTarget) { onAnswer(.allowForSession) }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                MBtn(title: written == nil ? String(localized: "拒绝") : AgentSessionText.sendBack, kind: .secondary,
                     height: M.minTarget) { onAnswer(.deny(feedback: written)) }.fixedSize()
                MBtn(title: String(localized: "允许"), height: M.minTarget) { onAnswer(.allow) }.fixedSize()
            }
        }
        .padding(14)
        .background(M.card, in: RoundedRectangle(cornerRadius: MRadius.card, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: MRadius.card, style: .continuous).strokeBorder(M.warning.opacity(0.5)) }
    }

    private var written: String? {
        let text = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
