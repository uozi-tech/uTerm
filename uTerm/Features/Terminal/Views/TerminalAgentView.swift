import AgentKit
import UDesignKit
import SwiftUI
import SwiftData

/// 终端窗口的「纯 Agent 模式」：用自然语言驱动运维。对齐设计稿 `pages/terminal-agent.jsx`。
///
/// 布局：上下文条（主机 · 历史 · 新对话）→ 居中对话区（一个 Metal 文档，栏宽 760；空状态居中、待确认 / 运行中的
/// 命令卡是嵌在文档里的 `UDToolCall` = 真实 `run_command` 工具调用）→ 输入区（`AgentQueueStrip` 待发队列 +
/// `AgentComposer`：模型 + 审批档位 + 发送 / 停止）。
/// 复用 `AssistantModel`（真实流式 + 工具审批）与 DesignKit `UDToolCall`。
struct TerminalAgentView: View {
    @Bindable var model: AssistantModel
    let host: String
    let serverContext: String
    @Binding var safety: AgentSafety
    @Binding var activeProviderIDString: String
    let onOpenSettings: () -> Void
    /// 测试、画廊注入的那一份对话文档；App 里由视图自己建。
    var chatFeed: AgentChatFeed?

    // 同 `AssistantView`：会话历史只取最近 `ChatSessionQueries.recentLimit` 条。
    @Query(ChatSessionQueries.recent) private var sessions: [ChatSession]
    @State private var feeds = AgentChatFeedCache()

    var body: some View {
        Group {
            if model.providers.isEmpty {
                emptyProviderState
            } else {
                VStack(spacing: 0) {
                    contextBar
                    conversation
                    composer
                }
                .background { commandReturnShortcut }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 分区方案 v3：Agent 模式整块坐在终端窗口的内容卡里，透出卡面色，不自铺底色。
        .agentSession(model, safety: safety)
    }

    // MARK: - 上下文条

    private var contextBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(UD.text3)
            Text("上下文").font(.system(size: 11.5)).foregroundStyle(UD.text2)
            Text(host).font(UD.mono(11)).foregroundStyle(UD.text3)
            Spacer(minLength: 8)

            UDDropdown(anchor: .trailing) { _ in
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 12)).foregroundStyle(UD.text3)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            } content: {
                UDMenu(width: 240, head: String(localized: "对话历史"), maxHeight: 320, items: sessionMenuItems)
            }
            .fixedSize()
            .accessibilityLabel("对话历史")
            .help("对话历史")

