import SwiftUI
import UDesignKit

/// 过程展开了哪些：几步、子代理。不放在视图里：槽滚远了会拆掉，内容一刷新也不能收回去。
@MainActor
@Observable
final class AgentProcessState {
    private(set) var open: Set<String> = []
    /// 子代理那一组收起来的（一开始是展开的）。
    private(set) var closed: Set<String> = []

    func isOpen(_ id: String) -> Bool { open.contains(id) }
    func toggle(_ id: String) { if open.remove(id) == nil { open.insert(id) } }
    func isClosed(_ id: String) -> Bool { closed.contains(id) }
    func toggleClosed(_ id: String) { if closed.remove(id) == nil { closed.insert(id) } }
}

/// 点一个子代理能做什么。
struct AgentRunActions {
    /// 打开它的完整记录；没有记录为 nil。
    var record: @MainActor (AgentRun) -> (() -> Void)? = { _ in nil }
    /// 跳到它在等的那张审批卡。
    var reveal: @MainActor (_ slot: String) -> Void = { _ in }
    /// 点这一行就打开它（Mac 上开在右侧面板）；否则点一下就地展开。
    var opensRecord = false
}

extension EnvironmentValues {
    @Entry var agentRunActions = AgentRunActions()
}

/// 展开着的过程那几个槽；别的槽照旧由数据源给。
@MainActor
final class AgentProcessSlots: MarkdownDocumentSlotSource {
    weak var others: (any MarkdownDocumentSlotSource)?
    var state = AgentProcessState()
    var process: (String) -> AgentProcess? = { _ in nil }
    var record: (AgentToolCall) -> (() -> Void)? = { _ in nil }
    var actions: () -> AgentRunActions = { AgentRunActions() }
    private var seen: [String: (process: AgentProcess, version: Int)] = [:]

    func slotContent(_ id: String) -> AnyView? {
        guard id.hasPrefix(AgentProcess.slotPrefix) else { return others?.slotContent(id) }
        return process(id).map { AnyView(AgentProcessSteps(items: $0.items, state: state, record: record).environment(\.agentRunActions, actions())) }
    }

    func slotVersion(_ id: String) -> Int {
        guard id.hasPrefix(AgentProcess.slotPrefix) else { return others?.slotVersion(id) ?? 0 }
        return seen[id]?.version ?? 0
    }

    func slotReuseKey(_ id: String) -> String? { id.hasPrefix(AgentProcess.slotPrefix) ? nil : others?.slotReuseKey(id) }

    func version(of process: AgentProcess) -> Int {
        let last = seen[process.slotID]
        if let last, last.process == process { return last.version }
        let version = (last?.version ?? 0) + 1
        seen[process.slotID] = (process, version)
        return version
    }
}

// MARK: - 样子

private let style = AgentTranscriptStyle.platform

extension AgentRun.Status {
    var tint: Color {
        switch self {
        // 在跑的不抢眼；等用户的才用强调色。
        case .running: UD.text2
        case .waiting: UD.accentInk
        case .completed: UD.text3
        case .failed: UD.danger
        case .interrupted: AgentProcessColors.interrupted
        }
    }

    var label: String {
        switch self {
        case .running: String(localized: "运行中")
        case .waiting: String(localized: "等待审批", comment: "Code 任务：有操作等用户批准")
        case .completed: String(localized: "已完成")
        case .failed: String(localized: "失败")
        case .interrupted: String(localized: "已中断", comment: "Code 任务的状态：执行程序中途退出")
        }
    }
}

enum AgentProcessColors {
    /// 中断：语义色里的橙在浅色底上写小字看不清，深一档。
    static let interrupted = UD.dyn(.hex(0xE0A84A), .hex(0x8A5A00))
}

/// 行首的状态：转圈、等审批、做完、失败、中断。13 点。
struct AgentStatusIcon: View {
    let status: AgentRun.Status

    var body: some View {
        Group {
            switch status {
            // 减少动态效果时它自己停下，弧还在。
            case .running: SpinningArc(color: status.tint, size: 11, lineWidth: 1.6, trim: 0.7, duration: 0.9)
            case .waiting: Image(systemName: "hand.raised").foregroundStyle(status.tint)
            case .completed: Image(systemName: "checkmark").foregroundStyle(status.tint)
            case .failed: Image(systemName: "xmark").foregroundStyle(status.tint)
            case .interrupted: Image(systemName: "pause").foregroundStyle(status.tint)
            }
        }
        .font(.system(size: 10, weight: .semibold))
        .frame(width: 13, height: 13)
        .accessibilityLabel(Text(verbatim: status.label))
    }
}

