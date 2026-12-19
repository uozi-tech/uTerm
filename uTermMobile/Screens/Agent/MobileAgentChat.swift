import AgentKit
import SwiftUI
import SwiftData

/// 可嵌入的 Agent 聊天面板：用于终端连接页的「Agent 模式」（对齐 macOS 终端窗口的
/// 终端 ⇄ Agent 切换，即 `TerminalAgentView`）。
///
/// 编排与 macOS 是同一份代码，这里只有 iOS 的画法：
/// - 状态机：`AssistantModel`（流式 Markdown + `run_command` 工具调用 + 审批 / 工具循环 +
///   待发队列 + 停止 + 会话落库），由外部（`TermTab`）持有，「终端 / Agent」来回切换时保活。
/// - 接线：`AssistantBindingModifier`（providers / 活动 provider）+ `agentSession`
///   （落库 + 审批档位），与 macOS 工作区 / 终端窗口同一组 modifier。
/// - 输入区的行为：`AgentComposerSupport`（模型菜单、思考深度、排队、停止、上下文附加）。
/// - 命令执行：共享后端 `WorkspaceCommandExecutorFactory`——每条命令独立开一条一次性
///   SSH exec 连接，结果折回卡片、Agent 据此续轮。
/// - 对话区：整段对话画成一个 Metal 文档（`AgentTranscriptMetalMessages` + 共享的 `AgentChatFeed`，同 Mac 的两个 Agent
///   界面），几条消息的字能一起选；待确认 / 运行中的命令（`MToolCall`）与「思考中」是嵌在文档里的槽。跟随末尾、「有新消息」
///   归文档的协调器。
struct MobileAgentChat: View {
    /// 由所属终端会话持有，跨模式切换保活对话历史。
    @Bindable var model: AssistantModel
    /// 当前会话连接的目标主机：用于构造 `run_command` 的 SSH 执行器。
    let host: ServerProfile
    /// Agent 的在途驱动 Task 集（由 `TermTab` 持有）：会话关闭时统一取消，见 `TermTab.agentTasks`。
    let tasks: MAgentTaskBag
    /// 该会话是否为「当前激活且处于 Agent 模式」。
    var isActive: Bool = true
    /// 当前主机描述（如「web-01（root@10.0.0.1:22）」）。
    var serverContext: String? = nil
    /// 测试注入的那一份对话文档；App 里由视图自己建。
    var chatFeed: AgentChatFeed?

    @Environment(\.modelContext) private var context
    @Environment(\.mAccent) private var accent
    /// 工具执行器的工厂注入口（默认 `.live` —— 真 SSH 执行器）。
    @Environment(\.agentCommandExecutorFactory) private var executorFactory
    @Query(sort: [SortDescriptor(\AIProvider.sortOrder)]) private var providers: [AIProvider]
    // 会话历史下拉只列最近 `ChatSessionQueries.recentLimit` 条（与 macOS 的
    // `AssistantView` / `TerminalAgentView` 同一个描述符）。`TerminalScreen` 给**每个终端 tab**
    // 都挂了一份 `MobileAgentChat`，无 `fetchLimit` 的话开 n 个标签就是 n 份全表。
    @Query(ChatSessionQueries.recent) private var sessions: [ChatSession]

    @State private var addingProvider = false
    @State private var managingProviders = false
    @State private var feeds = AgentChatFeedCache()
    @State private var sendCount = 0
    /// 活动 provider 的持久化选择（与 macOS 共用 key，可经 iCloud KVS 同步）。
    @AppStorage(DefaultsKey.activeProviderID) private var activeProviderIDString = ""
    /// 「自然语言 → 执行」信任档位（与 macOS 共用 key，可经 iCloud KVS 同步）。
    @AppStorage(DefaultsKey.agentSafety) private var safety: AgentSafety = .readAuto

    private var ctx: String { serverContext ?? "" }

    var body: some View {
        Group {
            if providers.isEmpty {
                MEmptyState(icon: "spark", title: String(localized: "配置模型服务"),
                            message: String(localized: "添加 Anthropic 或 OpenAI 兼容服务，即可让 Agent 协助你操作这台主机。"),
                            actionTitle: String(localized: "添加模型服务"), action: { addingProvider = true })
                    .frame(maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    contextBar
                    messageList
                        // 输入区挂成底部 bar：随键盘上浮，消息从它下面滚过（iOS 26 有边缘虚化）。
                        .mAgentBottomBar { bottomBar }
                }
                .background { commandReturnShortcut }
            }
        }
        // 与终端同一个工作面（Agent 与终端在同一条会话标签栏下切换，底色不跳）。
        .background(M.surface, ignoresSafeAreaEdges: .mSessionBody)
        .modifier(AssistantBindingModifier(assistant: model, providers: providers,
                                           activeProviderIDString: activeProviderIDString))
        .agentSession(model, safety: safety)
        .onAppear(perform: configureExecutor)
        .sensoryFeedback(.impact(weight: .light), trigger: sendCount)
        .sheet(isPresented: $addingProvider) {
            NewProviderSheet { activeProviderIDString = $0.id.uuidString }.mSheetContentMargins(.form)
        }
        .sheet(isPresented: $managingProviders) { ProvidersScreen(showsDone: true).mSheetContentMargins(.form) }
    }