            Button { model.startNewSession() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12)).foregroundStyle(UD.text3)
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.udPlain).help("新建对话").accessibilityLabel("新建对话")
        }
        .padding(.horizontal, 12)
        // v3：上下文条并入卡片顶部（40 高，与终端模式的标签条同高），无底色、无底线。
        .frame(height: 40)
    }

    // MARK: - 对话区

    /// 整段对话画成一个 Metal 文档（同工作区侧栏的 Agent，`AgentChatFeed`）：几条消息的字能一起选。你说的话不能点了编辑
    /// （原来就不能）；待确认、运行中的命令是嵌在文档里的 `UDToolCall`，结束了的是文档里的一行。
    private var feed: AgentChatFeed {
        let feed = chatFeed ?? feeds.feed(for: model)
        feed.allowsEditing = false
        feed.slotContent = { [model] slot, feed in TerminalAgentSlots.content(slot, model: model, feed: feed) }
        return feed
    }

    @ViewBuilder
    private var conversation: some View {
        if model.messages.isEmpty {
            // 空状态：居中铺满（不进 ScrollView），避免内容偏上 + 出现滚动条。
            // 加宽到 640，使每组 3 条建议能并排放在同一行。
            emptyState
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 24)
        } else {
            AgentTranscriptMetalMessages(transcript: feed, style: .chat(.terminalAgent))
                // 换了会话（载入、新对话）：重新打开，停在最后一条。
                .id(model.messages.first?.id)
                .frame(maxHeight: .infinity)
        }
    }

    // MARK: - 空状态（按诊断 / 配置 / 部署分组的示例，居中）

    private var emptyState: some View {
        VStack(spacing: 22) {
            VStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 24)).foregroundStyle(UD.accent)
                    .frame(width: 48, height: 48)
                    .background { RoundedRectangle(cornerRadius: 14).fill(UD.accentSoft) }
                VStack(spacing: 5) {
                    Text("用自然语言操作 \(host)")
                        .font(.system(size: 16, weight: .medium)).foregroundStyle(UD.text)
                        .multilineTextAlignment(.center)
                    Text("描述你想做的事，Agent 会翻译成命令、征求确认后在远端执行。")
                        .font(.system(size: 12.5)).foregroundStyle(UD.text3)
                        .multilineTextAlignment(.center)
                }
            }

            VStack(spacing: 14) {
                ForEach(AgentPromptExamples.groups, id: \.tag) { group in
                    VStack(spacing: 8) {
                        // 分组标题居中
                        Text(group.tag)
                            .font(.system(size: 10.5, weight: .medium))
                            .tracking(0.5).foregroundStyle(UD.text4)
                            .frame(maxWidth: .infinity, alignment: .center)
                        // 同组建议放在同一行（居中、不换行）。
                        HStack(spacing: 8) {
                            ForEach(group.items, id: \.self) { item in
                                Button { model.input = item } label: { exampleChip(item) }
                                    .buttonStyle(.udPlain)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func exampleChip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12)).foregroundStyle(UD.text2)
            .multilineTextAlignment(.center)
            .padding(.vertical, 7).padding(.horizontal, 11)
            .background { RoundedRectangle(cornerRadius: 8).fill(UD.fillFaint) }
            .contentShape(Rectangle())
    }

    // MARK: - 输入区

    private var composer: some View {
        VStack(spacing: 0) {
            AgentQueueStrip(model: model,
                            insets: EdgeInsets(top: 0, leading: 0, bottom: 8, trailing: 0))
            AgentComposer(
                model: model,
                placeholder: String(localized: "用自然语言描述你想做的事…  例如：把 nginx 日志限制到 100M"),
                minLines: 3,
                safety: $safety,
                activeProviderIDString: $activeProviderIDString,
                onSend: { sendInput() },
                onAttach: attachContext,
                onOpenSettings: onOpenSettings)
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 14)
    }

    private func attachContext() {
        model.appendContext(serverContext)
    }

    /// 发送当前输入：**同步**清空输入再异步发送 —— 避免回车后「先全选再发」的闪烁。
    private func sendInput(delivery: QueuedMessage.Delivery = .afterTurn) {
        guard let text = model.takeDraft() else { return }
        // 发出去了：滚到底、跟着回答走（之前往上翻着也一样）。
        feed.willSend()
        Task { await model.submit(text: text, serverContext: serverContext, delivery: delivery) }
    }

    /// ⌘↵：有待确认命令则运行首个 pending；否则发送当前输入 —— Agent 忙碌时是「立即发送」
    /// （不打断，这一步跑完就送达；↩ 则排到整轮结束）。
    private func handleCommandReturn() {
        if let id = model.commandReturnTarget {
            Task { await model.approveAndRun(id: id) }
        } else {
            sendInput(delivery: .nextStep)
        }
    }

    /// 承载 ⌘↵ 快捷键的 0 尺寸隐藏按钮（命令卡「运行 ⌘↵」/ 回车发送都靠它）。
    private var commandReturnShortcut: some View {
        Button("", action: handleCommandReturn)
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.udPlain)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }

    private var sessionMenuItems: [UDMenuItem] {
        guard !sessions.isEmpty else {
            return [UDMenuItem(label: String(localized: "还没有对话"))]
        }
        return sessions.map { session in
            UDMenuItem(
                label: session.displayTitle,
                active: session.id == model.currentSession?.id,
                action: { model.load(session) })
        }
    }

    // MARK: - 0 provider 空状态

    private var emptyProviderState: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(UD.text3)
            Text("还没有添加模型服务").font(.headline).foregroundStyle(UD.text)
            Text("在「设置 › 模型服务」里添加 Anthropic 或 OpenAI。")
                .font(.caption).foregroundStyle(UD.text3).multilineTextAlignment(.center)
            UDButton(title: String(localized: "打开设置"), systemImage: "gearshape") { onOpenSettings() }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 嵌在终端 Agent 对话文档里的几样（`AgentChatFeed.Slot`）：待确认 / 运行中的命令卡（`UDToolCall`，下面一行审批说明）、
/// 回答还没有字时的「思考中」。都直接读模型，状态变了自己重画。
enum TerminalAgentSlots {
    @MainActor
    static func content(_ slot: AgentChatFeed.Slot, model: AssistantModel, feed: AgentChatFeed) -> AnyView {
        switch slot {
        case .tool(let id):
            return AnyView(TerminalAgentToolSlot(model: model, feed: feed, callID: id))
        case .thinking:
            return AnyView(AssistantThinkingSlot(fontSize: 13))
        case .edit:
            // 终端 Agent 不能编辑你说的话（`allowsEditing = false`），不会有这一种。
            return AnyView(EmptyView())
        }
    }
}

private struct TerminalAgentToolSlot: View {
    let model: AssistantModel
    let feed: AgentChatFeed
    let callID: String

    var body: some View {
        if let call = feed.toolCall(callID) {
            VStack(alignment: .leading, spacing: 6) {
                UDToolCall(
                    label: call.explanation ?? String(localized: "运行命令"),
                    command: call.command,
                    status: call.status == .running ? .running : .pending,
                    approvalEnabled: model.state == .awaitingApproval,
                    onRun: { Task { await model.approveAndRun(id: call.id) } },
                    onSkip: { Task { await model.skip(id: call.id) } })
                if let summary = model.approvalSummary(for: call) {
                    Text(summary).font(.caption).foregroundStyle(UD.text3)
                }
            }
            .padding(.vertical, 2)
        }
    }
}
