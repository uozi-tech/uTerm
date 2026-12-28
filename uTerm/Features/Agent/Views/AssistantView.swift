import AgentKit
import AppKit
import SwiftData
import SwiftUI
import UAppKitBridge
import UDesignKit

/// 与文件树头、标签条同高：40pt。
enum AssistantHeaderLayout {
    nonisolated static let height = WorkspacePaneHeaderLayout.height
}

/// 工作区右栏的 Agent：对话、工具审批与结果、待发队列、输入区。界面在 `AssistantPage`。
struct AssistantView: View {
    let serverContext: String
    var serverName: String = ""
    let model: AssistantModel
    @Binding var activeProviderIDString: String
    /// 测试、画廊注入的那一份对话文档（拿得到跟随状态、编辑草稿）；App 里由视图自己建。
    var chatFeed: AgentChatFeed?

    @Environment(\.modelContext) private var modelContext
    /// 存的是 rawValue；认不出的旧值按默认档。
    @AppStorage(DefaultsKey.agentSafety) private var agentSafety: AgentSafety = .readAuto
    @State private var input = AgentPanelInput()

    var body: some View {
        AppKitHost {
            push()
            return AssistantPage(model: model, input: input, feed: chatFeed ?? AgentChatFeed(model: model), context: modelContext)
        }
        .id(ObjectIdentifier(model))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: [serverContext, serverName]) { push() }
        .onChange(of: agentSafety) { push() }
        .agentSession(model, safety: agentSafety)
    }

    private func push() {
        input.serverContext = serverContext
        input.serverName = serverName
        input.safety = agentSafety
        // 只抓这两个绑定：抓了整个视图，视图又经 `@State` 拿着 `input`，关掉之后整份对话都放不掉。
        input.setSafety = { [safety = $agentSafety] in safety.wrappedValue = $0 }
        input.setActiveProvider = { [active = $activeProviderIDString] in active.wrappedValue = $0 }
    }
}

/// 对话整段画成一个 Metal 文档（`AgentTranscriptMetalMessages` + `AgentChatFeed`，同 Code 的会话记录）：几条消息的字能一起选、
/// 一起拷贝。要人处理的东西（待确认、运行中的命令卡，「思考中」，正在编辑的那一条）是嵌在文档里的视图（嵌入槽）。
/// 还没有消息时是起手的空状态（不在文档里）。
class AgentPage: SettingsSectionView {
    let model: AssistantModel
    let input: AgentPanelInput
    let feed: AgentChatFeed
    let openWindow = AppWindowOpener()

    init(model: AssistantModel, input: AgentPanelInput, feed: AgentChatFeed) {
        self.model = model
        self.input = input
        self.feed = feed
        super.init()
    }

    /// 整个界面的 ⌘↵：有待确认的命令先运行它，否则发送。命令卡上只写「⌘↵」提示。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 工作区右栏收起时这一页还挂着，不能替它发出去。
        guard !isHiddenOrHasHiddenAncestor, !model.providers.isEmpty, WelcomeKeymap.returnKeys.contains(event.keyCode), event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        feed.commandReturn(serverContext: input.serverContext, delivery: .nextStep)
        return true
    }

    /// 一条服务都没有时的整页提示；有了就摆 `content`。
    final func install(_ content: NSView, emptyTitle: String, emptyMessage: String) {
        let empty = EmptyStateView(symbol: "sparkles", title: emptyTitle, message: emptyMessage,
                                   action: UDButtonView(String(localized: "打开设置"), systemImage: "gearshape") { [openWindow] in openWindow(id: SettingsWindow.id) })
        fill(with: UDDialogStack.group([content, empty], spacing: 0))
        observe { [model] in
            content.isHidden = model.providers.isEmpty
            empty.isHidden = !model.providers.isEmpty
        }
    }

    /// 对话那一块：还没有消息时是 `empty`，有了就是整段一个文档。
    final func conversation(style: MarkdownDocumentStyle, empty: @escaping () -> NSView) -> NSView {
        let area = NSView()
        area.setContentHuggingPriority(.init(1), for: .vertical)
        // 换了会话（载入、新对话）：重新打开，停在最后一条。
        observe(distinct: { [model] in model.messages.first?.id }, apply: { [weak area, feed] first in
            guard let area else { return }
            area.subviews.forEach { $0.removeFromSuperview() }
            guard first != nil else { return area.fill(with: empty()) }
            let host = NSHostingView(rootView: AgentTranscriptMetalMessages(transcript: feed, style: style, behavior: .chat()))
            host.sizingOptions = []
            area.fill(with: host)
        })
        var last = model.state
        observe({ [model] in model.state }, apply: { state in
            if last == .streaming, state != .streaming {
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: String(localized: "回答已完成")])
            }
            last = state
        })
        return area
    }
}

