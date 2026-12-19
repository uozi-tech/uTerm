import Foundation
import Observation
import SwiftUI
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

/// 聊天（`AssistantModel`）整段画成一个 Metal 文档（`AgentTranscriptMetalMessages`）时的那一份 `AgentTranscriptFeed`：
/// 把消息换成记录的条目，管跟着末尾与「有新消息」，接住点击、右键、读屏、键。两端共用的逻辑；槽里画什么（审批卡、
/// 思考中、正在编辑的一条）由平台给（`slotContent`）。
///
/// 每条消息换成：
/// - 你说的话：气泡（文档里的字，能和别的消息一起选）；正在编辑的那一条换成一个槽（输入框、取消、重发）。
/// - 回答：说话人那一行（不可选）加正文；流式里还没有字的换成「思考中」的槽。
/// - 工具调用：结束了的（完成、失败、跳过）是文档里的一行，退出码不是 0、失败的标出错，跳过的划掉，展开看命令与输出；
///   还要人处理的（待确认、运行中）是一个槽，里面是原来的卡片（运行 ⌘↵、跳过、AI 审批的说明、转圈）。
@MainActor
@Observable
final class AgentChatFeed: AgentTranscriptFeed {
    /// 槽里放的东西。
    nonisolated enum Slot: Hashable, Sendable {
        /// 正在编辑的那一条你说的话（消息 ID）。
        case edit(UUID)
        /// 回答还没有字：「思考中 N 秒」（消息 ID）。
        case thinking(UUID)
        /// 待确认 / 运行中的工具调用（调用 ID）。
        case tool(String)

        var id: String {
            switch self {
            case .edit(let id): return "edit:\(id.uuidString)"
            case .thinking(let id): return "thinking:\(id.uuidString)"
            case .tool(let id): return "tool:\(id)"
            }
        }

        init?(id: String) {
            if id.hasPrefix("edit:"), let uuid = UUID(uuidString: String(id.dropFirst(5))) { self = .edit(uuid) }
            else if id.hasPrefix("thinking:"), let uuid = UUID(uuidString: String(id.dropFirst(9))) { self = .thinking(uuid) }
            else if id.hasPrefix("tool:") { self = .tool(String(id.dropFirst(5))) }
            else { return nil }
        }
    }

