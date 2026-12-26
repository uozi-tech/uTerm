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
    let onEnd: () -> Void

    @State private var feeds = ChatFeedCache { (session: AgentdSession) in AgentdSessionFeed(session: session) }

    var body: some View {
        VStack(spacing: 0) {
            if !isReadOnly {
                header
                if case .ended(let reason?) = session.phase { disconnectedBanner(reason) }
            }
            conversation
            if !isReadOnly {
                backgroundNote
                composer
            }
        }
        .modifier(AgentdVisibility(id: session.id, isReadOnly: isReadOnly))
    }

    private var feed: AgentdSessionFeed {
        let feed = feeds.feed(for: session)
        feed.slotView = { [weak code] slot, session in
            AnyView(AgentdSessionSlot(slot: slot, session: session, onOpenTask: { code?.selectChat($0) }).padding(.vertical, 2))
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

    /// 停下来了，但它自己起的后台任务还在跑。
    @ViewBuilder private var backgroundNote: some View {
        if let count = session.auto?.background, count > 0, !session.isBusy {
            Label(AgentSessionText.waitingForBackground(count), systemImage: "clock")
                .font(.system(size: 11.5)).foregroundStyle(UD.text3)
                .padding(.bottom, 6)
        }
    }

    private var composer: some View {
        @Bindable var session = session
        return AgentdComposer(tool: session.tool, code: code, text: $session.draft, files: $session.draftFiles, problem: $session.problem, options: $session.options,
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
        AgentdComposer(tool: file.tool, code: code, text: $draft, files: $files, problem: $problem, options: $options,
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
    let tool: AgentHistoryTool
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let line = problem ?? AgentSessionText.mediaNote(files, tool: tool) {
                Text(line).font(UD.caption).foregroundStyle(problem == nil ? UD.text3 : UD.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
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
                    ConsolePendingAttachmentTile(url: file.previewURL) { files.removeAll { $0.id == file.id } }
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
                modelMenu
                if !isTask { approvalMenu }
            })
            .attachmentTray(files.isEmpty ? nil : tray)
            .modifier(ConsolePasteAttachments(isActive: isFocused) { add($0) })
    }

    private var models: [AgentdModel] { code.models(for: tool) }

    private var modelMenu: some View {
        UDDropdown(anchor: .leading) { open in
            UDComposerGhostLabel(open: open) {
                Text(verbatim: AgentSessionText.model(options, among: models))
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 190)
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

    private var approvalMenu: some View {
        UDDropdown(anchor: .leading) { open in
            UDComposerGhostLabel(open: open) {
                Text(options.isPlanning ? AgentSessionText.planMode : AgentSessionText.name(options.approvalMode))
                    .foregroundStyle(options.isPlanning ? UD.accent : options.approvalMode == .fullAccess ? UD.warning : UD.text2)
            }
        } content: {
            UDMenu(width: 200, items: tool.approvalModes.map { item in
                UDMenuItem(key: item.rawValue, label: AgentSessionText.name(item), active: options.approvalMode == item) {
                    options.approvalMode = item
                    onApproval(item)
                }
            } + planItems)
        }
        .fixedSize()
        .help(options.isPlanning ? AgentSessionText.planModeHint : String(localized: "审批方式", comment: "Code 会话输入框：哪些操作要先问"))
        .accessibilityLabel(Text("审批方式", comment: "Code 会话输入框：哪些操作要先问"))
    }

    private var planItems: [UDMenuItem] {
        guard code.takesTurnOptions || options.isPlanning else { return [] }
        return [UDMenuItem(label: "", isDivider: true),
                UDMenuItem(key: "plan", label: AgentSessionText.planMode, checked: options.isPlanning) { options.isPlanning.toggle() }]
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
                    .disabled(!session.canSteer || !isIdle)
                    .opacity(session.canSteer && isIdle ? 1 : 0.4)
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
    let onOpenTask: (UUID) -> Void

    var body: some View {
        switch slot {
        case .thinking:
            AgentThinkingIndicator().frame(maxWidth: .infinity, alignment: .leading)
        case .files(let id):
            AgentdFileChips(files: AgentdSessionFeed.files(id, in: session))
        case .queued(let id):
            AgentdQueuedActions(id: id, session: session)
        case .task(let id):
            if let child = session.tasks.first(where: { $0.task?.id == id }), let task = child.task {
                AgentdTaskCard(task: task, isWaiting: !child.approvals.isEmpty) { onOpenTask(child.id) }
            }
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
        return UDAgentApprovalCard(
            title: title,
            toolName: AgentSessionText.toolName(of: approval),
            reason: AgentSessionText.reason(of: approval),
            detail: owner.detail(of: approval),
            allowForSessionTitle: nil,
            onDeny: { owner.answer(approval.id, allow: false) },
            onAllow: { owner.answer(approval.id, allow: true) })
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