final class AssistantPage: AgentPage {
    private let context: ModelContext
    private let sessions: ModelQuery<ChatSession>
    private weak var historyRows: ListTable<ChatSession, AssistantSessionRow>?

    init(model: AssistantModel, input: AgentPanelInput, feed: AgentChatFeed, context: ModelContext) {
        self.context = context
        // 会话历史下拉只列最近 `ChatSessionQueries.recentLimit` 条，不把库里全部会话取出来。
        sessions = ModelQuery(context, ChatSessionQueries.recent)
        super.init(model: model, input: input, feed: feed)
        feed.slotView = { [weak model, weak input] slot, feed in
            guard let model, let input else { return AnyView(EmptyView()) }
            return AssistantChatSlots.content(slot, model: model, feed: feed, input: input)
        }
        let composer = AgentComposerPanel(model: model, input: input, placeholder: String(localized: "描述目标，交给 Agent 处理…"), minLines: 2,
                                          onSend: { feed.send(serverContext: input.serverContext) }, onAttach: { [weak self] in self?.attachContext() },
                                          onOpenSettings: { [openWindow] in openWindow(id: SettingsWindow.id) })
        let inputBar = NSView()
        inputBar.fill(with: composer, insets: NSEdgeInsets(top: 6, left: 10, bottom: 10, right: 10))
        let starter = conversation(style: .agentSidebar) {
            ScrollColumn(UDAgentEmptyStateView(
                title: String(localized: "让 Agent 接手下一步"),
                message: String(localized: "描述目标即可。Agent 会结合这台主机的上下文分析问题，按所选审批档位确认命令，敏感操作仍需你确认。"),
                capabilities: [.init(String(localized: "读上下文"), systemImage: "doc.text.magnifyingglass"), .init(String(localized: "工具审批"), systemImage: "hand.raised"),
                               .init(String(localized: "持续追问"), systemImage: "arrow.trianglehead.2.clockwise")],
                suggestions: [String(localized: "检查主机健康状态"), String(localized: "分析最近的错误日志"), String(localized: "给出当前服务的排查步骤")],
                onSuggestion: { model.input = $0 }), insets: NSEdgeInsets(top: 16, left: 14, bottom: 10, right: 14))
        }
        install(UDDialogStack.group([header(), starter, inputBar], spacing: 0), emptyTitle: String(localized: "还没有模型服务"),
                emptyMessage: String(localized: "在「设置 › 模型服务」里添加 Anthropic 或 OpenAI 兼容的服务。"))
    }

    // MARK: - 顶栏

    private func header() -> NSView {
        let title = AssistantTitleButton()
        observe { [model] in title.show(model.sessionTitle) }
        let history = UDDropdownPanel(width: 320) { [weak self] panel in self?.historyList(close: { panel.close() }) ?? NSView() }
        history.onOpenChange = { [weak title] in title?.isOpen = $0 }
        title.onPress = { [weak title] in if let title { history.toggle(from: title) } }
        let new = UDIconButtonView(systemImage: "plus", accessibilityName: String(localized: "新建对话")) { [model] in model.startNewSession() }
        new.toolTip = String(localized: "新建对话")
        let bar = NSView()
        bar.fill(with: UDDialogStack.row([SymbolTile("sparkles", side: 26), title, new], spacing: 8), insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10))
        return UDDialogStack.group([bar.pinned(height: AssistantHeaderLayout.height - 1), FillView.hairline()], spacing: 0)
    }

    private func historyList(close: @escaping () -> Void) -> NSView {
        let content = NSView()
        let head = UDLabel(String(localized: "对话历史"), style: .label, color: UDNSColor.text3)
        head.markAsHeading()
        guard !sessions.items.isEmpty else {
            content.fill(with: UDDialogStack.group([head, UDLabel(String(localized: "还没有历史对话"), style: .note, color: UDNSColor.text2)], spacing: 8), insets: NSEdgeInsets(top: 10, left: 14, bottom: 12, right: 14))
            return content
        }
        let table = ListTable<ChatSession, AssistantSessionRow>(rowHeight: 48, spacing: 2, make: { [weak self] in
            let row = AssistantSessionRow()
            row.onOpen = {
                self?.model.load($0)
                close()
            }
            row.onDelete = { self?.delete($0) }
            return row
        }, configure: { [model] in $0.show($1, isSelected: $1.id == model.currentSession?.id) })
        table.show(sessions.items)
        historyRows = table
        let headBox = NSView()
        headBox.fill(with: head, insets: NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8))
        content.fill(with: UDDialogStack.group([headBox, table.pinned(height: min(300, CGFloat(sessions.items.count) * 50))], spacing: 4), insets: NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6))
        return content
    }

    private func delete(_ session: ChatSession) {
        if session.id == model.currentSession?.id { model.startNewSession() }
        context.delete(session)
        do {
            try context.save()
        } catch {
            AppLogger.error("删除 Agent 会话没存进去：\(error.localizedDescription)", category: "agent")
        }
        sessions.reload()
        historyRows?.show(sessions.items)
    }

    // MARK: - 上下文

    private func attachContext() {
        let context = input.serverContext.trimmingCharacters(in: .whitespacesAndNewlines), name = input.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        let snippet = !context.isEmpty ? String(localized: "上下文：\n\(context)") : name.isEmpty ? "" : String(localized: "当前主机：\(name)")
        guard !snippet.isEmpty else { return }
        let isEmpty = model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        model.input = isEmpty ? snippet : model.input + "\n\n\(snippet)"
    }
}

