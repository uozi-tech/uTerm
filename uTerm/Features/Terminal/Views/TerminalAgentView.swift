import AgentKit
import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 终端窗口的「纯 Agent 模式」：用自然语言驱动运维。整块坐在终端窗口的内容卡里，透出卡面色，不自铺底色。
/// 界面在 `TerminalAgentPage`。
struct TerminalAgentView: View {
    let model: AssistantModel
    let host: String
    let serverContext: String
    @Binding var safety: AgentSafety
    @Binding var activeProviderIDString: String
    let onOpenSettings: () -> Void
    /// 测试、画廊注入的那一份对话文档；App 里由视图自己建。
    var chatFeed: AgentChatFeed?

    @Environment(\.modelContext) private var modelContext
    @State private var input = AgentPanelInput()

    var body: some View {
        AppKitHost {
            push()
            return TerminalAgentPage(model: model, input: input, feed: chatFeed ?? AgentChatFeed(model: model), context: modelContext, onOpenSettings: onOpenSettings)
        }
        .id(ObjectIdentifier(model))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: [serverContext, host]) { push() }
        .onChange(of: safety) { push() }
        .agentSession(model, safety: safety)
    }

    private func push() {
        input.serverContext = serverContext
        input.serverName = host
        input.safety = safety
        input.setSafety = { [safety = $safety] in safety.wrappedValue = $0 }
        input.setActiveProvider = { [active = $activeProviderIDString] in active.wrappedValue = $0 }
    }
}

/// 上下文条（主机 · 历史 · 新对话）→ 居中对话区（一个 Metal 文档，栏宽 760；你说的话不能点了编辑）→ 输入区。
final class TerminalAgentPage: AgentPage {
    private let sessions: ModelQuery<ChatSession>

    init(model: AssistantModel, input: AgentPanelInput, feed: AgentChatFeed, context: ModelContext, onOpenSettings: @escaping () -> Void) {
        sessions = ModelQuery(context, ChatSessionQueries.recent)
        super.init(model: model, input: input, feed: feed)
        feed.allowsEditing = false
        feed.slotView = { [weak model, weak input] slot, feed in
            guard let model, let input else { return AnyView(EmptyView()) }
            return AssistantChatSlots.content(slot, model: model, feed: feed, input: input)
        }
        let composer = AgentComposerPanel(model: model, input: input, placeholder: String(localized: "用自然语言描述你想做的事…  例如：把 nginx 日志限制到 100M"), minLines: 3,
                                          onSend: { feed.send(serverContext: input.serverContext) }, onAttach: { model.appendContext(input.serverContext) }, onOpenSettings: onOpenSettings)
        let inputBar = NSView()
        inputBar.fill(with: ReadingColumn(composer, maxWidth: 760), insets: NSEdgeInsets(top: 10, left: 24, bottom: 14, right: 24))
        let conversation = conversation(style: .terminalAgent) { [weak self] in self?.starter() ?? NSView() }
        install(UDDialogStack.group([contextBar(), conversation, inputBar], spacing: 0), emptyTitle: String(localized: "还没有添加模型服务"),
                emptyMessage: String(localized: "在「设置 › 模型服务」里添加 Anthropic 或 OpenAI。"))
    }

    private func contextBar() -> NSView {
        let host = UDLabel(style: .code, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        observe { [input] in host.text = input.serverName }
        let menu = UDDropdownMenu(width: 260, head: String(localized: "对话历史"), alignment: .trailing) { [weak self] in
            guard let self, !sessions.items.isEmpty else { return [UDMenuItem(label: String(localized: "还没有对话"))] }
            return sessions.items.map { session in
                UDMenuItem(label: session.displayTitle, active: session.id == self.model.currentSession?.id, action: { [weak self] in self?.model.load(session) })
            }
        }
        let history = UDIconButtonView(systemImage: "clock.arrow.circlepath", side: 26, accessibilityName: String(localized: "对话历史"))
        history.toolTip = String(localized: "对话历史")
        history.onPress = { [weak history] in if let history { menu.toggle(from: history) } }
        let new = UDIconButtonView(systemImage: "plus", side: 26, accessibilityName: String(localized: "新建对话")) { [model] in model.startNewSession() }
        new.toolTip = String(localized: "新建对话")
        let title = UDLabel(String(localized: "上下文"), style: .note, color: UDNSColor.text2, lines: 1)
        title.setContentHuggingPriority(.required, for: .horizontal)
        let bar = NSView().pinned(height: 40)
        bar.fill(with: UDDialogStack.row([UDSymbolView("clock", size: 11, color: UDNSColor.text3), title, host, history, new], spacing: 8), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        return bar
    }

    /// 空状态：按诊断 / 配置 / 部署分组的示例，居中。
    private func starter() -> NSView {
        let title = UDLabel(style: FormParts.pageTitle, yieldsWidth: true)
        observe { [input] in title.text = String(localized: "用自然语言操作 \(input.serverName)") }
        let message = UDLabel(String(localized: "描述你想做的事，Agent 会翻译成命令、征求确认后在远端执行。"), style: UDTextStyle(size: 13, line: 20), color: UDNSColor.text2, yieldsWidth: true)
        for label in [title, message] { label.alignment = .center }
        let groups = AgentPromptExamples.groups.map { group in
            let tag = UDLabel(group.tag, style: .label, color: UDNSColor.text3)
            tag.alignment = .center
            let chips = NSStackView(views: group.items.map { item in ExampleChip(item) { [model] in model.input = item } })
            chips.distribution = .fillEqually
            chips.spacing = 8
            return UDDialogStack.group([tag, chips], spacing: 8)
        }
        let stack = NSStackView(views: [SymbolTile("sparkles", side: 48), title, message] + groups)
        stack.orientation = .vertical
        stack.spacing = 14
        stack.setCustomSpacing(6, after: title)
        stack.setCustomSpacing(24, after: message)
        for group in groups { group.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        stack.widthAnchor.constraint(equalToConstant: 640).withPriority(.init(600)).isActive = true
        return CenteredView(stack, maxWidth: 640)
    }

    /// 窄了就折成两行，不截字。
    private final class ExampleChip: BorderedRow {
        init(_ text: String, onPress: @escaping () -> Void) {
            super.init(text, onPress: onPress)
            let label = UDLabel(text, style: .note, color: UDNSColor.text2, lines: 2, yieldsWidth: true)
            label.alignment = .center
            label.setAccessibilityElement(false)
            fill(with: label, insets: NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10))
        }
    }
}