    /// 执行器一次性构造（host 固定不变）：缺失则状态机不暴露工具，退化为纯文本对话。
    private func configureExecutor() {
        if model.executor == nil {
            model.executor = executorFactory.make(host, context.container)
        }
    }

    // MARK: - 上下文条

    /// 主机 · 会话历史 · 新对话（对齐 macOS `TerminalAgentView` 的上下文条）。
    /// 模型 / 思考深度 / 审批档位都在输入区，不在这里。
    private var contextBar: some View {
        HStack(spacing: 4) {
            Image(systemName: "sparkles").font(.system(size: 12)).foregroundStyle(accent)
            Text(model.currentSession?.title.isEmpty == false ? model.sessionTitle : host.name)
                .font(M.sans(13, weight: .medium)).foregroundStyle(M.text2)
                .lineLimit(1)
                .padding(.leading, 4)
            Spacer(minLength: 6)

            MMenu {
                if sessions.isEmpty {
                    Text("还没有对话")
                } else {
                    ForEach(sessions) { session in
                        Button { model.load(session) } label: {
                            if model.currentSession?.id == session.id {
                                Label(session.displayTitle, systemImage: "checkmark")
                            } else {
                                Text(session.displayTitle)
                            }
                        }
                    }
                }
            } label: {
                barIcon("clock.arrow.circlepath")
            }
            .accessibilityLabel("对话历史")

            Button { model.startNewSession() } label: { barIcon("square.and.pencil") }
                .disabled(model.messages.isEmpty)
                .accessibilityLabel("新建对话")
        }
        .padding(.leading, 16).padding(.trailing, 4)
        .frame(height: 44)
        .overlay(alignment: .bottom) { Rectangle().fill(M.divider).frame(height: 1) }
    }

