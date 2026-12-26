import SwiftUI
import UDesignKit

/// 配对的 Mac 上一个不进终端的会话：顶栏、对话、输入区。对话和 Mac 上同一个数据源（`AgentdSessionFeed`），卡片和输入区同
/// bot 的聊天（`MobileConsoleView`）。
struct MobileAgentSessionView: View {
    let tab: ClaudeHistoryTab
    let session: AgentdSession
    let showsBack: Bool
    let isActive: Bool

    @Environment(\.codeExpandList) private var expandList
    @State private var feeds = ChatFeedCache { (session: AgentdSession) in AgentdSessionFeed(session: session) }
    @State private var composerFocused = false
    @State private var bottomSafeArea: CGFloat = 0
    @State private var isConfirmingEnd = false

    var body: some View {
        @Bindable var session = session
        VStack(spacing: 0) {
            header
            if case .ended(let reason?) = session.phase {
                MobileConsoleBanner(icon: "exclamationmark.triangle", tint: M.warning, text: reason,
                                    actionTitle: String(localized: "重新连接")) { Task { await tab.chatHost?.host.reconnect() } }
            }
            conversation
                .simultaneousGesture(TapGesture().onEnded { composerFocused = false }, isEnabled: composerFocused)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 4) {
                    if let count = session.auto?.background, count > 0, !session.isBusy {
                        Label(AgentSessionText.waitingForBackground(count), systemImage: "clock")
                            .font(M.sans(12.5)).foregroundStyle(M.text3)
                    }
                    MobileAgentComposer(tab: tab, tool: session.tool, text: $session.draft, files: $session.draftFiles, options: $session.options, isTask: session.task != nil,
                                        canSend: session.canSend, canStop: session.phase == .running, problem: $session.problem, focused: $composerFocused,
                                        onApproval: { tab.chatHost?.choseApproval($0, in: session) },
                                        onSend: { session.sendDraft() },
                                        onStop: { session.cancel() })
                        .padding(.horizontal, 10)
                        .modifier(MobileConsoleComposerDock(bottomSafeArea: bottomSafeArea))
                    }
                }
        }
        .background(M.surface)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeArea = $0 }
        .onChange(of: isActive) { _, active in if !active { composerFocused = false } }
        // 正看着它：它的事不发通知。没说过话的还没有编号。
        .onChange(of: isActive ? session.remoteID : nil, initial: true) { old, new in
            if let old { MobileConsoleNotifier.shared.setVisible(chat: old, false) }
            if let new { MobileConsoleNotifier.shared.setVisible(chat: new, true) }
        }
        .onDisappear { if let id = session.remoteID { MobileConsoleNotifier.shared.setVisible(chat: id, false) } }
        .task { await tab.prepareRecord(of: session) }
        .confirmationDialog(endTitle, isPresented: $isConfirmingEnd) {
            Button(endTitle, role: .destructive) { tab.endChat(session.id) }
        } message: {
            Text("它正在做的这一轮会停下。", comment: "手机上结束一个正在运行的 Code 会话之前的确认")
        }
    }

    private var feed: AgentdSessionFeed {
        let feed = feeds.feed(for: session)
        feed.slotView = { [weak tab] slot, session in
            AnyView(MobileAgentSessionSlot(slot: slot, session: session) { tab?.selectChat($0) }.padding(.vertical, 2))
        }
        return feed
    }

    @ViewBuilder private var conversation: some View {
        if session.turns.isEmpty, session.earlier.isEmpty, session.queued.isEmpty, session.queueing.isEmpty, session.approvals.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 30)).foregroundStyle(M.text4)
                Text(verbatim: AgentHistoryNewSessionPlaces.displayPath(session.directory, home: tab.connection.homeDirectory))
                    .font(M.sans(13)).foregroundStyle(M.text3).lineLimit(1).truncationMode(.middle)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            AgentTranscriptMetalMessages(transcript: feed, style: .transcript, behavior: MobileConsoleTranscript.behavior)
        }
    }

    // MARK: 顶栏

    private var header: some View {
        HStack(spacing: 6) {
            if let parent = tab.chatPlacement.parent(of: session) {
                backButton(AgentHistoryText.backToParent) { tab.selectChat(parent.id) }
            } else if let expandList {
                CodeExpandListButton(action: expandList)
            } else if showsBack {
                backButton(String(localized: "返回会话列表")) { tab.backToList() }
            }
            AgentHistoryToolBadge(tool: session.tool, size: 18)
                .padding(.leading, showsBack || expandList != nil ? 0 : 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(tab.title(of: session)).font(M.sans(16, weight: .semibold)).foregroundStyle(M.text).lineLimit(1)
                Text(verbatim: subtitle).font(M.sans(12.5)).foregroundStyle(M.text3).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            MMenu {
                Button(role: .destructive) {
                    if session.isBusy { isConfirmingEnd = true } else { tab.endChat(session.id) }
                } label: { Label(endTitle, systemImage: "xmark.circle") }
            } label: {
                MIcon(name: "ellipsis", size: 16, color: M.text2)
                    .frame(width: M.minTarget, height: M.minTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("更多"))
        }
        .padding(.trailing, 4)
        .codeDetailHeader()
    }

    private func backButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            MIcon(name: "back", size: 17, color: M.text2, weight: .semibold)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        .accessibilityLabel(Text(label))
    }

    private var subtitle: String {
        let place = AgentHistoryNewSessionPlaces.displayPath(session.directory, home: tab.connection.homeDirectory)
        guard let task = session.task else { return place }
        return [AgentSessionText.status(task.status), task.branch ?? place].joined(separator: " · ")
    }

    private var endTitle: String {
        guard let task = session.task else { return AgentHistoryText.endSession }
        return task.status.isFinished ? AgentSessionText.removeTask : AgentSessionText.cancelTask
    }
}