/// 行尾的用时：在跑的每秒走一下，做完的是总共用了多久。
struct AgentElapsed: View {
    let start: Date?
    let end: Date?
    var size: CGFloat = 10

    var body: some View {
        if let start {
            if let end {
                text(end.timeIntervalSince(start))
            } else {
                TimelineView(.periodic(from: start, by: 1)) { text($0.date.timeIntervalSince(start)) }
            }
        }
    }

    private func text(_ duration: TimeInterval) -> some View {
        Text(verbatim: AgentProcessText.clock(max(duration, 0)))
            .font(style.font(size).monospacedDigit()).foregroundStyle(UD.text3).fixedSize()
    }
}

/// 一行：状态、名称、说明，用时靠右。整行一个按钮。
private struct AgentProcessLine: View {
    let status: AgentRun.Status
    let title: String
    var detail = ""
    var detailIsCode = false
    var detailTint: Color = UD.text2
    /// 失败标的一句（「退出码 1」）。
    var failure = ""
    var isStruck = false
    var start: Date?
    var end: Date?
    let height: CGFloat
    var isOpen: Bool?
    var hint: String?
    var action: (() -> Void)?

    var body: some View {
        if let action {
            Button(action: action) { line }
                .buttonStyle(.plain)
                .accessibilityHint(Text(verbatim: hint ?? ""))
                .accessibilityValue(isOpen.map { Text($0 ? "已展开" : "已收起") } ?? Text(verbatim: ""))
        } else {
            line
        }
    }

    private var line: some View {
        HStack(spacing: 7) {
            AgentStatusIcon(status: status)
            Text(verbatim: title).foregroundStyle(UD.text2).lineLimit(1).layoutPriority(1)
            if !detail.isEmpty {
                Text(verbatim: detail)
                    .font(detailIsCode ? .scaledSystem(size: 11.5 + style.textBump, design: .monospaced) : style.font(12))
                    .foregroundStyle(detailTint).strikethrough(isStruck).lineLimit(1).truncationMode(.tail)
            }
            if !failure.isEmpty { Text(verbatim: failure).foregroundStyle(UD.danger).lineLimit(1).layoutPriority(1) }
            if let isOpen {
                Image(systemName: isOpen ? "chevron.down" : "chevron.forward").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(UD.text4)
            }
            Spacer(minLength: 8)
            AgentElapsed(start: start, end: end)
        }
        .font(style.font(12))
        .frame(minHeight: height)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// 展开的内容左边一条细线，缩进进去。
private struct AgentIndented<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .padding(.leading, 12)
            .overlay(alignment: .leading) { Rectangle().fill(UD.border).frame(width: 1) }
            .padding(.leading, 5)
    }
}

/// 参数、输出：先给几行，长的点了才给全部。
struct AgentStepText: View {
    let id: String
    let text: AgentClippedText
    var isCode = true
    let state: AgentProcessState

    var body: some View {
        let preview = text.preview(lines: AgentTranscriptLimits.previewLines, characters: AgentTranscriptLimits.previewCharacters)
        let showsAll = preview.count >= text.text.count || state.isOpen(id)
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: showsAll ? text.text : preview)
                .font(isCode ? .scaledSystem(size: 11 + style.textBump, design: .monospaced) : style.font(12))
                .foregroundStyle(UD.text2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !showsAll {
                Button(AgentHistoryText.showAll(text.text.count)) { state.toggle(id) }
                    .buttonStyle(.plain).font(style.font(11)).foregroundStyle(UD.accentInk)
            } else if text.isClipped {
                Text(AgentHistoryText.clippedNote(text)).font(style.font(11)).foregroundStyle(UD.text3)
            }
        }
        .padding(.vertical, 5)
    }
}

// MARK: - 过程

/// 展开后的过程：每步一行，各自还能展开。太多的先给最后一段。
struct AgentProcessSteps: View {
    static let page = 80

    let items: [AgentTranscriptItem]
    let state: AgentProcessState
    var record: (AgentToolCall) -> (() -> Void)? = { _ in nil }