    /// 两枚图标装进同一个 17pt 方框、按图形边界居中。按字号排的话 SF Symbol 走文字基线，
    /// `square.and.pencil` 的笔尖伸出右上角、字形框跟 `clock.arrow.circlepath` 不一样，
    /// 两枚就一高一低。
    private func barIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .resizable()
            .scaledToFit()
            .fontWeight(.regular)
            .frame(width: 17, height: 17)
            .foregroundStyle(M.text2)
            .frame(width: M.minTarget, height: M.minTarget)
            .contentShape(Rectangle())
    }

    // MARK: - 消息列表

    private static let style = MarkdownDocumentStyle.chat(.mobileAgent)

    /// 对话文档：你说的话不能点了编辑（原来就不能），长按气泡出「拷贝」「放回输入框」（同原来的气泡菜单）；出错了在末尾
    /// 加一行红字（同原来列表末尾的错误条）；回答上面不画说话人（原来就没有）。
    private var feed: AgentChatFeed {
        let feed = chatFeed ?? feeds.feed(for: model)
        feed.allowsEditing = false
        feed.showsErrorLine = true
        feed.showsSpeaker = false
        feed.bodySize = Self.style.resolvedBodySize
        feed.userMessageMenu = { [model, weak feed] message in
            [MarkdownMenuItem(title: String(localized: "拷贝")) { feed?.copyText(message.text) },
             MarkdownMenuItem(title: String(localized: "放回输入框")) { model.input = message.text }]
        }
        feed.slotContent = { [model, tasks] slot, feed in MobileAgentSlots.content(slot, model: model, feed: feed, tasks: tasks) }
        return feed
    }

    @ViewBuilder
    private var messageList: some View {
        if model.messages.isEmpty {
            ScrollView { emptyState.mReadableColumn() }
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)
        } else {
            AgentTranscriptMetalMessages(transcript: feed, style: Self.style)
                // 换了会话（载入、新对话）：重新打开，停在最后一条。
                .id(model.messages.first?.id)
                .frame(maxHeight: .infinity)
        }
    }

    // MARK: - 空状态（按诊断 / 配置 / 部署分组的示例）

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 20)).foregroundStyle(accent)
                    .frame(width: 40, height: 40)
                    .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: MRadius.md, style: .continuous))
                Text("用自然语言操作 \(host.name)")
                    .font(M.sans(18, weight: .semibold)).foregroundStyle(M.text)
                Text("描述你想做的事，Agent 会生成命令，按审批档位决定是否先征求你的确认，再在远端执行。")
                    .font(M.sans(14)).foregroundStyle(M.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(AgentPromptExamples.groups, id: \.tag) { group in
                VStack(alignment: .leading, spacing: 8) {
                    Text(group.tag)
                        .font(M.sans(12, weight: .semibold)).tracking(0.4)
                        .foregroundStyle(M.text3)
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(group.items, id: \.self) { item in
                                Button { model.input = item } label: {
                                    Text(item)
                                        .font(M.sans(14)).foregroundStyle(M.text2)
                                        .padding(.horizontal, 13).frame(height: 36)
                                        .background(M.fillFaint, in: Capsule())
                                }
                                .buttonStyle(MPressStyle())
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .scrollClipDisabled()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.top, 28).padding(.bottom, 16)
    }

    // MARK: - 输入区

    private var bottomBar: some View {
        VStack(spacing: 8) {
            MAgentQueueStrip(model: model)
            MAgentComposer(
                model: model,
                safety: $safety,
                activeProviderIDString: $activeProviderIDString,
                placeholder: String(localized: "描述你想做的事…"),
                onSend: send,
                onAttach: { model.appendContext(ctx) },
                onManageProviders: { managingProviders = true })
        }
        .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 8)
        .mReadableColumn()
    }

    /// 同步清空输入再异步提交——避免回车后「先全选再发」的闪烁。忙碌时由状态机入队。
    private func send() {
        guard let text = model.takeDraft() else { return }
        sendCount += 1
        // 自己发了一条：无论刚才翻到哪儿，都回到底部跟随。
        feed.willSend()
        tasks.add(Task { await model.submit(text: text, serverContext: ctx) })
    }

    /// 硬件键盘 ⌘↵：有待确认命令则运行最早那条，否则发送（与 macOS 同一语义）。
    private func handleCommandReturn() {
        if let id = model.commandReturnTarget {
            tasks.add(Task { await model.approveAndRun(id: id) })
        } else {
            send()
        }
    }

    private var commandReturnShortcut: some View {
        Button("", action: handleCommandReturn)
            .keyboardShortcut(.return, modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }
}

// MARK: - 待发队列

/// 待发队列条带：Agent 忙碌时排进 `queuedMessages`、尚未发出的消息（对齐 macOS 的
/// `UDAgentQueueStrip`）。整组一块浅底、不描边；点一行载入输入框编辑，行尾「立即发送」
/// （不打断，这一步跑完就送达）与移除。
private struct MAgentQueueStrip: View {
    let model: AssistantModel
    @Environment(\.mAccent) private var accent

    var body: some View {
        if !model.queuedMessages.isEmpty {
            VStack(spacing: 0) {
                ForEach(model.queuedMessages) { row($0) }
            }
            .background(M.fillFaint, in: RoundedRectangle(cornerRadius: MRadius.md, style: .continuous))
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func row(_ item: QueuedMessage) -> some View {
        let sendsAtNextStep = item.delivery == .nextStep
        return HStack(spacing: 8) {
            Image(systemName: sendsAtNextStep ? "arrow.turn.down.right" : "clock")
                .flipsForRightToLeftLayoutDirection(sendsAtNextStep)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(sendsAtNextStep ? accent : M.text4)
                .frame(width: 16)
            Text(item.text)
                .font(M.sans(14)).foregroundStyle(M.text2)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if sendsAtNextStep {
                Text("下一步送达").font(M.sans(11)).foregroundStyle(M.text4).fixedSize()
            } else {
                Button { model.sendQueuedAtNextStep(id: item.id) } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(M.text3)
                        .frame(width: 36, height: 36).contentShape(Rectangle())
                }
                .buttonStyle(MPressStyle())
                .accessibilityLabel("立即发送")
            }
            Button { model.removeQueued(id: item.id) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(M.text3)
                    .frame(width: 36, height: 36).contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .accessibilityLabel("移除")
        }
        .padding(.leading, 12)
        .frame(minHeight: 36)
        .contentShape(Rectangle())
        .onTapGesture { model.loadQueuedForEditing(id: item.id) }
        // 整行可点（= 载入编辑），但 `onTapGesture` 对读屏不可见：合成一个元素并补上动作。
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("排队消息：\(item.text)")
        .accessibilityValue(sendsAtNextStep ? "下一步送达" : "")
        .accessibilityHint("点按载入到输入框编辑")
        .accessibilityAction { model.loadQueuedForEditing(id: item.id) }
        .accessibilityActions {
            if !sendsAtNextStep {
                Button("立即发送") { model.sendQueuedAtNextStep(id: item.id) }
            }
            Button("移除") { model.removeQueued(id: item.id) }
        }
    }
}

// MARK: - 嵌在对话文档里的几样

/// 嵌在 iOS Agent 对话文档里的几样（`AgentChatFeed.Slot`）：待确认 / 运行中的命令卡（`MToolCall`，下面一行审批说明）、
/// 回答还没有字时的「思考中」。都直接读模型，状态变了自己重画。
enum MobileAgentSlots {
    @MainActor
    static func content(_ slot: AgentChatFeed.Slot, model: AssistantModel, feed: AgentChatFeed,
                        tasks: MAgentTaskBag) -> AnyView {
        switch slot {
        case .tool(let id):
            return AnyView(MobileAgentToolSlot(model: model, feed: feed, tasks: tasks, callID: id))
        case .thinking:
            return AnyView(MAgentThinkingIndicator().frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2))
        case .edit:
            // iOS 不能编辑你说的话（`allowsEditing = false`），不会有这一种。
            return AnyView(EmptyView())
        }
    }
}

private struct MobileAgentToolSlot: View {
    let model: AssistantModel
    let feed: AgentChatFeed
    let tasks: MAgentTaskBag
    let callID: String

    var body: some View {
        if let call = feed.toolCall(callID) {
            VStack(alignment: .leading, spacing: 4) {
                MToolCall(
                    label: call.explanation ?? String(localized: "运行命令"),
                    command: call.command,
                    status: call.status == .running ? .running : .pending,
                    approvalEnabled: model.state == .awaitingApproval,
                    onRun: { tasks.add(Task { await model.approveAndRun(id: call.id) }) },
                    onSkip: { tasks.add(Task { await model.skip(id: call.id) }) })
                if let summary = model.approvalSummary(for: call) {
                    Text(summary)
                        .font(M.sans(12)).foregroundStyle(M.text3)
                        .padding(.horizontal, 4)
                }
            }
            .padding(.vertical, 2)
        }
    }
}

// MARK: - 思考中

/// 等首个 token 时的占位：「思考中」+ 已等秒数（对齐 macOS `AgentThinkingIndicator`）。
/// 图标脉动走系统符号动效（不是 SwiftUI `.repeatForever`，后者会让整窗满帧重绘）；
/// 秒数每秒才刷一次。
private struct MAgentThinkingIndicator: View {
    @State private var startedAt = Date()
    @Environment(\.mAccent) private var accent

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "sparkles")
                .font(.system(size: 13))
                .foregroundStyle(accent)
                .symbolEffect(.pulse, options: .repeating)
            Text("思考中").font(M.sans(14, weight: .medium)).foregroundStyle(M.text3)
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                let seconds = Int(context.date.timeIntervalSince(startedAt))
                Text(seconds > 0 ? "\(seconds)s" : "")
                    .font(M.mono(12)).foregroundStyle(M.text4)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Agent 正在思考")
    }
}