    let model: AssistantModel
    /// 平台给的：一个槽里画什么。这一份 feed 当参数给进去：闭包存在它身上，抓住它就放不掉了。
    @ObservationIgnored var slotContent: ((Slot, AgentChatFeed) -> AnyView)?
    /// 拷贝一段字（右键「拷贝命令」）；测试换成自己的，不动用户的剪贴板。
    @ObservationIgnored var copyText: (String) -> Void = { text in
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
    /// 文档的正文字号（你说的话按它量气泡宽）。
    @ObservationIgnored var bodySize: CGFloat = 13
    /// 你说的话能不能点了就地编辑重发（Mac 侧栏能；终端窗口的 Agent、iOS 不能）。
    @ObservationIgnored var allowsEditing = true
    /// 长按你说的话那个气泡时菜单里的项（iOS：「拷贝」「放回输入框」）；给了它，气泡就是可点的框（宿主按框认长按）。
    @ObservationIgnored var userMessageMenu: ((ChatMessage) -> [MarkdownMenuItem])?
    /// 出错了（`AssistantModel.bannerError`：错误没写进回答里时）在末尾加一行红字（iOS；Mac 的输入区自己报）。
    @ObservationIgnored var showsErrorLine = false
    /// 每段回答上面画不画说话人那一行（头像加「Agent」；Mac 画，iOS 原来没有，不画）。
    @ObservationIgnored var showsSpeaker = true

    private(set) var hasNewBelow = false
    /// 正在编辑的那条你说的话里输入框的字（槽拆了再建，字还在）。
    var editDrafts: [UUID: String] = [:]
    @ObservationIgnored private(set) var followsTail = true
    @ObservationIgnored private var slots: Slots!

    init(model: AssistantModel) {
        self.model = model
        slots = Slots(owner: self)
    }

    // MARK: 条目

    /// 每条消息换成的条目，按消息记着：流式时只有末尾那条要重换，前面的照用（不重新拼编号、不重新包工具结果）。
    @ObservationIgnored private var itemCache: [UUID: CachedItems] = [:]

    private struct CachedItems {
        let message: ChatMessage
        let streamingTail: Bool
        let editing: Bool
        let items: [AgentTranscriptItem]
    }

    var items: [AgentTranscriptItem] {
        let messages = model.messages
        let streaming = model.state == .streaming
        let editing = model.editingMessageID
        var items: [AgentTranscriptItem] = []
        let start = window.start(of: messages, id: \.id.uuidString)
        items.reserveCapacity(messages.count - start + 4)
        for index in start ..< messages.count {
            let message = messages[index]
            let streamingTail = streaming && index == messages.count - 1
            let isEditing = message.id == editing
            if let cached = itemCache[message.id], cached.streamingTail == streamingTail, cached.editing == isEditing,
               cached.message == message {
                items += cached.items
                continue
            }
            let fresh = Self.items(of: message, streamingTail: streamingTail, editing: isEditing)
            itemCache[message.id] = CachedItems(message: message, streamingTail: streamingTail, editing: isEditing,
                                                items: fresh)
            items += fresh
        }
        if showsErrorLine, let error = model.bannerError {
            items.append(AgentTranscriptItem(id: "chat-error", kind: .status(.init(text: error, symbol: "exclamationmark.triangle.fill",
                                                                                   isError: true))))
        }
        // 换了会话、删了消息：记着的比消息多一截就清掉旧的。
        if itemCache.count > messages.count + 64 {
            let ids = Set(messages.map(\.id))
            itemCache = itemCache.filter { ids.contains($0.key) }
        }
        return items
    }

    /// 消息换成记录的条目（见类型的说明）。
    static func items(of model: AssistantModel) -> [AgentTranscriptItem] {
        let messages = model.messages
        let streaming = model.state == .streaming
        return messages.enumerated().flatMap { index, message in
            items(of: message, streamingTail: streaming && index == messages.count - 1,
                  editing: message.id == model.editingMessageID)
        }
    }

    /// 一条消息换成的条目。`streamingTail`：它是正在流式的最后一条；`editing`：它是正在编辑的那条你说的话。
    static func items(of message: ChatMessage, streamingTail: Bool, editing: Bool) -> [AgentTranscriptItem] {
        let key = message.id.uuidString
        switch message.role {
        case .user:
            if editing { return [AgentTranscriptItem(id: key, kind: .slot(Slot.edit(message.id).id))] }
            return [AgentTranscriptItem(id: key, kind: .userText(message.text))]
        case .assistant:
            var items: [AgentTranscriptItem] = []
            if !message.text.isEmpty {
                items.append(AgentTranscriptItem(id: key + ".text", kind: .assistantText(message.text)))
            } else if streamingTail {
                items.append(AgentTranscriptItem(id: key + ".thinking", kind: .slot(Slot.thinking(message.id).id)))
            }
            for call in message.toolCalls { items.append(item(for: call)) }
            return items
        }
    }

    /// 一次工具调用：还要人处理的是槽，结束了的是文档里的一行。
    static func item(for call: ToolCallState) -> AgentTranscriptItem {
        let id = "tool:\(call.id)"
        switch call.status {
        case .pending, .running:
            return AgentTranscriptItem(id: id, kind: .slot(Slot.tool(call.id).id))
        case .done, .failed, .skipped:
            let failed = call.status == .failed || (call.exitCode ?? 0) != 0
            let output = call.output ?? ""
            let result = output.isEmpty && !failed ? nil
                : AgentToolResult(toolUseID: call.id,
                                  content: AgentClippedText(output, limit: AgentTranscriptLimits.toolResultCharacters),
                                  isError: failed, imageCount: 0)
            var errorLabel: String?
            if failed {
                errorLabel = call.status == .failed ? String(localized: "执行失败")
                    : String(localized: "退出码 \(String(call.exitCode ?? 0))")
            }
            let explanation = call.explanation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var tool = AgentToolCall(toolUseID: call.id, name: call.name,
                                     summary: call.command.isEmpty ? explanation : call.command, result: result)
            tool.errorLabel = errorLabel
            tool.note = call.status == .skipped ? String(localized: "已跳过", comment: "工具调用状态") : approvalTag(call)
            tool.isSkipped = call.status == .skipped
            // 执行失败的同原来的卡片，结果一开始就摊开；退出码不是 0 但跑完了的收成一行。
            tool.startsOpen = call.status == .failed
            return AgentTranscriptItem(id: id, kind: .toolCall(tool))
        }
    }

    /// 怎么放行的：规则放行的只读命令、AI 代批。人工点的运行不标。
    static func approvalTag(_ call: ToolCallState) -> String? {
        guard call.approvalReason != nil else { return nil }
        switch call.approvedByAI {
        case nil: return String(localized: "只读 · 自动")
        case true?: return String(localized: "AI 已批准")
        case false?: return nil
        }
    }

    // MARK: 跟着末尾

    func setFollowsTail(_ follows: Bool) {
        followsTail = follows
        if follows, hasNewBelow { hasNewBelow = false }
    }

    /// 末尾长了（新消息、流式多了字）而用户正往上翻着：亮「有新消息」。协调器在换上内容之后叫；状态等这一轮视图更新
    /// 过去再改。
    func didGrow() {
        guard !followsTail, !hasNewBelow else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.followsTail else { return }
            self.hasNewBelow = true
        }
    }