/// 顶栏的对话名，点开是对话历史。
private final class AssistantTitleButton: HoverRow {
    var isOpen = false { didSet { showChevron() } }
    private let label = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .semibold), lines: 1, yieldsWidth: true)
    private let chevron = SlotView()

    init() {
        super.init(String(localized: "对话历史"))
        toolTip = String(localized: "对话历史")
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        label.setAccessibilityElement(false)
        chevron.setHuggingPriority(.required, for: .horizontal)
        _ = pinned(height: 28)
        fill(with: UDDialogStack.row([label, chevron, UDDialogStack.spacer()], spacing: 5), insets: NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6))
        showChevron()
    }

    private func showChevron() { chevron.show(UDSymbolView(isOpen ? "chevron.up" : "chevron.down", size: 8, weight: .semibold, color: UDNSColor.text3)) }

    func show(_ title: String) {
        label.text = title
        setAccessibilityValue(title)
    }
}

private final class AssistantSessionRow: NSView {
    var onOpen: ((ChatSession) -> Void)?
    var onDelete: ((ChatSession) -> Void)?
    private let button = HoverRow("")
    private let title = UDLabel(lines: 1, yieldsWidth: true)
    private let time = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
    private let preview = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private var session: ChatSession?

    init() {
        super.init(frame: .zero)
        button.onPress = { [weak self] in if let self, let session { onOpen?(session) } }
        button.fill(with: UDDialogStack.group([UDDialogStack.row([title, time], spacing: 8), preview], spacing: 2), insets: NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10))
        fill(with: button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ session: ChatSession, isSelected: Bool) {
        self.session = session
        title.text = session.displayTitle
        title.style = isSelected ? .emphasis : .body
        time.text = UFormat.relative(session.updatedAt)
        preview.text = session.preview
        button.isSelected = isSelected
        button.setAccessibilityLabel(session.displayTitle)
        button.setAccessibilityValue(session.preview)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let session else { return nil }
        let menu = NSMenu()
        menu.items = [.run(String(localized: "删除")) { [weak self] in self?.onDelete?(session) }]
        return menu
    }
}

// MARK: - 嵌在对话文档里的

/// 嵌在对话文档里的几样（嵌入槽，`AgentChatFeed.Slot`）：都直接读模型，状态变了自己重画。文档两端共用，槽按 SwiftUI 视图给，
/// 里面是 AppKit。
enum AssistantChatSlots {
    @MainActor
    static func content(_ slot: AgentChatFeed.Slot, model: AssistantModel, feed: AgentChatFeed, input: AgentPanelInput) -> AnyView {
        switch slot {
        case .tool(let id): AnyView(AppKitFittingHost { AgentToolCallCard(model: model, feed: feed, callID: id) }.padding(.vertical, 2))
        case .thinking: AnyView(AppKitFittingHost { AgentThinkingView() })
        case .edit(let id): AnyView(AppKitFittingHost { AssistantEditCard(feed: feed, messageID: id, input: input) })
        }
    }
}

/// 对话里还要人看着的那条命令：待确认是完整卡片（命令、为什么要你确认、运行 / 跳过），运行中收成一行。结束了的是文档里的一行
/// （`AgentChatFeed.item(for:)`）；刚结束、槽还没拆的那一拍照运行中画。工作区与终端的 Agent 共用。
final class AgentToolCallCard: SettingsSectionView {
    private let feed: AgentChatFeed
    private let callID: String