// MARK: - 底部 bar

private extension View {
    /// iOS 26：`safeAreaBar` —— 内容从 bar 下面滚过时系统做滚动边缘虚化；
    /// 更早的系统退回 `safeAreaInset`。两者都随键盘上浮。
    @ViewBuilder
    func mAgentBottomBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: 0, content: bar)
                .scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            safeAreaInset(edge: .bottom, spacing: 0, content: bar)
        }
    }
}

/// Agent 的在途驱动 Task 集合（提交 / 批准 / 跳过）。`TermTab` 持有一份，会话关闭
/// （`closeTab`）时先 `AssistantModel.dispose()`，再 `cancelAll()`，停止模型请求
/// 和自动续轮。已经发往服务器的命令保留结果收尾，取消驱动任务不表示远端进程已停止。
/// **只在显式关闭路径取消**（不挂 `onDisappear`——横屏切换 size class 重建外壳时视图会
/// disappear，但会话仍存活）。
@MainActor
final class MAgentTaskBag {
    private var tasks: [UUID: Task<Void, Never>] = [:]

    /// 还在途的任务数。
    var count: Int { tasks.count }

    /// 跑完（含取消后收尾）就从袋子里拿掉：原来只在下一次 `add` 时清已取消的，跑完的一直留着。
    func add(_ task: Task<Void, Never>) {
        let id = UUID()
        tasks[id] = task
        Task { [weak self] in
            await task.value
            self?.tasks.removeValue(forKey: id)
        }
    }

    func cancelAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }
}