/// 一份记录下面的输入框：说一句就接着往下聊。
struct MobileAgentRecordComposer: View {
    let tab: ClaudeHistoryTab
    let file: AgentHistorySessionFile

    @State private var draft = ""
    @State private var files: [AgentdDraftFile] = []
    @State private var options = AgentdTurnOptions()
    @State private var isSending = false
    @State private var hasChosenApproval = false
    @State private var problem: String?
    @State private var focused = false

    var body: some View {
        MobileAgentComposer(tab: tab, tool: file.tool, text: $draft, files: $files, options: $options,
                            canSend: !isSending, canStop: false, problem: $problem, focused: $focused, onApproval: rememberApproval, onSend: send, onStop: {})
            .task(id: file.path) {
                hasChosenApproval = false
                guard let host = tab.chatHost, let directory else { return }
                let mode = await host.startingApproval(for: file.tool, in: directory)
                if !Task.isCancelled, !hasChosenApproval { options.approvalMode = mode }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            .confirmsSessionUse(tab.usePrompt)
    }

    private var directory: String? { tab.connection.history?.resumeDirectory(for: file) }

    private func rememberApproval(_ mode: AgentdApprovalMode) {
        hasChosenApproval = true
        if let directory { tab.chatHost?.rememberApproval(mode, for: file.tool, in: directory) }
    }

    private func send() {
        let (prompt, attached) = (draft, files)
        isSending = true
        problem = nil
        Task {
            do {
                try await tab.continueRecord(file, prompt: prompt, files: attached, options: options)
                (draft, files) = ("", [])
            } catch is CancellationError {} catch { problem = AgentSessionText.message(for: error) }
            isSending = false
        }
    }
}

/// 输入区：一格字，下面选模型、审批方式，右边发送或停止。
struct MobileAgentComposer: View {
    let tab: ClaudeHistoryTab
    let tool: AgentHistoryTool
    @Binding var text: String
    @Binding var files: [AgentdDraftFile]
    @Binding var options: AgentdTurnOptions
    /// 派出的任务沿用派活时定的，只能换模型。
    var isTask = false
    let canSend: Bool
    let canStop: Bool
    @Binding var problem: String?
    @Binding var focused: Bool
    /// 用户换了审批方式。
    var onApproval: (AgentdApprovalMode) -> Void = { _ in }
    let onSend: () -> Void
    let onStop: () -> Void

    @State private var picker = MobileAttachmentPicker()