    init(model: AssistantModel, feed: AgentChatFeed, callID: String) {
        self.feed = feed
        self.callID = callID
        super.init()
        let title = UDLabel(style: UDTextStyle(size: 12, line: 17, weight: .semibold), lines: 2, yieldsWidth: true), tool = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
        let command = UDLabel(style: .code, color: UDNSColor.text2, yieldsWidth: true)
        command.isSelectable = true
        // 命令按终端的方向排：从右到左的界面语言下也左起。
        command.baseWritingDirection = .leftToRight
        let copy = UDIconButtonView(systemImage: "doc.on.doc", side: 22, accessibilityName: String(localized: "拷贝命令"))
        copy.toolTip = String(localized: "拷贝命令")
        copy.onPress = { [weak self, weak copy] in self?.copyCommand(from: copy) }
        let note = UDLabel(style: .note, color: UDNSColor.text2, yieldsWidth: true), noteIcon = SlotView()
        noteIcon.setHuggingPriority(.required, for: .horizontal)
        let run = UDButtonView(String(localized: "运行"), systemImage: "play.fill", trailingHint: "⌘↵", height: 26) { Task { await model.approveAndRun(id: callID) } }
        let skip = UDButtonView(String(localized: "跳过"), style: .secondary, height: 26) { Task { await model.skip(id: callID) } }

        func padded(_ content: NSView) -> NSView {
            let view = NSView()
            view.fill(with: content, insets: NSEdgeInsets(top: 9, left: 11, bottom: 9, right: 10))
            return view
        }
        let badge = UDBadgeView(chip: String(localized: "等待确认"), tint: UDNSColor.warning)
        let prompt = UDLabel("$", style: .code, color: UDNSColor.accentInk, lines: 1)
        prompt.setContentHuggingPriority(.required, for: .horizontal)
        let commandRow = UDDialogStack.row([prompt, command, copy], spacing: 8), noteRow = UDDialogStack.row([noteIcon, note], spacing: 6)
        commandRow.userInterfaceLayoutDirection = .leftToRight
        for row in [commandRow, noteRow] { row.alignment = .top }
        let full = BorderedBox(UDDialogStack.group([
            padded(UDDialogStack.row([SymbolTile("terminal", side: 26, tint: UDNSColor.warning), UDDialogStack.group([title, tool], spacing: 1), badge], spacing: 9)), FillView.hairline(),
            padded(commandRow), FillView.hairline(), padded(UDDialogStack.group([noteRow, UDDialogStack.row([run, skip, UDDialogStack.spacer()], spacing: 8)], spacing: 8)),
        ], spacing: 0), radius: 10, border: UDNSColor.warning.withAlphaComponent(0.45))

        let summary = UDLabel(style: .code, color: UDNSColor.text2, lines: 1, yieldsWidth: true), tag = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
        let running = BorderedBox(UDDialogStack.row([UDIndeterminateBarView().pinned(width: 28), summary, tag], spacing: 8), insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)).pinned(height: 30)
        running.setAccessibilityElement(true)
        running.setAccessibilityRole(.group)
        fill(with: UDDialogStack.group([full, running], spacing: 0))

        observe {
            guard let call = feed.toolCall(callID) else { return }
            let isPending = call.status == .pending, isEmpty = call.command.isEmpty, canApprove = model.state == .awaitingApproval
            let explanation = call.explanation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            full.isHidden = !isPending
            running.isHidden = isPending
            title.text = explanation.isEmpty ? String(localized: "运行 Shell 命令") : explanation
            tool.text = String(localized: "工具 · \(call.name == "run_command" ? "Shell" : call.name)")
            command.text = isEmpty ? String(localized: "正在接收工具参数…") : call.command
            copy.isEnabled = !isEmpty
            run.isEnabled = canApprove
            skip.isEnabled = canApprove
            summary.text = isEmpty ? title.text : call.command
            let approval = AgentChatFeed.approvalTag(call)
            tag.text = approval ?? ""
            tag.isHidden = approval == nil
            running.setAccessibilityLabel([String(localized: "运行中", comment: "工具调用状态"), call.command, approval].compactMap(\.self)
                .joined(separator: String(localized: "，", comment: "读屏标签各段之间的分隔符")))

            // 待确认时那句话：AI 审批中 / 为什么要人确认 / 默认提示。
            let isReviewing = model.reviewingToolCallID == call.id, reason = call.approvedByAI == false ? call.approvalReason : nil, isWarning = !isReviewing && canApprove && reason != nil
            note.text = isReviewing ? String(localized: "AI 正在审批，也可以直接运行或跳过") : !canApprove ? String(localized: "正在准备操作") : reason ?? String(localized: "需要你的确认")
            noteIcon.show(isReviewing ? UDIndeterminateBarView().pinned(width: 16) : UDSymbolView(isWarning ? "exclamationmark.shield.fill" : "hand.raised.fill", size: 11, color: isWarning ? UDNSColor.warning : UDNSColor.text3))
        }
    }

    private func copyCommand(from button: UDIconButtonView? = nil) {
        guard let call = feed.toolCall(callID), !call.command.isEmpty else { return }
        Pasteboard.copy(call.command)
        guard let button else { return }
        button.systemImage = "checkmark"
        Task { [weak button] in
            try? await Task.sleep(for: .seconds(1.2))
            button?.systemImage = "doc.on.doc"
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.items = [.run(String(localized: "拷贝命令"), isEnabled: feed.toolCall(callID)?.command.isEmpty == false) { [weak self] in self?.copyCommand() }]
        return menu
    }
}