    private var earlierID: String { (items.first?.id ?? "") + ".earlier" }

    var body: some View {
        let hidden = state.isOpen(earlierID) ? 0 : max(0, items.count - Self.page)
        let shown = items.dropFirst(hidden)
        let runs = shown.compactMap { item -> AgentRun? in if case .toolCall(let call) = item.kind { call.run } else { nil } }
        AgentIndented {
            if hidden > 0 {
                Button(String(localized: "显示前面 \(hidden) 步", comment: "对话：展开的过程太长，先只给最后一段")) { state.toggle(earlierID) }
                    .buttonStyle(.plain).font(style.font(12)).foregroundStyle(UD.accentInk).frame(minHeight: style.stepHeight)
            }
            let firstRun = runs.count > 1 ? shown.first { if case .toolCall(let call) = $0.kind { call.run != nil } else { false } }?.id : nil
            ForEach(shown) { item in
                if item.id == firstRun {
                    Text(verbatim: AgentProcessText.overview(runs)).font(style.font(12)).foregroundStyle(UD.text2).frame(minHeight: style.stepHeight)
                }
                AgentStepRow(item: item, height: style.stepHeight, state: state, record: record)
            }
        }
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 一步：动作加具体的文件、命令。
struct AgentStepRow: View {
    let item: AgentTranscriptItem
    let height: CGFloat
    let state: AgentProcessState
    var record: (AgentToolCall) -> (() -> Void)? = { _ in nil }

    var body: some View {
        switch item.kind {
        case .toolCall(let call):
            if let run = call.run {
                AgentRunRow(run: run, height: height, state: state)
            } else {
                tool(call)
            }
        case .toolResult(let result):
            step(title: String(localized: "结果"), detail: result.content.firstLine, isCode: true, failed: result.isError ? AgentHistoryText.toolFailed : "") {
                AgentStepText(id: item.id + ".full", text: result.content, state: state)
            }
        case .thinking(let thinking):
            step(title: String(localized: "思考"), detail: thinking.firstLine) {
                AgentStepText(id: item.id + ".full", text: thinking, isCode: false, state: state)
            }
        case .assistantText(let text):
            Text(verbatim: AgentTranscriptMarkup.spoken(text))
                .font(style.font(12)).foregroundStyle(UD.text).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private func tool(_ call: AgentToolCall) -> some View {
        let shown = AgentToolPresentation(call)
        let result = call.result.flatMap { shown.showsResult($0) ? $0 : nil }
        let link = record(call)
        step(title: shown.verb, detail: shown.target, isCode: shown.targetIsCode,
             failed: item.hasFailed ? call.errorLabel ?? AgentHistoryText.toolFailed : "", isStruck: call.isSkipped,
             isRunning: call.isRunning, isExpandable: !shown.detail.isEmpty || result != nil || link != nil) {
            if let checklist = shown.checklist {
                ForEach(Array(checklist.enumerated()), id: \.offset) { _, step in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: AgentTranscriptArt(step: step).symbol).font(.system(size: 11))
                            .foregroundStyle(step.mark == .done ? UD.success : step.mark == .active ? UD.accentInk : UD.text4)
                        Text(verbatim: step.title).font(style.font(12)).foregroundStyle(step.mark == .done ? UD.text3 : UD.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
            } else if !shown.detail.isEmpty {
                AgentStepText(id: item.id + ".input", text: AgentClippedText(text: shown.kind == .shell ? "$ " + shown.detail : shown.detail, totalCount: 0),
                              isCode: shown.detailIsCode, state: state)
            }
            if let result { AgentStepText(id: item.id + ".full", text: result.content, state: state) }
            if let link { AgentRecordButton(action: link) }
        }
    }

    private func step(title: String, detail: String, isCode: Bool = false, failed: String = "", isStruck: Bool = false, isRunning: Bool = false,
                      isExpandable: Bool = true, @ViewBuilder content: @escaping () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let isOpen = isExpandable && state.isOpen(item.id)
            AgentProcessLine(status: isRunning ? .running : failed.isEmpty ? isStruck ? .interrupted : .completed : .failed, title: title,
                             detail: isOpen && !isCode ? "" : detail, detailIsCode: isCode, failure: failed, isStruck: isStruck,
                             start: item.timestamp, end: isRunning ? nil : item.endedAt ?? item.timestamp, height: height,
                             isOpen: isExpandable ? isOpen : nil, action: isExpandable ? { state.toggle(item.id) } : nil)
            if isOpen { AgentIndented(content: content) }
        }
    }
}

private struct AgentRecordButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(String(localized: "打开完整记录", comment: "对话：子代理展开后，看它的整份记录"), systemImage: "arrow.up.forward.square")
        }
        .buttonStyle(.plain).font(style.font(12)).foregroundStyle(UD.accentInk).frame(minHeight: style.innerStepHeight)
    }
}

// MARK: - 子代理

/// 一个子代理、任务或后台命令：状态、名称、当前步骤、用时；点开是派活的原话、里面的步骤、完整记录。
struct AgentRunRow: View {
    let run: AgentRun
    let height: CGFloat
    let state: AgentProcessState
    @Environment(\.agentRunActions) private var actions

