import PhotosUI
import SwiftData
import SwiftUI
import UDesignKit
import UIKit
import UniformTypeIdentifiers

// MARK: - 聊天

/// 聊天记录：整段一个 Metal 文档（共享的 `ConsoleChatFeed`，同 Mac 的控制台），几条消息的字能一起选；计划卡片、没答的
/// 权限、附件、你的消息下面那一行是嵌在文档里的原生视图（槽）。
///
/// 打开就在底部，之后一直跟着底部：来了新的、自己发了一条、弹出 / 收起键盘、转屏、图片取到把内容撑高，都停在最后一条；
/// 自己往上翻了就不跟，翻回底部再跟。这些归文档宿主与共用的协调器（视口变了按变之前的位置判、停下来离底边
/// `followTolerance` 以内算在底上），原来针对懒栈的补滚重试、白屏兜底（`ConsoleBlankGuard`）随懒栈删掉。
/// 拖动记录一拖就收键盘（`.onDrag`，同原来的 `scrollDismissesKeyboard(.immediately)`）。
///
/// 长按：Claude 的消息在选字的菜单里多一项「拷贝文字」（整条）；你的消息长按气泡出「拷贝文字 / 编辑 / 撤回」（同原来的菜单）。
struct MobileConsoleTranscript: View {
    let chat: ConsoleRemoteChat
    /// 要跳到的那张权限卡（请求的编号）。
    @Binding var jumpsTo: String?
    @State private var feeds = ChatFeedCache { (chat: ConsoleRemoteChat) in
        ConsoleChatFeed(items: { [weak chat] in chat?.items ?? [] }, hasEarlier: { [weak chat] in chat?.hasEarlier ?? false },
                        agent: { [weak chat] in chat?.agentName ?? ConsoleCopy.defaultAgent })
    }
    @State private var control = AgentTranscriptMetalControl()
    @State private var editing: ConsoleChatItem?

    init(chat: ConsoleRemoteChat, jumpsTo: Binding<String?> = .constant(nil)) {
        self.chat = chat
        _jumpsTo = jumpsTo
    }

    /// 停下来时离底部这么近算「在底部」，接着跟。
    nonisolated static let followTolerance: CGFloat = 40

    /// 一拖就收键盘：输入框挂在 safeAreaInset 里，跟着手指收要拖过整块输入区再滑进键盘才收得掉。
    static let behavior = AgentTranscriptBehavior.chat(followTolerance: followTolerance, keyboardDismissOnDrag: .immediately)

    private var feed: ConsoleChatFeed {
        let feed = feeds.feed(for: chat)
        feed.statusShowsTime = false
        feed.slotView = { [chat, answers = feed.planAnswers, editing = $editing] slot, item in
            MobileConsoleSlots.content(slot, item: item, chat: chat, answers: answers) { editing.wrappedValue = $0 }
        }
        feed.claudeMessageMenu = { item in
            [MarkdownMenuItem(title: String(localized: "拷贝文字")) { AgentHistoryPasteboard.copy(item.text) }]
        }
        feed.userMessageMenu = { [chat, editing = $editing] item in
            var items = [MarkdownMenuItem(title: String(localized: "拷贝文字")) { AgentHistoryPasteboard.copy(item.text) }]
            if ConsoleRemoteChat.isRevisable(item) {
                items.append(MarkdownMenuItem(title: ConsoleCopy.editMessage) { editing.wrappedValue = item })
                items.append(MarkdownMenuItem(title: ConsoleCopy.recallMessage) { Task { await chat.recall(item: item) } })
            }
            return items
        }
        return feed
    }

