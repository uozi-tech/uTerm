import UAppKitBridge
import AgentKit
import AppKit
import UDesignKit
import SwiftUI
import SwiftData

/// 与文件树头、UPaneGroupArea 标签条统一：40pt，无底部分隔线（分区方案 v3.2）。
enum AssistantHeaderLayout {
    nonisolated static let height = WorkspacePaneHeaderLayout.height
    /// 会话历史下拉的顶部内边距：顶栏高 + 2pt 间隙。
    nonisolated static let dropdownTopInset: CGFloat = height + 2
}

/// Tool-call states stay domain-level in `ToolCallState`; this value translates them into the
/// richer labels used by the Agent surface without collapsing failures and skips into success.
nonisolated struct AgentToolCallPresentation: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case accent, success, warning, danger, muted
    }

    let title: String
    let systemImage: String
    let tone: Tone
    let isProgressVisible: Bool
    let isApprovalVisible: Bool

    static func resolve(_ call: ToolCallState) -> AgentToolCallPresentation {
        switch call.status {
        case .pending:
            return AgentToolCallPresentation(
                title: String(localized: "等待确认"), systemImage: "hand.raised.fill", tone: .warning,
                isProgressVisible: false, isApprovalVisible: true)
        case .running:
            return AgentToolCallPresentation(
                title: String(localized: "运行中", comment: "工具调用状态"), systemImage: "terminal.fill", tone: .accent,
                isProgressVisible: true, isApprovalVisible: false)
        case .done:
            if let exitCode = call.exitCode, exitCode != 0 {
                return AgentToolCallPresentation(
                    title: String(localized: "退出码 \(String(exitCode))"), systemImage: "exclamationmark.triangle.fill",
                    tone: .danger, isProgressVisible: false, isApprovalVisible: false)
            }
            return AgentToolCallPresentation(
                title: String(localized: "已完成", comment: "工具调用状态"), systemImage: "checkmark.circle.fill", tone: .success,
                isProgressVisible: false, isApprovalVisible: false)
        case .failed:
            return AgentToolCallPresentation(
                title: String(localized: "执行失败"), systemImage: "xmark.circle.fill", tone: .danger,
                isProgressVisible: false, isApprovalVisible: false)
        case .skipped:
            return AgentToolCallPresentation(
                title: String(localized: "已跳过", comment: "工具调用状态"), systemImage: "forward.end.fill", tone: .muted,
                isProgressVisible: false, isApprovalVisible: false)
        }
    }
}

/// Workspace Agent inspector: session navigation, streamed turns, tool approval/results,
/// queued prompts and the composer live in one compact surface.
///
/// 对话整段画成一个 Metal 文档（`AgentTranscriptMetalMessages` + `AgentChatFeed`，同 Code 标签页的会话记录）：
/// 几条消息的字能一起选、一起拷贝。要人处理的东西（待确认、运行中的命令卡，「思考中」，正在编辑的那一条）是嵌在
/// 文档里的 SwiftUI 视图（嵌入槽）。还没有消息时是起手的空状态（不在文档里）。
struct AssistantView: View {
    /// 当前活动服务器的简述，进 system prompt（无则空串）。
    let serverContext: String
    /// meta 行展示的服务器短名（无则只显示「当前会话」）。
    var serverName: String = ""
    @Bindable var model: AssistantModel
    @Binding var activeProviderIDString: String
    /// 测试、画廊注入的那一份对话文档（拿得到跟随状态、编辑草稿）；App 里由视图自己建。
    var chatFeed: AgentChatFeed?

    @Environment(\.openWindow) private var openWindow
    @Environment(\.modelContext) private var modelContext
    // 会话历史下拉只列最近 `ChatSessionQueries.recentLimit` 条（原来无 fetchLimit，
    // 一开窗就把库里全部会话物化出来）。
    @Query(ChatSessionQueries.recent) private var sessions: [ChatSession]

    /// 存的是 rawValue；认不出的旧值按默认档。
    @AppStorage(DefaultsKey.agentSafety) private var agentSafety: AgentSafety = .readAuto

    @State private var showSessions = false
    /// 对话的文档那一份（`AgentChatFeed`）：跟着 `model` 走，换了模型才换。
    @State private var feeds = AgentChatFeedCache()