    private var key: String { "run:" + run.id }

    var body: some View {
        let record = actions.record(run)
        let opens = actions.opensRecord ? record : nil
        let isExpandable = !run.prompt.isEmpty || !run.steps.isEmpty || record != nil && opens == nil
        let isOpen = isExpandable && state.isOpen(key)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                AgentProcessLine(status: run.status, title: run.name, detail: AgentProcessText.state(run),
                                 detailTint: run.status == .completed || run.status == .running ? UD.text3 : run.status.tint,
                                 start: run.startedAt, end: run.status.isActive ? nil : run.completedAt ?? run.startedAt, height: height,
                                 isOpen: isExpandable && run.approvalSlot == nil && opens == nil ? isOpen : nil,
                                 hint: opens != nil ? String(localized: "在右侧打开", comment: "对话：子代理、任务那一行点了做什么（读屏）；也是右键菜单里的一项")
                                     : run.approvalSlot == nil ? nil : String(localized: "跳到要你批准的那张卡片", comment: "对话：等审批的子代理，点一下做什么（读屏）"),
                                 action: opens ?? run.approvalSlot.map { slot in { actions.reveal(slot) } } ?? (isExpandable ? { state.toggle(key) } : nil))
                // 点这一行是去别处；想就地看它做了什么，点这个。
                if run.approvalSlot != nil || opens != nil, isExpandable {
                    Button { state.toggle(key) } label: {
                        Image(systemName: opens == nil ? "ellipsis" : isOpen ? "chevron.down" : "chevron.forward")
                            .font(.system(size: opens == nil ? 13 : 8.5, weight: .semibold)).frame(width: 22, height: height).contentShape(Rectangle())
                    }
                        .buttonStyle(.plain).foregroundStyle(UD.text3)
                        .accessibilityLabel(Text("显示过程", comment: "对话：子代理、任务那一行就地展开它做了什么（读屏）"))
                }
            }
            if isOpen {
                AgentIndented {
                    if !run.prompt.isEmpty {
                        AgentStepText(id: key + ".prompt", text: AgentClippedText(text: run.prompt, totalCount: 0), isCode: false, state: state)
                    }
                    if run.failedSteps > 0 {
                        Text(verbatim: AgentProcessText.failed(run.failedSteps)).font(style.font(12)).foregroundStyle(UD.danger).frame(minHeight: style.innerStepHeight)
                    }
                    ForEach(run.steps.suffix(AgentProcessSteps.page)) { AgentStepRow(item: $0, height: style.innerStepHeight, state: state) }
                    if let record, opens == nil { AgentRecordButton(action: record) }
                }
            }
        }
    }
}