    var body: some View {
        Group {
            if chat.items.isEmpty {
                ScrollView { emptyState }
                    .scrollDismissesKeyboard(.immediately)
            } else {
                let feed = feed
                AgentTranscriptMetalMessages(transcript: feed, style: .transcript, behavior: Self.behavior, control: control)
                    // 上面还有等你处理的卡片（计划没批完、权限没答）：顶部给个「待你处理 ↑」，点一下到最近的那张（同 Mac）。
                    .overlay(alignment: .top) {
                        ConsolePendingCardsJump(feed: feed) { id in feed.jump(toCard: id) { control.reveal(itemID: $0) } }
                    }
            }
        }
        .onChange(of: jumpsTo) { _, request in
            guard let request else { return }
            jumpsTo = nil
            guard let item = chat.items.last(where: { $0.permission?.requestID == request }) else { return }
            feed.jump(toCard: item.id) { control.reveal(itemID: $0) }
        }
        .sheet(item: $editing) { item in
            MobileConsoleMessageEditor(current: item.text, receipt: item.receipt, agent: chat.agentName) { text in
                Task { await chat.edit(item: item, text: text) }
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        if chat.isLoading {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
        } else if !chat.hasLoaded {
            ClaudeHistoryState(icon: "warn", title: String(localized: "无法读取聊天记录"), message: chat.error ?? "",
                               actionTitle: String(localized: "重试")) { Task { await chat.reload() } }
                .padding(.top, 20)
        } else {
            VStack(spacing: 6) {
                Text("在这里和 \(chat.agentName) 对话", comment: "Bot 空聊天的标题；参数是 Claude / Codex").font(M.sans(15, weight: .medium)).foregroundStyle(M.text2)
                Text("计划、提醒和需要你确认的操作也会出现在这里。", comment: "iOS 控制台空聊天的说明")
                    .font(M.sans(13)).foregroundStyle(M.text3)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 60)
        }
    }
}

/// 浮在聊天上的跳转胶囊（顶部「待你处理 ↑」，`ConsolePendingCardsJump`）：白底、细描边、投影，同聊天软件的惯例；
/// 深色下是抬升一层的面（`M.overlay`）。
struct ConsoleJumpPill<Label: View>: View {
    let systemImage: String
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                icon
                label()
            }
            .font(M.sans(14, weight: .medium))
            .foregroundStyle(M.text)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .background(M.overlay, in: Capsule())
            .overlay { Capsule().strokeBorder(M.border) }
            .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
            .contentShape(Capsule())
        }
        .buttonStyle(MPressStyle())
    }

    private var icon: some View {
        Image(systemName: systemImage).font(.system(size: 12, weight: .semibold)).foregroundStyle(M.accentInk)
    }
}

// MARK: - 嵌在聊天文档里的几样

/// 嵌在 iOS 控制台聊天文档里的几样（`ConsoleChatFeed.Slot`）：计划卡片、没答的权限请求、附件、你的消息下面那一行。
enum MobileConsoleSlots {
    @MainActor
    static func content(_ slot: ConsoleChatFeed.Slot, item: ConsoleChatItem, chat: ConsoleRemoteChat,
                        answers: ConsolePlanAnswers, edit: @escaping (ConsoleChatItem) -> Void) -> AnyView {
        switch slot {
        case .plan:
            return AnyView(MobileConsolePlanCard(item: item, chat: chat, answers: answers).padding(.vertical, 2)
                .environment(\.consoleAgent, chat.agentName))
        case .permission:
            return AnyView(MobileConsolePermission(item: item, chat: chat).padding(.vertical, 2))
        case .attachments:
            return AnyView(MobileConsoleAttachments(attachments: item.attachments, chat: chat,
                                                    alignment: item.role == .user ? .trailing : .leading)
                .frame(maxWidth: .infinity, alignment: item.role == .user ? .trailing : .leading))
        case .footer:
            return AnyView(MobileConsoleUserFooter(item: item, chat: chat) { edit(item) })
        }
    }
}