/// 回答还没有字：说话人那一行（同文档里的）加「思考中 N 秒」，字上扫过一道流光。流光走 CA，秒数每秒刷一次，不会让整窗
/// 满帧重画。Mac 两个 Agent 界面共用。
final class AgentThinkingView: NSView {
    private let elapsed = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
    private let startedAt = Date()
    private var timer: Timer?

    init() {
        super.init(frame: .zero)
        let name = UDLabel("Agent", style: UDTextStyle(size: 11, line: 15, weight: .semibold), color: UDNSColor.text3, lines: 1)
        name.setAccessibilityElement(false)
        let label = ShimmerLabel(String(localized: "思考中"))
        fill(with: UDDialogStack.group([UDDialogStack.row([SymbolTile("sparkles", side: 20), name, UDDialogStack.spacer()], spacing: 7), UDDialogStack.row([label, elapsed, UDDialogStack.spacer()], spacing: 6)], spacing: 6))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(String(localized: "Agent 正在思考"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.elapsed.text = "\(Int(Date().timeIntervalSince(self.startedAt)))s"
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private final class ShimmerLabel: NSView {
        private let shimmer = ShimmerView()
        private let glyphs = CALayer()
        private let label: UDLabel

        init(_ text: String) {
            label = UDLabel(text, style: .emphasis, color: UDNSColor.text3, lines: 1)
            super.init(frame: .zero)
            fill(with: label)
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            fill(with: shimmer)
            shimmer.wantsLayer = true
            shimmer.layer?.mask = glyphs
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        /// 流光只留在字的笔画里：把字画成蒙版。
        override func layout() {
            super.layout()
            guard bounds.width > 0, glyphs.frame != bounds else { return }
            effectiveAppearance.performAsCurrentDrawingAppearance { shimmer.configure(color: UDNSColor.text.cgColor, duration: 1.4, pause: 0.5) }
            let image = NSImage(size: bounds.size, flipped: false) { [text = label.attributedStringValue] rect in
                text.draw(in: rect)
                return true
            }
            glyphs.frame = bounds
            glyphs.contentsScale = window?.backingScaleFactor ?? 2
            glyphs.contents = image.layerContents(forContentsScale: glyphs.contentsScale)
        }
    }
}

/// 正在编辑的那条你说的话：输入框 + 取消 / 重发。字在 `feed.editDrafts` 里，槽拆了再建还在。
private final class AssistantEditCard: SettingsSectionView {
    init(feed: AgentChatFeed, messageID: UUID, input: AgentPanelInput) {
        super.init()
        let editor = UDTextAreaView(text: feed.editDrafts[messageID] ?? "")
        editor.minHeight = 34
        editor.maxHeight = 160
        editor.onChange = { feed.editDrafts[messageID] = $0 }
        editor.setAccessibilityLabel(String(localized: "编辑消息"))
        DispatchQueue.main.async { [weak editor] in editor?.focus() }
        let cancel = UDButtonView(String(localized: "取消"), style: .ghost, height: 24) { feed.cancelEditing() }
        let send = UDButtonView(String(localized: "重发"), height: 24) { feed.commitEditing(serverContext: input.serverContext) }
        send.toolTip = String(localized: "重发（截断其后并重新生成）")
        observe { send.isEnabled = feed.editDrafts[messageID]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        // 里面不能再套 `NSHostingView`：外面的 SwiftUI 正在量高度时再排另一棵会崩。
        fill(with: UDDialogStack.group([editor, UDDialogStack.row([UDDialogStack.spacer(), cancel, send], spacing: 6)], spacing: 8))
    }
}