    private var isReady: Bool { canSend && (!files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
    private var models: [AgentdModel] { tab.chatHost?.host.models[tool] ?? [] }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MRadius.concentric(34 / 2, inset: 8), style: .continuous)
        let placeholder = String(localized: "给 \(tool.displayName) 发消息…", comment: "Code 会话输入框的占位；参数是 Claude Code / Codex")
        VStack(alignment: .leading, spacing: 6) {
            if let line = problem ?? AgentSessionText.mediaNote(files, tool: tool) {
                Label(line, systemImage: "exclamationmark.triangle").font(M.sans(12.5)).foregroundStyle(M.warning).padding(.leading, 10)
            }
            VStack(alignment: .leading, spacing: 2) {
                if !files.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(files) { file in
                                MobileAgentPendingFile(file: file) { files.removeAll { $0.id == file.id } }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                    }
                    .scrollIndicators(.never)
                }
                MComposerField(placeholder: placeholder, text: $text, isFocused: $focused, accessibilityName: placeholder,
                               onReturn: { if isReady { onSend() } }, onEscape: { focused = false })
                    .background { MobileConsolePasteHook { picker.addPasted($0) } }
                    .padding(.horizontal, 16).padding(.top, 13).padding(.bottom, 4)
                HStack(spacing: 2) {
                    MobileAttachmentMenu(picker: picker) { text += $0; focused = true }
                    modelMenu
                    if !isTask { approvalMenu }
                    Spacer(minLength: 4)
                    // 没字可发、正在跑：停止。写了字的任务照样能发（排在这一轮后面）。
                    let stops = canStop && !isReady
                    Button(action: stops ? onStop : onSend) {
                        Image(systemName: stops ? "stop.fill" : "arrow.up")
                            .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background { Circle().fill(stops || isReady ? M.accent : M.text4.opacity(0.5)) }
                            .frame(width: M.minTarget, height: M.minTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(MPressStyle())
                    .disabled(!stops && !isReady)
                    .accessibilityLabel(stops ? Text("停止") : Text("发送"))
                }
                .padding(.leading, 6).padding(.trailing, 3).padding(.bottom, 3)
            }
            .mComposerSurface(shape)
            .contentShape(shape)
            .onTapGesture { if !focused { focused = true } }
        }
        .modifier(MobileAttachmentPicking(picker: picker, onFile: add, onProblem: { problem = $0 }))
        .task(id: tool) { await tab.chatHost?.host.loadModels(for: tool) }
    }

    private func add(_ file: RemoteConsoleRequest.File) {
        if tab.chatHost?.host.takesAttachments == false {
            problem = AgentSessionText.message(for: AgentdWire.Failure.lacksAttachments)
        } else if files.count >= AgentdDraftFile.maxFiles {
            problem = AgentdAttachmentError(name: file.name, refusal: .tooMany).errorDescription
        } else {
            problem = nil
            files.append(.init(name: file.name, content: .data(file.data)))
        }
    }

    private var takesTurnOptions: Bool { tab.chatHost?.host.takesTurnOptions == true }

    private var modelMenu: some View {
        let name = AgentSessionText.model(options, among: models)
        let efforts = isTask || !takesTurnOptions ? [] : models.efforts(of: options.model)
        return MMenu {
            Picker(selection: Binding { options.model } set: { options.choose($0, from: models) }) {
                Text("默认模型", comment: "模型选择器：用编码工具自己的设置").tag(String?.none)
                ForEach(models) { Text(verbatim: $0.name).tag(String?.some($0.id)) }
            } label: { Text("模型") }
            .pickerStyle(.inline)
            // 能选哪几档由模型定。
            if !efforts.isEmpty {
                Picker(selection: $options.effort) {
                    Text(AgentSessionText.defaultEffort).tag(String?.none)
                    ForEach(efforts, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
                } label: { Text("推理强度", comment: "Code 会话：模型想多久") }
                .pickerStyle(.menu)
            }
        } label: { menuLabel(name, color: M.text2) }
            .accessibilityLabel(Text("模型"))
            .accessibilityValue(Text(verbatim: name))
    }

    private var approvalMenu: some View {
        let name = options.isPlanning ? AgentSessionText.planMode : AgentSessionText.name(options.approvalMode)
        return MMenu {
            Picker(selection: Binding { options.approvalMode } set: { options.approvalMode = $0; onApproval($0) }) {
                ForEach(tool.approvalModes, id: \.self) { Text(AgentSessionText.name($0)).tag($0) }
            } label: { Text("审批方式", comment: "Code 会话输入框：哪些操作要先问") }
            .pickerStyle(.inline)
            if takesTurnOptions || options.isPlanning {
                Toggle(isOn: $options.isPlanning) {
                    Text(AgentSessionText.planMode)
                    Text(AgentSessionText.planModeHint)
                }
            }
        } label: { menuLabel(name, color: options.isPlanning ? M.accent : options.approvalMode == .fullAccess ? M.warning : M.text2) }
            .accessibilityLabel(Text("审批方式", comment: "Code 会话输入框：哪些操作要先问"))
            .accessibilityValue(Text(name))
    }

    private func menuLabel(_ text: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: text).font(M.sans(13.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .frame(maxWidth: 150, minHeight: M.minTarget)
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Rectangle())
    }
}

/// 嵌在会话里的：派出的任务、审批、提问、「思考中」。
private struct MobileAgentSessionSlot: View {
    let slot: AgentdSessionFeed.Slot
    let session: AgentdSession
    let onOpenTask: (UUID) -> Void

    var body: some View {
        switch slot {
        case .plan:
            MBtn(title: AgentSessionText.startPlan, icon: "play", kind: .tinted, height: 40) { session.startPlan() }
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
        case .thinking:
            MAgentThinkingIndicator().frame(maxWidth: .infinity, alignment: .leading)
        case .files(let id):
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(AgentdSessionFeed.files(id, in: session)) { file in
                    Label { Text(verbatim: file.name).lineLimit(1).truncationMode(.middle) } icon: {
                        Image(systemName: ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: file.name)) == ConsoleWire.AttachmentKind.image
                            ? "photo" : "doc")
                    }
                    .font(M.sans(12.5)).foregroundStyle(M.text2)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(M.border) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .queued(let id):
            MobileAgentQueuedActions(id: id, session: session)
        case .task(let id):
            if let child = session.tasks.first(where: { $0.task?.id == id }), let task = child.task {
                MobileAgentTaskCard(task: task, isWaiting: !child.approvals.isEmpty) { onOpenTask(child.id) }
            }
        case .approval(let ownerID, let id):
            if let owner = AgentdSessionFeed.owner(ownerID, in: session), let approval = owner.approvals.first(where: { $0.id == id }) {
                if case .question(let questions) = approval.kind {
                    MobileAgentQuestionCard(title: AgentSessionText.questionTitle(owner, in: session), questions: questions) {
                        owner.answer(id, answers: $0)
                    }
                } else {
                    MobilePermissionCard(title: AgentSessionText.title(of: approval, owner: owner, in: session),
                                         toolName: AgentSessionText.toolName(of: approval),
                                         reason: AgentSessionText.reason(of: approval) ?? "", detail: owner.detail(of: approval)) {
                        owner.answer(id, allow: $0)
                    }
                }
            }
        }
    }
}

private struct MobileAgentTaskCard: View {
    let task: AgentdTask
    let isWaiting: Bool
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                AgentHistoryToolBadge(tool: task.tool, size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: task.title).font(M.sans(15, weight: .medium)).foregroundStyle(M.text).lineLimit(1)
                    Text(verbatim: [task.tool.displayName, task.model].compactMap { $0 }.joined(separator: " · "))
                        .font(M.sans(12.5)).foregroundStyle(M.text3).lineLimit(1).truncationMode(.middle)
                    if let message = task.errorMessage, task.status == .failed {
                        Text(verbatim: message).font(M.sans(12.5)).foregroundStyle(M.danger).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if task.status == .running, !isWaiting { ProgressView() }
                Text(isWaiting ? String(localized: "等待审批", comment: "Code 任务：有操作等用户批准") : AgentSessionText.status(task.status))
                    .font(M.sans(12.5)).foregroundStyle(statusColor).fixedSize()
                Image(systemName: "chevron.forward").font(.system(size: 11, weight: .semibold)).foregroundStyle(M.text4)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, minHeight: M.minTarget, alignment: .leading)
            .overlay { RoundedRectangle(cornerRadius: MRadius.card, style: .continuous).strokeBorder(M.border) }
            .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
    }

