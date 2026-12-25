import SwiftUI
import UDesignKit

/// Code 右边的一个会话：顶上一行（工具、标题、「⋯」），中间整段一个 Metal 文档，下面输入框。
struct AgentdSessionView: View {
    let session: AgentdSession
    let code: CodeTabModel
    /// 只看过程：没有顶栏和输入框（bot 右侧）。
    var isReadOnly = false
    let onEnd: () -> Void

    @State private var feeds = ChatFeedCache { (session: AgentdSession) in AgentdSessionFeed(session: session) }

    var body: some View {
        VStack(spacing: 0) {
            if !isReadOnly {
                header
                if case .ended(let reason?) = session.phase { disconnectedBanner(reason) }
            }
            conversation
            if !isReadOnly { composer }
        }
    }

    private var feed: AgentdSessionFeed {
        let feed = feeds.feed(for: session)
        feed.slotView = { [weak code] slot, session in
            AnyView(AgentdSessionSlot(slot: slot, session: session, onOpenTask: { code?.selectChat($0) }).padding(.vertical, 2))
        }
        return feed
    }

    @ViewBuilder private var conversation: some View {
        if session.turns.isEmpty, session.earlier.isEmpty, session.queued.isEmpty, session.approvals.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 28)).foregroundStyle(UD.text4)
                Text(verbatim: RemoteLocalWorkspaces.displayPath(session.directory, home: LocalShellWorkspaces.home))
                    .font(UD.caption).foregroundStyle(UD.text3).lineLimit(1).truncationMode(.middle)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            AgentTranscriptMetalMessages(transcript: feed, style: .console, behavior: .chat())
                .frame(maxHeight: .infinity)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let parent = code.chats.first(where: { $0.task == nil && session.task != nil && $0.tasks.contains { $0 === session } }) {
                Button { code.selectChat(parent.id) } label: {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.udPlain)
                .iconButtonHover(cornerRadius: 6)
                .help(AgentHistoryText.backToParent)
                .accessibilityLabel(Text(AgentHistoryText.backToParent))
            }
            AgentHistoryToolBadge(tool: session.tool, size: 15)
            Text(code.title(of: session))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(UD.text)
                .lineLimit(1)
            if let task = session.task {
                Text(verbatim: [AgentSessionText.status(task.status), task.branch].compactMap { $0 }.joined(separator: " · "))
                    .font(UD.caption).foregroundStyle(UD.text3).lineLimit(1).truncationMode(.middle)
                    .help(task.worktree ?? task.directory)
            }
            Spacer(minLength: 8)
            UDDropdown(anchor: .trailing) { _ in
                Image(systemName: "ellipsis")
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .iconButtonHover(cornerRadius: 6)
            } content: {
                UDMenu(width: 168, maxHeight: nil, items: [UDMenuItem(label: endTitle, danger: true, action: onEnd)])
            }
            .fixedSize()
            .help(String(localized: "更多"))
            .accessibilityLabel(Text("更多"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: AgentHistorySessionListMetrics.headerHeight)
    }

    private var endTitle: String {
        guard let task = session.task else { return AgentHistoryText.endSession }
        return task.status.isFinished ? AgentSessionText.removeTask : AgentSessionText.cancelTask
    }

    private func disconnectedBanner(_ reason: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 13)).foregroundStyle(UD.warning)
            Text(reason)
                .font(.system(size: 12.5)).foregroundStyle(UD.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            UDButton(title: String(localized: "重新连接"), systemImage: "arrow.clockwise") { Task { await code.reconnectChats() } }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }
    }

    private var composer: some View {
        @Bindable var session = session
        return AgentdComposer(tool: session.tool, code: code, text: $session.draft, model: $session.model,
                              approvalMode: session.task == nil ? $session.approvalMode : nil,
                              canSend: session.canSend, canStop: session.phase == .running,
                              onSend: { if session.send(session.draft) { session.draft = "" } },
                              onStop: { session.cancel() })
    }
}

/// 一份历史记录下面的输入框：说一句就接着这个会话往下聊，不用先点「继续」。
/// 换一份记录只把内容清掉，输入框接着用：整个重建要多占主线程约 10 毫秒，正好在点列表的那一下上。
struct AgentRecordComposer: View {
    let code: CodeTabModel
    let file: AgentHistorySessionFile

    @State private var draft = ""
    @State private var model: String?
    @State private var approvalMode = AgentdApprovalMode.ask
    /// 正在发的那一句是哪份记录的；换了记录就不等它了。
    @State private var sendingPath: String?

    var body: some View {
        AgentdComposer(tool: file.tool, code: code, text: $draft, model: $model, approvalMode: $approvalMode,
                       canSend: sendingPath == nil, canStop: false, onSend: send, onStop: {})
            .onChange(of: file.path) {
                draft = ""
                model = nil
                approvalMode = .ask
                sendingPath = nil
            }
    }

