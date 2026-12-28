import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers

/// Code 右边的一个会话：顶上一行（工具、标题、「⋯」），中间整段一个 Metal 文档，下面输入框。
struct AgentdSessionView: View {
    let session: AgentdSession
    let code: CodeTabModel
    /// 只看过程：没有顶栏和输入框（bot 右侧）。
    var isReadOnly = false
    /// 开在右侧面板里：顶栏换成返回和「在中间打开」，滚到哪、展开了哪些由面板留着。
    var panel: Panel?
    let onEnd: () -> Void

    struct Panel {
        let state: CodePanelItemState
        let onBack: () -> Void
        let onCenter: () -> Void
    }

    @Environment(\.controlActiveState) private var controlActiveState
    @State private var ownControl = AgentTranscriptMetalControl()
    @State private var feeds = ChatFeedCache { (session: AgentdSession) in AgentdSessionFeed(session: session) }

    var body: some View {
        VStack(spacing: 0) {
            if !isReadOnly {
                header
                if case .ended(let reason?) = session.phase { disconnectedBanner(reason) }
            }
            conversation
            if !isReadOnly {
                backgroundBar
                composer
            }
        }
        .modifier(AgentdVisibility(id: session.id, isReadOnly: isReadOnly))
        .modifier(AgentOverviewSeen(source: code, session: session, isVisible: !isReadOnly && controlActiveState != .inactive))
    }

    private var control: AgentTranscriptMetalControl { panel?.state.control ?? ownControl }
    private var actions: AgentRunActions { code.runActions(for: session, control: control) }

    private var feed: AgentdSessionFeed {
        let feed = (panel?.state.feeds ?? feeds).feed(for: session)
        feed.runActions = actions
        if let id = session.botID, let hub = code.bots?.runtime.hub(for: id) {
            feed.cards = { [weak hub] in hub?.planCards ?? [:] }
            feed.openCard = { [weak hub, weak code] in
                code?.selectBot(id)
                hub?.revealedCard = $0
            }
        }
        feed.slotView = { [weak feed] slot, session in
            guard let feed else { return AnyView(EmptyView()) }
            return AnyView(AgentdSessionSlot(slot: slot, session: session, feed: feed).padding(.vertical, 2)
                .environment(\.agentRunActions, feed.runActions))
        }
        return feed
    }

    @ViewBuilder private var conversation: some View {
        if session.turns.isEmpty, session.earlier.isEmpty, session.queued.isEmpty, session.queueing.isEmpty, session.approvals.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 28)).foregroundStyle(UD.text4)
                Text(verbatim: RemoteLocalWorkspaces.displayPath(session.directory, home: code.connection?.homeDirectory ?? LocalShellWorkspaces.home))
                    .font(UD.caption).foregroundStyle(UD.text3).lineLimit(1).truncationMode(.middle)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            AgentTranscriptMetalMessages(transcript: feed, style: .console, behavior: .chat(), control: control)
                .frame(maxHeight: .infinity)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let panel {
                CodePanelBackButton(action: panel.onBack)
            } else if let parent = code.chats.first(where: { $0.task == nil && session.task != nil && $0.tasks.contains { $0 === session } }) {
                // bot 派出的回到 bot 的聊天，不进它底下那个会话。
                Button { if let bot = parent.botID { code.selectBot(bot) } else { code.selectChat(parent.id) } } label: {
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
            if let panel { CodePanelCenterButton(action: panel.onCenter) } else { CodePanelToggle() }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: CodeTabLayout.headerHeight)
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

    /// 后台还有活在跑（`AgentBackgroundBar`）。
    private var backgroundBar: some View {
        AgentBackgroundBar(runs: feed.backgroundRuns, state: feed.process, updateWaits: code.updateWaits)
            .environment(\.agentRunActions, actions)
            .frame(maxWidth: ConsoleChatView.columnWidth + 8)
            .padding(.horizontal, 14)
            .padding(.top, 4)
    }

    private var composer: some View {
        @Bindable var session = session
        return AgentdComposer(place: session.modelPlace, code: code, text: $session.draft, files: $session.draftFiles, problem: $session.problem, options: $session.options,
                              isTask: session.task != nil,
                              canSend: session.canSend, canStop: session.phase == .running,
                              onApproval: { code.chatHost?.choseApproval($0, in: session) },
                              onSend: { session.sendDraft() },
                              onStop: { session.cancel() })
    }
}