/// 没有完整记录的子代理、后台命令：只有这些。拿不到的不写。
struct AgentRunDetail: View {
    let run: AgentRun
    let state: AgentProcessState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !run.prompt.isEmpty { AgentStepText(id: "detail.prompt", text: AgentClippedText(text: run.prompt, totalCount: 0), isCode: false, state: state) }
            if run.failedSteps > 0 { Text(verbatim: AgentProcessText.failed(run.failedSteps)).font(style.font(12)).foregroundStyle(UD.danger) }
            if !run.steps.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(run.steps.suffix(AgentProcessSteps.page)) { AgentStepRow(item: $0, height: style.innerStepHeight, state: state) }
                }
            }
            if !run.step.isEmpty, run.status == .running { Text(verbatim: run.step).font(style.font(12)).foregroundStyle(UD.text2) }
            if !run.summary.isEmpty { Text(verbatim: run.summary).font(style.font(12)).foregroundStyle(run.status == .failed ? UD.danger : UD.text2).textSelection(.enabled) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 进行中的那一轮正在做的：几个子代理（多于一个时上面有一句汇总）、命令、思考，各占一行。
struct AgentLiveRows: View {
    let work: AgentLiveWork
    let state: AgentProcessState
    @Environment(\.agentRunActions) private var actions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let commands = work.runs.filter { $0.kind == .command || $0.kind == .workflow }, agents = work.runs.filter { $0.kind != .command && $0.kind != .workflow }
            if agents.count > 1 {
                let isClosed = state.isClosed("runs")
                Button { state.toggleClosed("runs") } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: AgentProcessText.overview(agents)).foregroundStyle(UD.text2).lineLimit(1)
                        Image(systemName: isClosed ? "chevron.forward" : "chevron.down").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(UD.text3)
                        Spacer(minLength: 0)
                    }
                    .font(style.font(12)).frame(minHeight: style.foldHeight).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(Text(isClosed ? "已收起" : "已展开"))
                if !isClosed { AgentIndented { rows(agents) } }
            } else {
                rows(agents)
            }
            rows(commands)
            ForEach(work.steps) { step in
                if case .toolCall(let call) = step.item.kind {
                    let shown = AgentToolPresentation(call)
                    AgentProcessLine(status: step.approvalSlot == nil ? .running : .waiting, title: shown.verb, detail: shown.target, detailIsCode: shown.targetIsCode,
                                     start: step.item.timestamp, height: style.foldHeight, action: step.approvalSlot.map { slot in { actions.reveal(slot) } })
                }
            }
            if let retry = work.retry {
                AgentProcessLine(status: .running, title: AgentSessionText.retrying, detail: retry.text, detailTint: UD.warning, height: style.foldHeight)
            } else if let since = work.thinkingSince {
                AgentProcessLine(status: .running, title: String(localized: "思考"), start: since, height: style.foldHeight)
                    .accessibilityLabel(Text("Agent 正在思考"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rows(_ runs: [AgentRun]) -> some View {
        ForEach(runs) { AgentRunRow(run: $0, height: style.stepHeight, state: state) }
    }
}

/// 贴在输入框上面：后台还有子代理、命令或任务在跑，新的一轮进行时也在（`AgentdSession.backgroundRuns`）。只列出来、带过去，审批仍在审批卡上。
/// 独立的一块：不要它时去掉用它的那一行就行。
struct AgentBackgroundBar: View {
    let runs: [AgentRun]
    let state: AgentProcessState
    /// 新版的执行程序等着这些做完（`AgentdHost.isUpdateWaiting`）。
    var updateWaits = false

    var body: some View {
        if !runs.isEmpty {
            let isClosed = state.isClosed("bar")
            VStack(alignment: .leading, spacing: 0) {
                Button { state.toggleClosed("bar") } label: {
                    HStack(spacing: 7) {
                        AgentStatusIcon(status: ([.running, .waiting] as [AgentRun.Status]).first { status in runs.contains { $0.status == status } }
                            ?? runs.last?.status ?? .running)
                        Text(verbatim: AgentProcessText.background(runs)).foregroundStyle(UD.text).lineLimit(1)
                        Spacer(minLength: 8)
                        Image(systemName: isClosed ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(UD.text3)
                    }
                    .font(style.font(12)).frame(height: style.barHeight).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(Text(isClosed ? "已收起" : "已展开"))
                if !isClosed {
                    let rows = VStack(spacing: 0) { ForEach(runs) { AgentRunRow(run: $0, height: style.barRowHeight, state: state) } }
                    ViewThatFits(in: .vertical) {
                        rows
                        ScrollView { rows }
                    }
                    .frame(maxHeight: 220)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 4)
                }
                if updateWaits, runs.contains(where: \.status.isActive) {
                    Text("等后台任务完成后更新", comment: "后台任务条下面：App 更新过，执行程序等这些任务做完再换成新版本")
                        .font(style.font(11)).foregroundStyle(UD.text3)
                        .padding(.bottom, 8)
                }
            }
            .padding(.horizontal, 12)
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(UD.border) }
        }
    }
}