    /// 发出了一条：滚到底、跟着走。
    func willSend() {
        setFollowsTail(true)
    }

    // MARK: 记录的接口里聊天用不到的

    /// 一打开只交最近一页消息，往上翻再往前接（`ChatTailWindow`，几个聊天共用）。
    @ObservationIgnored let window = ChatTailWindow()

    var reachedStart: Bool { window.start(of: model.messages, id: \.id.uuidString) == 0 }
    func loadEarlier() async { window.loadEarlier(model.messages, id: \.id.uuidString) }

    var reachedEnd: Bool { true }
    var isLoading: Bool { false }
    var isLoadingLater: Bool { false }
    var errorMessage: String? { nil }
    var laterErrorMessage: String? { nil }
    var highlightedItemID: String? { nil }
    var focusGeneration: Int { 0 }
    var subagentCount: Int { 0 }
    var showsEmptyNote: Bool { false }
    var keepsEndOnResize: Bool { true }
    var endsWithSpacer: Bool { true }
    var keyboardDismissOnDrag: AgentTranscriptKeyboardDismiss { .interactively }
    func loadLater() async {}
    func subagentLink(for call: AgentToolCall) -> AgentSubagentLink? { nil }
    func isGroupable(_ call: AgentToolCall) -> Bool { false }

    func documentLabels() -> AgentTranscriptDocument.Labels {
        var labels = AgentTranscriptDocument.Labels.current
        let size = bodySize
        labels.bubbleWidth = { AgentTranscriptArtDrawing.bubbleWidth($0, bodySize: size) }
        labels.codeBubbleWidth = { AgentTranscriptArtDrawing.codeBubbleWidth($0) }
        labels.assistantSpeaker = showsSpeaker ? String(localized: "Agent") : ""
        return labels
    }

    // MARK: 槽

    var slotSource: (any MarkdownDocumentSlotSource)? { slots }

    /// 槽的内容版本：卡片换了状态（待确认 → 运行中）、审批的说明变了，重量高度。
    func slotVersion(_ slot: Slot) -> Int {
        switch slot {
        case .tool(let id):
            guard let call = toolCall(id) else { return 0 }
            var hasher = Hasher()
            hasher.combine(call.status)
            hasher.combine(call.command)
            hasher.combine(call.output?.count ?? -1)
            hasher.combine(call.approvalReason)
            hasher.combine(call.approvedByAI)
            hasher.combine(model.state == .awaitingApproval)
            hasher.combine(model.reviewingToolCallID == id)
            return hasher.finalize()
        case .edit, .thinking:
            return 0
        }
    }

    func toolCall(_ id: String) -> ToolCallState? {
        for message in model.messages.reversed() {
            if let call = message.toolCalls.first(where: { $0.id == id }) { return call }
        }
        return nil
    }

    private final class Slots: MarkdownDocumentSlotSource {
        unowned let owner: AgentChatFeed
        init(owner: AgentChatFeed) { self.owner = owner }

        func slotContent(_ id: String) -> AnyView? {
            guard let slot = Slot(id: id) else { return nil }
            return owner.slotContent?(slot, owner)
        }