    private var statusColor: Color {
        if isWaiting { return M.warning }
        switch task.status {
        case .completed: return M.success
        case .failed, .interrupted: return M.danger
        case .queued, .running, .cancelled: return M.text3
        }
    }
}

private struct MobileAgentQuestionCard: View {
    let title: String
    let questions: [AgentdApproval.Question]
    let onAnswer: ([String: [String]]) -> Void
    @State private var draft = AgentdQuestionDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(title, systemImage: "questionmark.bubble").font(M.sans(13, weight: .semibold)).foregroundStyle(M.text2)
            ForEach(questions) { question in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: question.text).font(M.sans(15, weight: .medium)).foregroundStyle(M.text)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(question.options, id: \.label) { option(question, $0) }
                    TextField(String(localized: "其他答案…", comment: "回答 Agent 的提问：自己写一个"),
                              text: Binding(get: { draft.written[question.id] ?? "" }, set: { draft.write($0, for: question) }), axis: .vertical)
                        .font(M.sans(16)).lineLimit(1...4)
                        .padding(.horizontal, 12)
                        .frame(minHeight: M.minTarget)
                        .background(M.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                MBtn(title: String(localized: "跳过", comment: "Code 会话：不回答 Agent 的问题"), kind: .secondary, height: M.minTarget) { onAnswer([:]) }
                    .fixedSize()
                let answers = draft.answers(to: questions)
                MBtn(title: String(localized: "提交", comment: "Code 会话：把选的答案发给 Agent"), height: M.minTarget,
                     disabled: answers.count < questions.count) { onAnswer(answers) }
                    .fixedSize()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay { RoundedRectangle(cornerRadius: MRadius.card, style: .continuous).strokeBorder(M.border) }
    }