    private func send() {
        let prompt = draft
        sendingPath = file.path
        Task {
            let isAccepted = await code.continueRecord(file, prompt: prompt, model: model, approvalMode: approvalMode)
            // 等的这一会儿换到了别的记录：输入框里已经是那边的字。
            guard sendingPath == file.path else { return }
            if isAccepted { draft = "" }
            sendingPath = nil
        }
    }
}

/// 输入框，工具栏里选模型和审批方式。
struct AgentdComposer: View {
    let tool: AgentHistoryTool
    let code: CodeTabModel
    @Binding var text: String
    @Binding var model: String?
    /// 派出的任务沿用派活时定的，不能改，为 nil。
    let approvalMode: Binding<AgentdApprovalMode>?
    let canSend: Bool
    let canStop: Bool
    let onSend: () -> Void
    let onStop: () -> Void

    var body: some View {
        UDAgentComposer(
            text: $text,
            placeholder: String(localized: "给 \(tool.displayName) 发消息…", comment: "Code 会话输入框的占位；参数是 Claude Code / Codex"),
            fontSize: ConsoleChatView.textSize,
            canSend: canSend && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            canStop: canStop,
            onSend: onSend,
            onStop: onStop,
            accessory: { EmptyView() },
            toolbar: {
                modelMenu
                if let approvalMode { approvalMenu(approvalMode) }
            })
            .frame(maxWidth: ConsoleChatView.columnWidth + 8)
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity)
    }

    private var models: [AgentdModel] { code.models(for: tool) }

    private var modelMenu: some View {
        UDDropdown(anchor: .leading) { open in
            UDComposerGhostLabel(open: open) {
                Text(verbatim: model.map { id in models.first { $0.id == id }?.name ?? id } ?? defaultModel)
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 150)
            }
        } content: {
            UDMenu(width: 240, items: [UDMenuItem(key: "default", label: defaultModel, active: model == nil) { model = nil }]
                + models.map { item in UDMenuItem(key: item.id, label: item.name, active: model == item.id) { model = item.id } })
                .task { await code.loadModels(for: tool) }
        }
        .fixedSize()
        .help(String(localized: "模型"))
        .accessibilityLabel(Text("模型"))
    }

    private var defaultModel: String { String(localized: "默认模型", comment: "模型选择器：用编码工具自己的设置") }

    private func approvalMenu(_ mode: Binding<AgentdApprovalMode>) -> some View {
        UDDropdown(anchor: .leading) { open in
            UDComposerGhostLabel(open: open) {
                Text(AgentSessionText.name(mode.wrappedValue))
                    .foregroundStyle(mode.wrappedValue == .fullAccess ? UD.warning : UD.text2)
            }
        } content: {
            UDMenu(width: 180, items: AgentdApprovalMode.allCases.map { item in
                UDMenuItem(key: item.rawValue, label: AgentSessionText.name(item), active: mode.wrappedValue == item) {
                    mode.wrappedValue = item
                }
            })
        }
        .fixedSize()
        .help(String(localized: "审批方式", comment: "Code 会话输入框：哪些操作要先问"))
        .accessibilityLabel(Text("审批方式", comment: "Code 会话输入框：哪些操作要先问"))
    }
}

/// 嵌在会话里的：派出的任务、审批卡（和控制台同一张）、提问、「思考中」。
struct AgentdSessionSlot: View {
    let slot: AgentdSessionFeed.Slot
    let session: AgentdSession
    let onOpenTask: (UUID) -> Void

    var body: some View {
        switch slot {
        case .thinking:
            AgentThinkingIndicator().frame(maxWidth: .infinity, alignment: .leading)
        case .task(let id):
            if let child = session.tasks.first(where: { $0.task?.id == id }), let task = child.task {
                AgentdTaskCard(task: task, isWaiting: !child.approvals.isEmpty) { onOpenTask(child.id) }
            }
        case .approval(let ownerID, let id):
            if let owner = AgentdSessionFeed.owner(ownerID, in: session),
               let approval = owner.approvals.first(where: { $0.id == id }) {
                if case .question(let questions) = approval.kind {
                    AgentdQuestionCard(title: questionTitle(owner), questions: questions) { owner.answer(id, answers: $0) }
                } else {
                    card(approval, owner: owner)
                }
            }
        }
    }

    /// 在主会话里显示任务的审批时，说清楚是哪个任务要的。
    private func card(_ approval: AgentdApproval, owner: AgentdSession) -> some View {
        let isPlan = approval.kind == .plan
        let title: String = if owner !== session, let task = owner.task {
            isPlan ? String(localized: "任务「\(task.title)」写好了计划", comment: "Code 会话：派出的任务等用户批准计划")
                : String(localized: "任务「\(task.title)」请求权限", comment: "Code 会话：派出的任务等用户批准一次操作")
        } else {
            isPlan ? String(localized: "\(owner.tool.displayName) 写好了计划", comment: "Code 会话：等用户批准计划；参数是 Claude Code / Codex")
                : String(localized: "\(owner.tool.displayName) 请求权限", comment: "Code 会话：等用户批准一次操作；参数是 Claude Code / Codex")
        }
        let isDispatch = approval.toolName == AgentdApproval.outsideDirectoryTool
        return UDAgentApprovalCard(
            title: title,
            toolName: approval.toolName.isEmpty || isDispatch ? ""
                : AgentToolPresentation.label(AgentToolPresentation.kind(of: approval.toolName)),
            reason: isDispatch ? String(localized: "这个任务要在主会话的目录之外工作。", comment: "Code 会话：派出的任务开始前请用户确认目录")
                : approval.reason,
            detail: owner.detail(of: approval),
            allowForSessionTitle: nil,
            onDeny: { owner.answer(approval.id, allow: false) },
            onAllow: { owner.answer(approval.id, allow: true) })
    }