/// 你的消息下面那一行（气泡是文档里的字）：排着时的「插进这一轮」「打断」、回执、已编辑、时间。撤回了的只剩一行说明。
/// 只有附件、没有文字的消息，长按菜单挂在这一行（拷贝文字、编辑、撤回同气泡上的）。
/// 滚动时重用（`ConsoleChatFeed.slotReuseKey`）：别在这里放属于某一条的状态，编辑的单子挂在 `MobileConsoleTranscript` 上。
private struct MobileConsoleUserFooter: View {
    let item: ConsoleChatItem
    let chat: ConsoleRemoteChat
    let edit: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if item.recalled == true {
                HStack(spacing: 4) {
                    Text(ConsoleCopy.recalled(afterRead: item.revisedAfterRead == true, agent: chat.agentName))
                    Text(verbatim: "·")
                    Text(item.date, style: .time)
                }
                .font(M.sans(12.5)).foregroundStyle(M.text4)
                .multilineTextAlignment(.trailing)
            } else {
                if item.isQueued {
                    // 排着的时候一直显示：要不要插进这一轮、打断，正是这时候决定。
                    // 能不能按由 Mac 算好写在记录上（`steerable` / `interruptible`）；旧版 Mac 不写，照旧都能按，做不成时它回原因。
                    HStack(spacing: 14) {
                        if item.attachments.isEmpty {
                            Button(ConsoleCopy.steerMessage) { Task { await chat.steer(item: item) } }
                                .accessibilityHint(ConsoleCopy.steerHelp(agent: chat.agentName))
                                .disabled(item.steerable == false)
                                .opacity(item.steerable == false ? 0.4 : 1)
                        }
                        Button(ConsoleCopy.interruptMessage) { Task { await chat.interrupt(item: item) } }
                            .accessibilityHint(ConsoleCopy.interruptHelp(agent: chat.agentName))
                            .disabled(item.interruptible == false)
                            .opacity(item.interruptible == false ? 0.4 : 1)
                    }
                    .font(M.sans(13, weight: .medium)).foregroundStyle(M.accentInk)
                    .buttonStyle(.plain)
                }
                HStack(spacing: 4) {
                    if let delivery = ConsoleCopy.delivery(delivered: item.delivered, receipt: item.receipt,
                                                           steered: item.steered, leftInTerminal: item.leftInTerminal,
                                                           dropped: item.dropped, agent: chat.agentName) {
                        HStack(spacing: 3) {
                            Image(systemName: delivery.symbol).font(.system(size: 10, weight: .semibold))
                            if delivery.showsText { Text(delivery.text) }
                        }
                        .foregroundStyle(delivery.tone == .warning ? M.warning : M.text4)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(delivery.text)
                        Text(verbatim: "·")
                    }
                    if item.edited == true {
                        Text(ConsoleCopy.edited)
                            .accessibilityHint(ConsoleCopy.editedDetail(afterRead: item.revisedAfterRead == true, agent: chat.agentName))
                        Text(verbatim: "·")
                    }
                    Text(item.date, style: .time)
                }
                .font(M.sans(11.5)).foregroundStyle(M.text4)
                .modifier(MobileConsoleAttachmentOnlyMenu(enabled: item.text.isEmpty) { menu })
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private var menu: some View {
        if ConsoleRemoteChat.isRevisable(item) {
            Button(action: edit) {
                Label(ConsoleCopy.editMessage, systemImage: "pencil")
            }
            Button(role: .destructive) { Task { await chat.recall(item: item) } } label: {
                Label(ConsoleCopy.recallMessage, systemImage: "arrow.uturn.backward")
            }
        }
    }
}

/// 只有附件、没有文字的消息：长按菜单挂在时间那一行。
private struct MobileConsoleAttachmentOnlyMenu<Items: View>: ViewModifier {
    let enabled: Bool
    @ViewBuilder let items: () -> Items

    func body(content: Content) -> some View {
        if enabled {
            content.mContextMenu(preview: Capsule(), items: items)
        } else {
            content
        }
    }
}

/// 改自己发过的一条消息。
private struct MobileConsoleMessageEditor: View {
    let onSubmit: (String) -> Void
    private let current: String
    private let receipt: String?
    private let agent: String
    @State private var text: String
    @Environment(\.dismiss) private var dismiss

    init(current: String, receipt: String?, agent: String, onSubmit: @escaping (String) -> Void) {
        self.current = current
        self.receipt = receipt
        self.agent = agent
        self.onSubmit = onSubmit
        _text = State(initialValue: current)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                PlainTextEditor(text: $text, font: M.uiSans(16), textColor: M.text, verticalInset: 8)
                    .padding(8)
                    .background(M.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text(ConsoleCopy.editHint(receipt: receipt, agent: agent))
                    .font(M.sans(12.5)).foregroundStyle(M.text3)
            }
            .padding(16)
            .navigationTitle(Text(ConsoleCopy.editTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ConsoleCopy.saveEdit) {
                        onSubmit(text)
                        dismiss()
                    }
                    .disabled(!ConsoleDraftEdit.isSubmittable(text, current: current))
                }
            }
        }
    }
}