    var body: some View {
        Group {
            if model.providers.isEmpty {
                emptyState
            } else {
                ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                        header
                        chat
                    }
                    if showSessions {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { showSessions = false }
                        sessionsDropdown
                            .padding(.top, AssistantHeaderLayout.dropdownTopInset)
                            .padding(.horizontal, 12)
                    }
                }
                .background { commandReturnShortcut }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .agentSession(model, safety: agentSafety)
    }

    // MARK: - 顶栏

    var header: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(UD.accentTint)
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(UD.accent)
            }
            .frame(width: 28, height: 28)

            Button {
                showSessions.toggle()
            } label: {
                HStack(spacing: 5) {
                    Text(model.sessionTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(UD.text)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(UD.text4)
                        .rotationEffect(.degrees(showSessions ? 180 : 0))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .accessibilityLabel("对话历史")
            .help("对话历史")

            Button {
                model.startNewSession()
                showSessions = false
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(UD.text2)
                    .frame(width: 28, height: 28)
                    .background { RoundedRectangle(cornerRadius: 7).fill(UD.uw04) }
                    .contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.udPlain)
            .accessibilityLabel("新建对话")
            .help("新建对话")
        }
        .padding(.horizontal, 10)
        .modifier(WorkspacePaneHeader())
        .background(UD.panel)
    }

    // MARK: - 会话历史下拉

    private var sessionsDropdown: some View {
        VStack(spacing: 0) {
            Text("对话历史")
                .font(.system(size: 10.5))
                .tracking(0.5)
                .foregroundStyle(UD.text4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.top, 6)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(UD.border).frame(height: 1)
                }

            if sessions.isEmpty {
                Text("还没有历史对话")
                    .font(.system(size: 11.5))
                    .foregroundStyle(UD.text4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(sessions) { sessionRow($0) }
                    }
                    .padding(4)
                }
                .frame(maxHeight: 280)
            }

            Button {
                model.startNewSession()
                showSessions = false
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "plus").font(.system(size: 11))
                    Text("新建对话").font(.system(size: 12))
                    Spacer()
                }
                .foregroundStyle(UD.text2)
                .padding(.vertical, 9)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .overlay(alignment: .top) {
                Rectangle().fill(UD.border).frame(height: 1)
            }
        }
        // 浮层：实体浮层底 + 1px 细边 + 阴影（v2 保留描边的「浮层边缘」情形）。
        .background(UD.overlay)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(UD.border, lineWidth: 1) }
        .shadow(color: UD.dyn(.black(0.55), .black(0.18)), radius: 18, x: 0, y: 14)
    }

    private func sessionRow(_ s: ChatSession) -> some View {
        let isActive = s.id == model.currentSession?.id
        return Button {
            model.load(s)
            showSessions = false
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(s.displayTitle)
                        .font(.system(size: 12.5, weight: isActive ? .medium : .regular))
                        .foregroundStyle(isActive ? UD.text : UD.text2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(UFormat.relative(s.updatedAt))
                        .font(.system(size: 10))
                        .foregroundStyle(UD.text3)
                }
                if !s.preview.isEmpty {
                    Text(s.preview)
                        .font(.system(size: 11))
                        .foregroundStyle(UD.text3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(isActive ? UD.accentSoft : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
        .contextMenu {
            Button("删除", role: .destructive) { delete(s) }
        }
    }

    private func delete(_ s: ChatSession) {
        if s.id == model.currentSession?.id { model.startNewSession() }
        modelContext.delete(s)
        do {
            try modelContext.save()
        } catch {
            AppLogger.error("删除 Agent 会话没存进去：\(error.localizedDescription)", category: "agent")
        }
    }

    // MARK: - 空状态

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.largeTitle).foregroundStyle(UD.text3)
            Text("还没有模型服务")
                .font(.headline).foregroundStyle(UD.text)
            Text("在「设置 › 模型服务」里添加 Anthropic 或 OpenAI 兼容的服务。")
                .font(.caption).foregroundStyle(UD.text3)
                .multilineTextAlignment(.center)
            UDButton(title: String(localized: "打开设置"), systemImage: "gearshape") {
                openWindow(id: SettingsWindow.id)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 聊天区

    private var feed: AgentChatFeed {
        let feed = chatFeed ?? feeds.feed(for: model)
        feed.slotContent = { [model, serverContext] slot in
            AssistantChatSlots.content(slot, model: model, feed: feed, serverContext: serverContext)
        }
        return feed
    }

    private var chat: some View {
        VStack(spacing: 0) {
            AssistantConversation(model: model, feed: feed) { prompt in model.input = prompt }
            AgentQueueStrip(model: model,
                            insets: EdgeInsets(top: 6, leading: 10, bottom: 0, trailing: 10))
            inputBar
        }
    }

    // MARK: - 输入区

    private var inputBar: some View {
        AgentComposer(
            model: model,
            placeholder: String(localized: "描述目标，交给 Agent 处理…"),
            minLines: 2,
            safety: $agentSafety,
            activeProviderIDString: $activeProviderIDString,
            onSend: { sendIfPossible() },
            onAttach: attachCurrentContext,
            onOpenSettings: { openWindow(id: SettingsWindow.id) })
            .padding(10)
    }

    private func sendIfPossible(delivery: QueuedMessage.Delivery = .afterTurn) {
        // 同步清空输入再异步发送，避免回车后「先全选再发」的一帧闪烁（与终端 Agent 一致）。
        guard let text = model.takeDraft() else { return }
        // 发出去了：滚到底、跟着回答走（之前往上翻着也一样）。
        feed.willSend()
        Task { await model.submit(text: text, serverContext: serverContext, delivery: delivery) }
    }

    /// 工作区 Agent 与终端 Agent 共用同一条 ⌘↵ 语义：待确认时优先运行命令，否则发送当前
    /// 输入 —— Agent 忙碌时是「立即发送」：不打断，这一步跑完就送达（↩ 则排到整轮结束）。
    private func handleCommandReturn() {
        if let id = model.commandReturnTarget {
            Task { await model.approveAndRun(id: id) }
        } else {
            sendIfPossible(delivery: .nextStep)
        }
    }

    /// `UDToolCall` 只展示「⌘↵」提示；由容器统一注册真实快捷键，避免多张命令卡重复绑定。
    private var commandReturnShortcut: some View {
        Button("", action: handleCommandReturn)
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.udPlain)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }

    private func attachCurrentContext() {
        let snippet = currentContextSnippet()
        guard !snippet.isEmpty else { return }
        if model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            model.input = snippet
        } else {
            model.input += "\n\n\(snippet)"
        }
    }

    private func currentContextSnippet() -> String {
        let context = serverContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !context.isEmpty {
            return String(localized: "上下文：\n\(context)")
        }
        let name = serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "" : String(localized: "当前主机：\(name)")
    }
}

/// A compact execution trace for one Agent tool call. It keeps command approval, progress,
/// result disclosure, exit status, and copying in the conversation instead of a separate modal.
private struct AgentToolCallCard: View {
    let call: ToolCallState
    let approvalEnabled: Bool
    /// AI 审批进行中（仍可手动运行或跳过）。
    let isReviewing: Bool
    let onRun: () -> Void
    let onSkip: () -> Void

    @State private var isResultExpanded = false
    @State private var isCommandCopied = false
    /// 每拷贝一次加一：「已拷贝」的复位挂在它上面（`.task(id:)`），连点两下时第一次的计时器不会提前复位。
    @State private var commandCopiedToken = 0
    /// 命令行整行一个 `onHover`，只用来门控 tooltip（见 `HoverGatedHelp`）。
    @State private var isHoveringCommandRow = false
    @Environment(\.layoutDirection) private var layoutDirection

    private var presentation: AgentToolCallPresentation {
        AgentToolCallPresentation.resolve(call)
    }

    private var toneColor: Color {
        switch presentation.tone {
        case .accent: return UD.accent
        case .success: return UD.success
        case .warning: return UD.warning
        case .danger: return UD.danger
        case .muted: return UD.text3
        }
    }

    private var displayTitle: String {
        let explanation = call.explanation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return explanation.isEmpty ? String(localized: "运行 Shell 命令") : explanation
    }

    private var toolLabel: String {
        call.name == "run_command" ? "Shell" : call.name
    }

    private var hasResult: Bool {
        guard let output = call.output else { return false }
        return !output.isEmpty
    }

    /// 执行中 / 已完成 / 已跳过收成一行；只有要人处理的（待确认、执行失败）用完整卡片。
    private var isCompact: Bool {
        call.status == .running || call.status == .done || call.status == .skipped
    }

    /// 待确认、失败用状态描边（设计语言 v2 白名单）；其余是中性细线。
    private var cardStroke: Color {
        switch call.status {
        case .pending: return UD.warning.opacity(0.45)
        case .failed: return UD.danger.opacity(0.4)
        default: return UD.border
        }
    }

    var body: some View {
        Group {
            if isCompact {
                compactRow
            } else {
                fullCard
            }
        }
        .onAppear {
            if call.status == .failed { isResultExpanded = true }
        }
        .onChange(of: call.status) { _, status in
            if status == .failed { isResultExpanded = true }
        }
    }

    private var fullCard: some View {
        VStack(spacing: 0) {
            header
            commandRow
            if hasResult {
                resultDisclosure
            }
            if presentation.isApprovalVisible {
                actionFooter
            }
        }
        .background { RoundedRectangle(cornerRadius: 10, style: .continuous).fill(UD.card) }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(cardStroke, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: 紧凑行

    /// 怎么放行的：规则放行的只读命令、AI 代批。人工点的运行不标。
    private var autoApprovalTag: String? {
        guard call.approvalReason != nil else { return nil }
        switch call.approvedByAI {
        case nil: return String(localized: "只读 · 自动")
        case true?: return String(localized: "AI 已批准")
        case false?: return nil
        }
    }

    private var compactRow: some View {
        VStack(spacing: 0) {
            // 没有输出时点了什么也不做；不用 `.disabled`，它会把整行文字压灰。
            Button {
                guard hasResult else { return }
                withAnimation(.easeInOut(duration: 0.16)) { isResultExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    compactGlyph
                        .frame(width: 14, height: 14)
                    Text(call.command.isEmpty ? displayTitle : call.command)
                        .font(UD.mono(11))
                        .foregroundStyle(call.status == .skipped ? UD.text4 : UD.text2)
                        .strikethrough(call.status == .skipped, color: UD.text4)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // 命令按终端的方向排（从右到左的界面语言下也左起，截断与否都对齐）；说明文字照常跟界面。
                        .environment(\.layoutDirection, call.command.isEmpty ? layoutDirection : .leftToRight)
                    if let tag = autoApprovalTag {
                        Text(tag)
                            .font(.system(size: 9.5))
                            .foregroundStyle(UD.text4)
                            .fixedSize()
                    }
                    if let exitCode = call.exitCode, exitCode != 0 {
                        Text("退出码 \(String(exitCode))")
                            .font(UD.mono(9.5))
                            .foregroundStyle(UD.danger)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(UD.text4)
                        .rotationEffect(.degrees(isResultExpanded ? 180 : 0))
                        .opacity(hasResult ? 1 : 0)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .contextMenu {
                Button("拷贝命令", action: copyCommand)
                    .disabled(call.command.isEmpty)
            }
            .accessibilityLabel(compactAccessibilityLabel)

            if isResultExpanded, let output = call.output {
                VStack(alignment: .leading, spacing: 6) {
                    if let explanation = call.explanation, !explanation.isEmpty {
                        Text(explanation)
                            .font(.system(size: 10.5))
                            .foregroundStyle(UD.text3)
                    }
                    outputText(output)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(UD.termBg)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(UD.uw03) }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        // 收起时灰底本身就是边界；展开后输出区是 `termBg`，浅色下和对话区同为纯白，
        // 没有这圈线输出就散在页面上、看不出属于哪条命令。
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(UD.border, lineWidth: 1)
                .opacity(isResultExpanded ? 1 : 0)
        }
    }

    @ViewBuilder
    private var compactGlyph: some View {
        switch call.status {
        case .running:
            SpinningArc(color: UD.accent, size: 11, lineWidth: 1.5, trim: 0.3, duration: 0.9)
        case .skipped:
            Image(systemName: "forward.end.fill")
                .font(.system(size: 9))
                .foregroundStyle(UD.text4)
        default:
            let failed = (call.exitCode ?? 0) != 0
            Image(systemName: failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(failed ? UD.danger : UD.success)
        }
    }

    private var compactAccessibilityLabel: String {
        var parts = [presentation.title, call.command]
        if let tag = autoApprovalTag { parts.append(tag) }
        return parts.joined(separator: String(localized: "，", comment: "读屏标签各段之间的分隔符"))
    }

    // MARK: 完整卡片

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "terminal")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(toneColor)
                .frame(width: 26, height: 26)
                .background { RoundedRectangle(cornerRadius: 7).fill(toneColor.opacity(0.12)) }

            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(UD.text)
                    .lineLimit(2)
                Text("工具 · \(toolLabel)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(UD.text4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 5) {
                if presentation.isProgressVisible {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.68)
                        .frame(width: 11, height: 11)
                } else {
                    Image(systemName: presentation.systemImage)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(toneColor)
                }
                Text(presentation.title)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(toneColor)
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background { Capsule().fill(toneColor.opacity(0.11)) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    private var commandRow: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("$")
                .foregroundStyle(UD.accent)
            Text(call.command.isEmpty ? String(localized: "正在接收工具参数…") : call.command)
                .foregroundStyle(call.command.isEmpty ? UD.text4 : UD.text2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Button(action: copyCommand) {
                Image(systemName: isCommandCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(isCommandCopied ? UD.success : UD.text3)
                    .frame(width: 22, height: 22)
                    .background { RoundedRectangle(cornerRadius: 6).fill(UD.uw04) }
                    .contentShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.udPlain)
            .disabled(call.command.isEmpty)
            .accessibilityLabel(isCommandCopied ? "命令已拷贝" : "拷贝命令")
            .help(whenHovering: isHoveringCommandRow,
                  isCommandCopied ? String(localized: "已拷贝") : String(localized: "拷贝命令"))
        }
        .font(UD.mono(11))
        .padding(.leading, 11)
        .padding(.trailing, 8)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: commandCopiedToken) {
            guard commandCopiedToken > 0 else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            isCommandCopied = false
        }
        .hoverGated { isHoveringCommandRow = $0 }
        .background(UD.termBg)
        .overlay(alignment: .top) { Rectangle().fill(UD.border).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }
    }

    private var resultDisclosure: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isResultExpanded.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 9.5))
                    Text(call.status == .failed ? "错误输出" : "工具输出")
                        .font(.system(size: 10.5, weight: .medium))
                    if let exitCode = call.exitCode {
                        Text("退出码 \(String(exitCode))")
                            .font(UD.mono(9.5))
                            .foregroundStyle(exitCode == 0 ? UD.text4 : UD.danger)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .rotationEffect(.degrees(isResultExpanded ? 180 : 0))
                }
                .foregroundStyle(UD.text3)
                .padding(.horizontal, 10)
                .frame(height: 31)
                .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)

            if isResultExpanded, let output = call.output {
                outputText(output)
                .padding(.horizontal, 10)
                .padding(.bottom, 9)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func outputText(_ output: String) -> some View {
        ScrollView {
            Text(output)
                .font(UD.mono(10.5))
                .foregroundStyle(call.status == .failed ? UD.danger : UD.text3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .frame(maxHeight: 140)
    }

    /// 待确认时底栏左侧那句话：AI 审批中 / 为什么要人确认 / 默认提示。
    private var approvalNote: (text: String, isWarning: Bool) {
        if isReviewing { return (String(localized: "AI 正在审批，也可以直接运行或跳过"), false) }
        if !approvalEnabled { return (String(localized: "正在准备操作"), false) }
        if call.approvedByAI == false, let reason = call.approvalReason { return (reason, true) }
        return (String(localized: "需要你的确认"), false)
    }

    /// 待确认卡片的底栏：上一行说明（为什么要你确认 / AI 审批中），下一行运行 / 跳过。
    private var actionFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isReviewing {
                    SpinningArc(color: UD.accent, size: 9, lineWidth: 1.5, trim: 0.3, duration: 0.9)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                } else {
                    Image(systemName: approvalNote.isWarning ? "exclamationmark.shield.fill" : "hand.raised.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(approvalNote.isWarning ? UD.warning : UD.text4)
                }
                Text(approvalNote.text)
                    .font(.system(size: 10.5))
                    .foregroundStyle(approvalNote.isWarning ? UD.text2 : UD.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 7) {
                // 设计语言 v2 主按钮：accent 14% 底 + accent 字。
                Button(action: onRun) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill").font(.system(size: 8))
                        Text("运行").font(.system(size: 11, weight: .semibold))
                        Text("⌘↵").font(UD.mono(9.5)).opacity(0.7)
                    }
                    .foregroundStyle(approvalEnabled ? UD.accent : UD.text4)
                    .padding(.horizontal, 10)
                    .frame(height: 27)
                    .background {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(approvalEnabled ? UD.accentTint : UD.accentTintDisabled)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.udPlain)
                .disabled(!approvalEnabled)

                Button(action: onSkip) {
                    Text("跳过")
                        .font(.system(size: 11))
                        .foregroundStyle(approvalEnabled ? UD.text3 : UD.text4)
                        .padding(.horizontal, 10)
                        .frame(height: 27)
                        .background { RoundedRectangle(cornerRadius: 7).fill(UD.uw04) }
                        .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.udPlain)
                .disabled(!approvalEnabled)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        // 紧跟命令行时由命令行的底线分隔，再画一条就成了双线；只有隔着输出区才补顶线。
        .overlay(alignment: .top) {
            if hasResult { Rectangle().fill(UD.border).frame(height: 1) }
        }
    }

    private func copyCommand() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(call.command, forType: .string)
        isCommandCopied = true
        commandCopiedToken += 1
    }
}

/// 等首个 token 时的占位：「思考中」上扫过一道流光，旁边是已等的秒数。
/// 流光走 CA（`ShimmerSweep`）；秒数每秒才刷一次，不会让整窗满帧重绘。
struct AgentThinkingIndicator: View {
    var fontSize: CGFloat = 12.5
    @State private var startedAt = Date()

    var body: some View {
        HStack(spacing: 6) {
            label
                .foregroundStyle(UD.text3)
                .overlay { ShimmerSweep(color: UD.text).mask { label } }
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                let seconds = Int(context.date.timeIntervalSince(startedAt))
                Text(seconds > 0 ? "\(seconds)s" : "")
                    .font(.system(size: fontSize - 1.5).monospacedDigit())
                    .foregroundStyle(UD.text4)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Agent 正在思考")
    }

    private var label: some View {
        Text("思考中").font(.system(size: fontSize, weight: .medium))
    }
}

/// 对话那一块：还没有消息时是起手的空状态，有了就是整段一个 Metal 文档。单独一个视图：流式时每批字只让它重画，
/// 顶栏、输入区不跟着重算。
private struct AssistantConversation: View {
    let model: AssistantModel
    let feed: AgentChatFeed
    let onPrompt: (String) -> Void

    var body: some View {
        Group {
            if model.messages.isEmpty {
                ScrollView {
                    AssistantConversationEmptyState(onPrompt: onPrompt)
                        .padding(EdgeInsets(top: 16, leading: 14, bottom: 10, trailing: 14))
                }
            } else {
                AgentTranscriptMetalMessages(transcript: feed, style: .chat(.agentSidebar))
                    // 换了会话（载入、新对话）：重新打开，停在最后一条。
                    .id(model.messages.first?.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.state) { old, now in
            if old == .streaming && now != .streaming {
                AccessibilityNotification.Announcement(String(localized: "回答已完成")).post()
            }
        }
    }
}

/// 对话还没有消息时的起手：说明、三样能力、几个可以直接点的问题。
private struct AssistantConversationEmptyState: View {
    let onPrompt: (String) -> Void

    private static let starterPrompts = [
        String(localized: "检查主机健康状态"),
        String(localized: "分析最近的错误日志"),
        String(localized: "给出当前服务的排查步骤"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(UD.accentTint)
                    Image(systemName: "sparkles")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(UD.accent)
                }
                .frame(width: 42, height: 42)

                Text("让 Agent 接手下一步")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(UD.text)
                Text("描述目标即可。Agent 会结合这台主机的上下文分析问题，按所选审批档位确认命令，敏感操作仍需你确认。")
                    .font(.system(size: 12.5))
                    .lineSpacing(3)
                    .foregroundStyle(UD.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                capabilityLabel(String(localized: "读上下文"), systemImage: "doc.text.magnifyingglass")
                capabilityLabel(String(localized: "工具审批"), systemImage: "hand.raised")
                capabilityLabel(String(localized: "持续追问"), systemImage: "arrow.trianglehead.2.clockwise")
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("可以从这里开始")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(UD.text4)
                ForEach(Self.starterPrompts, id: \.self) { prompt in
                    Button { onPrompt(prompt) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(UD.accent)
                            Text(prompt)
                                .font(.system(size: 12))
                                .foregroundStyle(UD.text2)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background { RoundedRectangle(cornerRadius: 8).fill(UD.uw03) }
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.udPlain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    private func capabilityLabel(_ title: String, systemImage: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 11))
                .foregroundStyle(UD.text3)
            Text(title)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(UD.text3)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
}

/// `AssistantView` 每次重算时拿同一份 `AgentChatFeed`（跟随状态、编辑草稿在它身上）；换了模型才换一份。
@MainActor
final class AgentChatFeedCache {
    private var feed: AgentChatFeed?

    func feed(for model: AssistantModel) -> AgentChatFeed {
        if let feed, feed.model === model { return feed }
        let feed = AgentChatFeed(model: model)
        self.feed = feed
        return feed
    }
}

/// 嵌在对话文档里的几样（嵌入槽，`AgentChatFeed.Slot`）：都直接读模型，状态变了自己重画。
enum AssistantChatSlots {
    @MainActor
    static func content(_ slot: AgentChatFeed.Slot, model: AssistantModel, feed: AgentChatFeed,
                        serverContext: String) -> AnyView {
        switch slot {
        case .tool(let id):
            return AnyView(AssistantToolSlot(model: model, feed: feed, callID: id))
        case .thinking:
            return AnyView(AssistantThinkingSlot())
        case .edit(let id):
            return AnyView(AssistantEditSlot(feed: feed, messageID: id, serverContext: serverContext))
        }
    }
}

/// 待确认、运行中的命令卡（结束了的变成文档里的一行）。
private struct AssistantToolSlot: View {
    let model: AssistantModel
    let feed: AgentChatFeed
    let callID: String

    var body: some View {
        if let call = feed.toolCall(callID) {
            AgentToolCallCard(
                call: call,
                approvalEnabled: model.state == .awaitingApproval,
                isReviewing: model.reviewingToolCallID == call.id,
                onRun: { Task { await model.approveAndRun(id: call.id) } },
                onSkip: { Task { await model.skip(id: call.id) } })
            .padding(.vertical, 2)
        }
    }
}

/// 回答还没有字：说话人那一行（同文档里的）加「思考中 N 秒」。Mac 两个 Agent 界面共用。
struct AssistantThinkingSlot: View {
    var fontSize: CGFloat = 12.5

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(UD.accent)
                    .frame(width: 20, height: 20)
                    .background { RoundedRectangle(cornerRadius: 6).fill(UD.accentTint) }
                Text("Agent")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(UD.text3)
            }
            .accessibilityHidden(true)
            AgentThinkingIndicator(fontSize: fontSize)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 正在编辑的那条你说的话：输入框 + ✕取消 / ✓重发（同原来的气泡编辑态）。字在 `feed.editDrafts` 里，槽拆了再建还在。
private struct AssistantEditSlot: View {
    @Bindable var feed: AgentChatFeed
    let messageID: UUID
    let serverContext: String

    private var draft: Binding<String> {
        Binding(get: { feed.editDrafts[messageID] ?? "" }, set: { feed.editDrafts[messageID] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("", text: draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .lineLimit(1...8)
                .foregroundStyle(UD.text)
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button { feed.cancelEditing() } label: {
                    Text("✕").font(.system(size: 12)).foregroundStyle(UD.text3)
                        .frame(width: 26, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.udPlain).accessibilityLabel("取消").help("取消")
                Button { feed.commitEditing(serverContext: serverContext) } label: {
                    Text("✓").font(.system(size: 12)).foregroundStyle(UD.accent)
                        .frame(width: 26, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.udPlain).accessibilityLabel("重发").help("重发（截断其后并重新生成）")
                .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(UD.inputBg)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(UD.border, lineWidth: 1) }
    }
}