/// 一份历史记录下面的输入框：说一句就接着这个会话往下聊，不用先点「继续」。
/// 换一份记录只把内容清掉，输入框接着用：整个重建要多占主线程约 10 毫秒，正好在点列表的那一下上。
struct AgentRecordComposer: View {
    let code: CodeTabModel
    let file: AgentHistorySessionFile

    @State private var draft = ""
    @State private var files: [AgentdDraftFile] = []
    @State private var hasChosenApproval = false
    @State private var problem: String?
    @State private var options = AgentdTurnOptions()
    /// 正在发的那一句是哪份记录的；换了记录就不等它了。
    @State private var sendingPath: String?

    var body: some View {
        AgentdComposer(place: place, code: code, text: $draft, files: $files, problem: $problem, options: $options,
                       canSend: sendingPath == nil, canStop: false, onApproval: rememberApproval, onSend: send, onStop: {})
            .task(id: file.path) {
                hasChosenApproval = false
                guard let host = code.chatHost, let directory = code.history?.resumeDirectory(for: file) else { return }
                let mode = await host.startingApproval(for: file.tool, in: directory)
                if !Task.isCancelled, !hasChosenApproval { options.approvalMode = mode }
            }
            .onChange(of: file.path) {
                draft = ""
                files = []
                problem = nil
                options = AgentdTurnOptions()
                sendingPath = nil
            }
    }

    /// 接着聊会用哪个：编码工具沿用这个会话自己的模型。
    private var place: AgentModelPlace {
        AgentModelPlace(tool: file.tool, directory: code.history?.resumeDirectory(for: file) ?? "", keptSession: file.sessionID)
    }

    private func rememberApproval(_ mode: AgentdApprovalMode) {
        hasChosenApproval = true
        guard let directory = code.history?.resumeDirectory(for: file) else { return }
        code.chatHost?.rememberApproval(mode, for: file.tool, in: directory)
    }

    private func send() {
        let (prompt, attached) = (draft, files)
        sendingPath = file.path
        Task {
            let isAccepted = await code.continueRecord(file, prompt: prompt, files: attached, options: options)
            // 等的这一会儿换到了别的记录：输入框里已经是那边的字。
            guard sendingPath == file.path else { return }
            if isAccepted { (draft, files) = ("", []) }
            sendingPath = nil
        }
    }
}