        func slotVersion(_ id: String) -> Int {
            guard let slot = Slot(id: id) else { return 0 }
            return owner.slotVersion(slot)
        }
    }

    // MARK: 点、右键、悬停、读屏

    /// 你说的话：空闲时点了就地编辑（同原来的气泡）。
    var canEdit: Bool { allowsEditing && !model.isBusy }

    private func userMessageID(_ itemID: String) -> UUID? {
        guard let id = UUID(uuidString: itemID),
              model.messages.contains(where: { $0.id == id && $0.role == .user }) else { return nil }
        return id
    }

    func beginEditing(_ id: UUID) {
        guard canEdit, let message = model.messages.first(where: { $0.id == id && $0.role == .user }) else { return }
        editDrafts[id] = message.text
        model.editingMessageID = id
    }

    func cancelEditing() {
        if let id = model.editingMessageID { editDrafts[id] = nil }
        model.editingMessageID = nil
    }

    /// 编辑完重发：截断它后面的、重新生成；之后滚到底、跟着走。
    func commitEditing(serverContext: String) {
        guard let id = model.editingMessageID else { return }
        let text = editDrafts[id] ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        editDrafts[id] = nil
        willSend()
        Task { await model.editAndResend(id: id, newText: text, serverContext: serverContext) }
    }

    func clicked(itemID: String) {
        if let id = userMessageID(itemID) { beginEditing(id) }
    }

    func menuItems(itemID: String) -> [MarkdownMenuItem] {
        if let id = UUID(uuidString: itemID), let userMessageMenu,
           let message = model.messages.first(where: { $0.id == id && $0.role == .user }) {
            return userMessageMenu(message)
        }
        guard itemID.hasPrefix("tool:"), let call = toolCall(String(itemID.dropFirst(5))), !call.command.isEmpty else {
            return []
        }
        let command = call.command
        return [MarkdownMenuItem(title: String(localized: "拷贝命令")) { [weak self] in self?.copyText(command) }]
    }

    /// 你说的话各自那个气泡是可点的框：点气泡里进编辑，悬停露铅笔；手机上长按气泡出 `userMessageMenu`。气泡外的空白、
    /// 只为取消选区的那一下都不算。
    func clickBoxes() -> (boxes: [(itemID: String, frame: @Sendable (CGRect) -> CGRect)], symbol: String, help: String)? {
        let editable = canEdit
        guard editable || userMessageMenu != nil else { return nil }
        let size = bodySize
        var boxes: [(itemID: String, frame: @Sendable (CGRect) -> CGRect)] = []
        let messages = model.messages
        for message in messages[window.start(of: messages, id: \.id.uuidString)...]
            where message.role == .user && message.id != model.editingMessageID {
            let width = AgentTranscriptArtDrawing.bubbleWidth(message.text, bodySize: size)
            let frame: @Sendable (CGRect) -> CGRect = { band in
                AgentTranscriptDocument.bubbleFrame(textWidth: width, band: band)
            }
            boxes.append((itemID: message.id.uuidString, frame: frame))
        }
        guard !boxes.isEmpty else { return nil }
        return editable ? (boxes: boxes, symbol: "pencil", help: String(localized: "点击编辑并重发"))
            : (boxes: boxes, symbol: "", help: "")
    }

    static let editKeyPrefix = "chat-edit:"

    func accessibilityEntry(_ entry: MarkdownAccessibilityEntry, itemID: String) -> MarkdownAccessibilityEntry? {
        guard canEdit, entry.role == .text, let id = userMessageID(itemID) else { return nil }
        let key = Self.editKeyPrefix + id.uuidString
        return MarkdownAccessibilityEntry(id: entry.id, range: entry.range, role: .button, label: entry.label,
                                          text: entry.text, key: key, hint: String(localized: "点按编辑并重发"),
                                          actions: [.init(name: String(localized: "编辑"), key: key)])
    }

    func keyPressed(_ key: String) -> Bool {
        guard key.hasPrefix(Self.editKeyPrefix) else { return false }
        if let id = UUID(uuidString: String(key.dropFirst(Self.editKeyPrefix.count))) { beginEditing(id) }
        return true
    }
}

/// 界面每次重算时拿同一份 `AgentChatFeed`（跟随状态、编辑草稿在它身上）；换了模型才换一份。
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