    private func questionTitle(_ owner: AgentdSession) -> String {
        if owner !== session, let task = owner.task {
            return String(localized: "任务「\(task.title)」有问题要问", comment: "Code 会话：派出的任务等用户回答")
        }
        return String(localized: "\(owner.tool.displayName) 有问题要问", comment: "Code 会话：等用户回答；参数是 Claude Code / Codex")
    }
}

/// 主会话里一个派出的任务：标题、用什么跑的、到哪一步了。点开看它的过程。
struct AgentdTaskCard: View {
    let task: AgentdTask
    let isWaiting: Bool
    let onOpen: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                AgentHistoryToolBadge(tool: task.tool, size: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: task.title).font(.system(size: 13, weight: .medium)).foregroundStyle(UD.text).lineLimit(1)
                    Text(verbatim: [task.tool.displayName, task.model, task.branch].compactMap { $0 }.joined(separator: " · "))
                        .font(UD.caption).foregroundStyle(UD.text3).lineLimit(1).truncationMode(.middle)
                    if let message = task.errorMessage, task.status == .failed {
                        Text(verbatim: message).font(UD.caption).foregroundStyle(UD.danger).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if task.status == .running, !isWaiting { ProgressView().controlSize(.small) }
                Text(isWaiting ? String(localized: "等待审批", comment: "Code 任务：有操作等用户批准") : AgentSessionText.status(task.status))
                    .font(UD.caption).foregroundStyle(statusColor).fixedSize()
                Image(systemName: "chevron.forward").font(.system(size: 10, weight: .semibold)).foregroundStyle(UD.text4)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovered ? UD.rowHover : Color.clear, in: shape)
            .overlay { shape.strokeBorder(UD.border) }
            .contentShape(shape)
        }
        .buttonStyle(.udPlain)
        .onHover { isHovered = $0 }
        .help(task.worktree ?? task.directory)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }

    private var statusColor: Color {
        if isWaiting { return UD.warning }
        switch task.status {
        case .completed: return UD.success
        case .failed, .interrupted: return UD.danger
        case .queued, .running, .cancelled: return UD.text3
        }
    }
}

/// Agent 问的问题：每个选一个或几个答案，也可以自己写。
struct AgentdQuestionCard: View {
    let title: String
    let questions: [AgentdApproval.Question]
    let onAnswer: ([String: [String]]) -> Void

    @State private var selected: [String: Set<String>] = [:]
    @State private var written: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: "questionmark.bubble").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(UD.text2)
            ForEach(questions) { question in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: question.text).font(.system(size: 13, weight: .medium)).foregroundStyle(UD.text)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(question.options, id: \.label) { option(question, $0) }
                    UDTextField(placeholder: String(localized: "其他答案…", comment: "回答 Agent 的提问：自己写一个"),
                                text: Binding(get: { written[question.id] ?? "" }, set: { write($0, for: question) }))
                }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                UDButton(title: String(localized: "跳过", comment: "Code 会话：不回答 Agent 的问题"), style: .secondary) { onAnswer([:]) }
                UDButton(title: String(localized: "提交", comment: "Code 会话：把选的答案发给 Agent")) { onAnswer(answers) }
                    .disabled(answers.count < questions.count)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(UD.border) }
    }

    private func option(_ question: AgentdApproval.Question, _ option: AgentdApproval.Question.Option) -> some View {
        let isSelected = selected[question.id]?.contains(option.label) == true
        let symbol = question.allowsMultiple ? (isSelected ? "checkmark.square.fill" : "square")
            : (isSelected ? "largecircle.fill.circle" : "circle")
        return Button { choose(option.label, for: question) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(isSelected ? UD.accentInk : UD.text4)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: option.label).font(.system(size: 13)).foregroundStyle(UD.text)
                    if let detail = option.detail, !detail.isEmpty {
                        Text(verbatim: detail).font(UD.caption).foregroundStyle(UD.text3)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func choose(_ label: String, for question: AgentdApproval.Question) {
        guard question.allowsMultiple else {
            selected[question.id] = [label]
            written[question.id] = nil
            return
        }
        selected[question.id, default: []].formSymmetricDifference([label])
    }

    /// 单选的自己写了就不算选了别的。
    private func write(_ text: String, for question: AgentdApproval.Question) {
        written[question.id] = text
        if !question.allowsMultiple, !text.isEmpty { selected[question.id] = nil }
    }

    private var answers: [String: [String]] {
        AgentdApproval.answers(to: questions, selected: selected, written: written)
    }
}