/// 输入框，工具栏里选模型和审批方式。
struct AgentdComposer: View {
    let place: AgentModelPlace
    let code: CodeTabModel
    @Binding var text: String
    @Binding var files: [AgentdDraftFile]
    @Binding var problem: String?
    @Binding var options: AgentdTurnOptions
    /// 派出的任务沿用派活时定的，只能换模型。
    var isTask = false
    let canSend: Bool
    let canStop: Bool
    /// 用户换了审批方式。
    var onApproval: (AgentdApprovalMode) -> Void = { _ in }
    let onSend: () -> Void
    let onStop: () -> Void
    @FocusState private var isFocused: Bool
    @State private var isDropTargeted = false
    private var tool: AgentHistoryTool { place.tool }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let line = problem ?? AgentSessionText.mediaNote(files, tool: tool) {
                Text(line).font(UD.caption).foregroundStyle(problem == nil ? UD.text3 : UD.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
            }
            let commands = AgentdCommand.suggestions(for: text, tool: tool)
            if !commands.isEmpty {
                HStack(spacing: 8) {
                    ForEach(commands, id: \.self) { command in UDButton(title: command, style: .secondary) { text = command } }
                }
            }
            field
        }
        .frame(maxWidth: ConsoleChatView.columnWidth + 8)
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity)
        .appKitDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in add([url]) }
                }
            }
            return true
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10).strokeBorder(UD.accentLine, lineWidth: 2).padding(6).allowsHitTesting(false)
            }
        }
    }

    private func add(_ urls: [URL]) {
        problem = files.add(urls, takesAttachments: code.takesAttachments)
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    private var tray: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(files) { file in
                    AppKitInlineHost { ConsolePendingAttachmentTile(url: file.previewURL) { files.removeAll { $0.id == file.id } } }
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private var isReady: Bool { !files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var field: some View {
        UDAgentComposer(
            text: $text,
            placeholder: String(localized: "给 \(tool.displayName) 发消息…", comment: "Code 会话输入框的占位；参数是 Claude Code / Codex"),
            fontSize: ConsoleChatView.textSize,
            canSend: canSend && isReady,
            canStop: canStop,
            focus: $isFocused,
            onSend: onSend,
            onStop: onStop,
            accessory: { EmptyView() },
            toolbar: {
                Button(action: pickFiles) { Image(systemName: "paperclip") }
                    .buttonStyle(UDComposerGhostIconStyle())
                    .udHelp(String(localized: "添加附件", comment: "控制台聊天：附件按钮"))
                AgentTurnMenus(place: place, code: code, options: $options, isTask: isTask, isBusy: canStop, onApproval: onApproval)
            })
            .attachmentTray(files.isEmpty ? nil : tray)
            .modifier(ConsolePasteAttachments(isActive: isFocused) { add($0) })
    }
}

/// 右边正显示着它：它的事不发系统通知（`AgentChatNotifier`）。bot 右侧的过程不算，bot 有自己的。
private struct AgentdVisibility: ViewModifier {
    let id: UUID
    let isReadOnly: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { report(id, true) }
            .onDisappear { report(id, false) }
            // 换一个会话时这个视图接着用。
            .onChange(of: id) { old, new in
                report(old, false)
                report(new, true)
            }
    }

    private func report(_ id: UUID, _ isVisible: Bool) {
        if !isReadOnly { AgentChatNotifier.shared.setVisible(id, isVisible) }
    }
}

/// 用户的话带着的附件：文件名一枚枚排在气泡下面。
struct AgentdFileChips: View {
    let files: [AgentdAttachment]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(files) { file in
                Label { Text(verbatim: file.name).lineLimit(1).truncationMode(.middle) } icon: {
                    Image(systemName: ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: file.name)) == ConsoleWire.AttachmentKind.image
                        ? "photo" : "doc.text")
                }
                .font(UD.caption).foregroundStyle(UD.text2)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(UD.border) }
                .help(file.name)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// 排着的一条下面那一行，说法同 bot 的聊天。
private struct AgentdQueuedActions: View {
    let id: String
    let session: AgentdSession