    private func option(_ question: AgentdApproval.Question, _ option: AgentdApproval.Question.Option) -> some View {
        let isSelected = draft.isSelected(option.label, for: question)
        let symbol = question.allowsMultiple ? (isSelected ? "checkmark.square.fill" : "square")
            : (isSelected ? "largecircle.fill.circle" : "circle")
        return Button { draft.choose(option.label, for: question) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(isSelected ? M.accentInk : M.text4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: option.label).font(M.sans(15)).foregroundStyle(M.text)
                    if let detail = option.detail, !detail.isEmpty {
                        Text(verbatim: detail).font(M.sans(13)).foregroundStyle(M.text3)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(minHeight: M.minTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// 列表里一个还没有记录行的会话，或者派出的任务（缩进在主会话下面，行尾写状态）。
struct MobileAgentSessionRow: View {
    let tab: ClaudeHistoryTab
    let session: AgentdSession
    let showsTool: Bool

    var body: some View {
        Button { tab.selectChat(session.id) } label: {
            AgentHistoryTitleRow(title: tab.title(of: session), tool: showsTool ? session.tool : nil,
                                 isSelected: tab.selectedChatID == session.id,
                                 indicator: AgentHistoryRunIndicator(session.runStatus), detail: session.tool.displayName) {
                if let task = session.task, session.approvals.isEmpty, task.status != .running {
                    Text(AgentSessionText.status(task.status)).font(M.sans(12.5)).foregroundStyle(M.text3).lineLimit(1).fixedSize()
                }
            }
            .padding(.leading, session.task == nil ? 0 : 18)
        }
        .buttonStyle(MPressStyle())
        .modifier(ClaudeHistoryRowMenu(pins: nil, file: nil, isRunning: true) { tab.endChat(session.id) })
    }
}

/// 输入区里待发的一个附件，画法同 bot 的。
private struct MobileAgentPendingFile: View {
    let file: AgentdDraftFile
    let onRemove: () -> Void
    @State private var thumbnail: UIImage?

    private var pending: MobileConsolePendingFile {
        var data = Data()
        if case .data(let bytes) = file.content { data = bytes }
        return MobileConsolePendingFile(file: .init(name: file.name, data: data), thumbnail: thumbnail)
    }

    var body: some View {
        MobileConsolePendingTile(pending: pending, onRemove: onRemove)
            .task {
                guard pending.isImage, case .data(let data) = file.content else { return }
                thumbnail = await MobileConsolePendingFile.thumbnail(data)
            }
    }
}

/// 排着的一条下面那一行，说法同 bot 的聊天。
private struct MobileAgentQueuedActions: View {
    let id: String
    let session: AgentdSession

    var body: some View {
        // 任务的队 `agentd` 自己管，交出去的不能再动；还没交到的也不能。
        let isManaged = session.task == nil && !session.queueing.contains { $0.id == id }
        let isIdle = !session.steering.contains(id)
        HStack(spacing: 14) {
            Label(AgentSessionText.queued, systemImage: "clock").font(M.sans(12)).foregroundStyle(M.text4)
            if isManaged {
                Button(ConsoleCopy.steerMessage) { session.steer(queued: id) }
                    .accessibilityHint(ConsoleCopy.steerHelp(agent: session.tool.displayName))
                    .disabled(!session.canSteer || !isIdle)
                    .opacity(session.canSteer && isIdle ? 1 : 0.4)
                Button(ConsoleCopy.interruptMessage) { session.cancel() }
                    .accessibilityHint(AgentSessionText.interruptHelp)
                    .disabled(session.phase != .running || !isIdle)
                    .opacity(session.phase == .running && isIdle ? 1 : 0.4)
                Button(ConsoleCopy.recallMessage) { session.withdraw(queued: id) }
                    .disabled(!isIdle)
            }
        }
        .font(M.sans(13, weight: .medium)).foregroundStyle(M.accentInk)
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