    var body: some View {
        // 任务的队 `agentd` 自己管，交出去的不能再动；还没交到的也不能。
        let isManaged = session.task == nil && !session.queueing.contains { $0.id == id }
        let isIdle = !session.steering.contains(id)
        HStack(spacing: 8) {
            Label(AgentSessionText.queued, systemImage: "clock").foregroundStyle(UD.text4)
            if isManaged {
                Button(ConsoleCopy.steerMessage) { session.steer(queued: id) }
                    .help(ConsoleCopy.steerHelp(agent: session.tool.displayName))
                    .disabled(!session.canSteer(queued: id) || !isIdle)
                    .opacity(session.canSteer(queued: id) && isIdle ? 1 : 0.4)
                Button(ConsoleCopy.interruptMessage) { session.cancel() }
                    .help(AgentSessionText.interruptHelp)
                    .disabled(session.phase != .running || !isIdle)
                    .opacity(session.phase == .running && isIdle ? 1 : 0.4)
                Button(ConsoleCopy.recallMessage) { session.withdraw(queued: id) }
                    .foregroundStyle(UD.text3)
                    .disabled(!isIdle)
            }
        }
        .buttonStyle(.udPlain)
        .font(.system(size: 10.5))
        .foregroundStyle(UD.accentInk)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// 嵌在会话里的：派出的任务、审批卡（和控制台同一张）、提问、「思考中」。
struct AgentdSessionSlot: View {
    let slot: AgentdSessionFeed.Slot
    let session: AgentdSession
    let feed: AgentdSessionFeed

    var body: some View {
        switch slot {
        case .live:
            AgentLiveRows(work: feed.liveWork, state: feed.process)
        case .files(let id):
            AgentdFileChips(files: AgentdSessionFeed.files(id, in: session))
        case .queued(let id):
            AgentdQueuedActions(id: id, session: session)
        case .plan:
            HStack(spacing: 10) {
                UDButton(title: AgentSessionText.startPlan, systemImage: "play") { session.startPlan() }
                Text("也可以直接说要改哪里", comment: "Code 会话：计划写好了，按钮旁边的说明").font(UD.caption).foregroundStyle(UD.text3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .approval(let ownerID, let id):
            if let owner = AgentdSessionFeed.owner(ownerID, in: session),
               let approval = owner.approvals.first(where: { $0.id == id }) {
                if case .question(let questions) = approval.kind {
                    AgentdQuestionCard(title: AgentSessionText.questionTitle(owner, in: session), questions: questions) { owner.answer(id, answers: $0) }
                } else {
                    card(approval, owner: owner)
                }
            }
        }
    }

    /// 在主会话里显示任务的审批时，说清楚是哪个任务要的。
    private func card(_ approval: AgentdApproval, owner: AgentdSession) -> some View {
        let title = AgentSessionText.title(of: approval, owner: owner, in: session)
        return AgentApprovalCard(
            title: title,
            toolName: AgentSessionText.toolName(of: approval),
            reason: AgentSessionText.reason(of: approval),
            detail: owner.detail(of: approval),
            sessionScope: AgentSessionText.sessionScope(of: approval, owner: owner),
            takesFeedback: AgentSessionText.takesFeedback(approval, tool: owner.tool)) { owner.answer(approval.id, $0) }
    }

}

/// 等用户批准的一张卡，Code 的会话和 bot 的聊天同一张。能放行一个会话的多一个按钮，计划能写了意见退回去。
struct AgentApprovalCard: View {
    let title: String
    let toolName: String
    let reason: String?
    let detail: String
    /// 「本会话都允许」会放行什么；nil = 没有这个按钮。
    var sessionScope: String?
    var takesFeedback = false
    let onAnswer: (AgentdApproval.Answer) -> Void

    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            UDAgentApprovalCard(
                title: title, toolName: toolName, reason: reason, note: sessionScope, detail: detail,
                allowForSessionTitle: AgentSessionText.allowForSession,
                onDeny: { onAnswer(.deny(feedback: written)) },
                onAllow: { onAnswer(.allow) },
                onAllowForSession: sessionScope == nil ? nil : { onAnswer(.allowForSession) })
            if takesFeedback {
                HStack(spacing: 8) {
                    UDTextField(placeholder: AgentSessionText.feedbackPlaceholder, text: $feedback)
                    UDButton(title: AgentSessionText.sendBack, style: .secondary) { onAnswer(.deny(feedback: written)) }
                        .disabled(written == nil)
                }
            }
        }
    }

    private var written: String? {
        let text = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// Agent 问的问题：每个选一个或几个答案，也可以自己写。
struct AgentdQuestionCard: View {
    let title: String
    let questions: [AgentdApproval.Question]
    let onAnswer: ([String: [String]]) -> Void

    @State private var draft = AgentdQuestionDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: "questionmark.bubble").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(UD.text2)
            ForEach(questions) { question in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: question.text).font(.system(size: 13, weight: .medium)).foregroundStyle(UD.text)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(question.options, id: \.label) { option(question, $0) }
                    UDTextField(placeholder: String(localized: "其他答案…", comment: "回答 Agent 的提问：自己写一个"),
                                text: Binding(get: { draft.written[question.id] ?? "" }, set: { draft.write($0, for: question) }))
                }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                UDButton(title: String(localized: "跳过", comment: "Code 会话：不回答 Agent 的问题"), style: .secondary) { onAnswer([:]) }
                UDButton(title: String(localized: "提交", comment: "Code 会话：把选的答案发给 Agent")) { onAnswer(draft.answers(to: questions)) }
                    .disabled(draft.answers(to: questions).count < questions.count)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(UD.border) }
    }

    private func option(_ question: AgentdApproval.Question, _ option: AgentdApproval.Question.Option) -> some View {
        let isSelected = draft.isSelected(option.label, for: question)
        let symbol = question.allowsMultiple ? (isSelected ? "checkmark.square.fill" : "square")
            : (isSelected ? "largecircle.fill.circle" : "circle")
        return Button { draft.choose(option.label, for: question) } label: {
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
}
