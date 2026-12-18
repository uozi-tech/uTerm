import CoreGraphics
import Foundation
import Observation
import SwiftUI

/// 控制台的聊天整段画成一个 Metal 文档（`AgentTranscriptMetalMessages`）时的那一份 `AgentTranscriptFeed`（两端共用）：
/// 把 `ConsoleChatItem` 换成记录的条目，管跟着末尾与「新消息」、视口上面还有没处理的卡片，接住长按菜单。
/// 槽里画什么（卡片、附件、你的消息下面那一行）由平台给（`slotContent`）。
///
/// 每条换成：
/// - 你的消息：字是文档里的气泡（能和别的消息一起选）；附件、下面那一行（回执、已编辑、时间、编辑 / 撤回、插进这一轮 /
///   打断）各是一个槽。撤回了的只剩下面那一行。
/// - Claude 的消息与提醒：说话人那一行（「Claude」「Claude 提醒」加时间，不可选）、正文（裸的网址、路径写成链接，
///   `ConsoleAutolink`）、附件（槽）。
/// - 计划卡片、还没答的权限请求：一个槽（原来的卡片）；答过的权限、状态行：文档里一行淡字。
@MainActor
@Observable
final class ConsoleChatFeed: AgentTranscriptFeed {
    nonisolated enum Slot: Hashable, Sendable {
        case plan(String)
        case permission(String)
        case attachments(String)
        /// 你的消息下面那一行。
        case footer(String)

        var itemID: String {
            switch self {
            case .plan(let id), .permission(let id), .attachments(let id), .footer(let id): return id
            }
        }

        var id: String {
            switch self {
            case .plan(let id): return "console-plan:\(id)"
            case .permission(let id): return "console-permission:\(id)"
            case .attachments(let id): return "console-files:\(id)"
            case .footer(let id): return "console-footer:\(id)"
            }
        }

        init?(id: String) {
            guard let colon = id.firstIndex(of: ":") else { return nil }
            let item = String(id[id.index(after: colon)...])
            switch id[..<colon] {
            case "console-plan": self = .plan(item)
            case "console-permission": self = .permission(item)
            case "console-files": self = .attachments(item)
            case "console-footer": self = .footer(item)
            default: return nil
            }
        }
    }

    /// 文档条目的编号：`<消息编号>#<哪一块>`（消息编号是小写 UUID，没有 `#`）。
    nonisolated static func entryID(_ itemID: String, _ part: String) -> String { itemID + "#" + part }
    /// 文档条目（行）的编号是哪一条消息的。
    nonisolated static func itemID(ofEntry entryID: String) -> String {
        entryID.firstIndex(of: "#").map { String(entryID[..<$0]) } ?? entryID
    }

    /// 消息从哪来（Mac `ConsoleChatHub.items`，iOS `ConsoleRemoteChat.items`）；读它的地方跟着它变。
    private let source: () -> [ConsoleChatItem]
    /// 前面还有没同步过来的（iOS 只同步最近一页）：最上面一行「更早的记录在 Mac 上看」。
    private let hasEarlier: () -> Bool
    /// 平台给的：一个槽里画什么（第二个参数是那一条消息）。
    @ObservationIgnored var slotContent: ((Slot, ConsoleChatItem) -> AnyView)?
    /// 长按你的消息那个气泡时菜单里的项（iOS：拷贝文字 / 编辑 / 撤回）；给了它，气泡就是可点的框。
    @ObservationIgnored var userMessageMenu: ((ConsoleChatItem) -> [MarkdownMenuItem])?
    /// 长按 Claude 的消息时菜单里追加的项（iOS：拷贝文字）。
    @ObservationIgnored var claudeMessageMenu: ((ConsoleChatItem) -> [MarkdownMenuItem])?
    /// 状态行带不带时间（Mac 带，iOS 原来不带）。
    @ObservationIgnored var statusShowsTime = true
    /// 文档的正文字号（你的消息按它量气泡宽）。
    @ObservationIgnored var bodySize: CGFloat = 14

    private(set) var hasNewBelow = false
    @ObservationIgnored private(set) var followsTail = true
    /// 跟着底部时看到的最后一条：往上翻着时之后来的（不算状态行，`ConsoleUnseenMessages`）才亮「新消息」。
    @ObservationIgnored private(set) var lastSeenID: String?
    /// 视口里看得见的几条（宿主报的可见范围换成消息编号）：「待你处理 ↑」只读它。
    let visibleRows = ConsoleVisibleRows()
    @ObservationIgnored private var slots: Slots!

    init(items: @escaping () -> [ConsoleChatItem], hasEarlier: @escaping () -> Bool = { false }) {
        source = items
        self.hasEarlier = hasEarlier
        slots = Slots(owner: self)
        lastSeenID = items().last?.id
    }

    /// 此刻的消息。
    var messages: [ConsoleChatItem] { source() }

    // MARK: 条目

    @ObservationIgnored private var cache: [String: (message: ConsoleChatItem, items: [AgentTranscriptItem])] = [:]

    /// 上一次拼条目时的最后一条：换成了你自己发的一条，不管翻到哪里都回到底部（同原来），在协调器看跟不跟之前定。
    @ObservationIgnored private var lastMessageID: String?

    var items: [AgentTranscriptItem] {
        let messages = source()
        if let last = messages.last, last.id != lastMessageID {
            if lastMessageID != nil, last.role == .user { setFollowsTail(true) }
            lastMessageID = last.id
        }
        var items: [AgentTranscriptItem] = []
        items.reserveCapacity(messages.count * 2 + 1)
        let start = window.start(of: messages, id: \.id)
        // 手机上只同步了最近一页：载到了同步来的第一条，最上面说一句（还没载到时顶上是「加载更早的消息」）。
        if hasEarlier(), start == 0 {
            items.append(AgentTranscriptItem(id: "console-earlier", kind: .status(.init(
                text: String(localized: "更早的记录在 Mac 上看", comment: "iOS 控制台：只同步了最近一页"), symbol: ""))))
        }
        for message in messages[start...] {
            if let cached = cache[message.id], cached.message == message {
                items += cached.items
                continue
            }
            let fresh = Self.items(of: message, statusShowsTime: statusShowsTime)
            cache[message.id] = (message, fresh)
            items += fresh
        }
        if cache.count > messages.count + 64 {
            let ids = Set(messages.map(\.id))
            cache = cache.filter { ids.contains($0.key) }
        }
        return items
    }

    /// 一条消息换成的条目（见类型的说明）。
    static func items(of message: ConsoleChatItem, statusShowsTime: Bool) -> [AgentTranscriptItem] {
        let id = message.id
        let time = message.date.formatted(date: .omitted, time: .shortened)
        func slot(_ slot: Slot) -> AgentTranscriptItem { AgentTranscriptItem(id: entryID(id, slot.id), kind: .slot(slot.id)) }
        switch message.kind {
        case .status:
            let text = statusShowsTime ? message.text + " · " + time : message.text
            return [AgentTranscriptItem(id: entryID(id, "status"), kind: .status(.init(text: text, symbol: "")))]
        case .plan:
            return message.plan == nil ? [] : [slot(.plan(id))]
        case .permission:
            guard let request = message.permission else { return [] }
            guard let verdict = message.verdict else { return [slot(.permission(id))] }
            let symbol = verdict == "allow" ? "checkmark.shield" : verdict == "deny" ? "xmark.shield" : "shield"
            return [AgentTranscriptItem(id: entryID(id, "verdict"), kind: .status(.init(
                text: ConsoleCopy.permissionVerdict(verdict, tool: request.toolName), symbol: symbol)))]
        case .message, .notify:
            var items: [AgentTranscriptItem] = []
            if message.role == .user {
                if message.recalled != true {
                    if !message.text.isEmpty {
                        items.append(AgentTranscriptItem(id: entryID(id, "text"), kind: .userText(message.text)))
                    }
                    if !message.attachments.isEmpty { items.append(slot(.attachments(id))) }
                }
                items.append(slot(.footer(id)))
            } else {
                let notify = message.kind == .notify
                let speaker = notify ? String(localized: "Claude 提醒", comment: "控制台聊天：主动提醒的标签")
                                     : String(localized: "Claude", comment: "控制台聊天：回复者")
                items.append(AgentTranscriptItem(id: entryID(id, "speaker"), kind: .speaker(.init(
                    text: speaker + "  " + time, symbol: notify ? "bell" : "sparkles"))))
                if !message.text.isEmpty {
                    items.append(AgentTranscriptItem(id: entryID(id, "text"),
                                                     kind: .assistantText(ConsoleAutolink.markdown(message.text))))
                }
                if !message.attachments.isEmpty { items.append(slot(.attachments(id))) }
            }
            return items
        }
    }

    // MARK: 跟着末尾

    func setFollowsTail(_ follows: Bool) {
        followsTail = follows
        guard follows else { return }
        lastSeenID = source().last?.id
        if hasNewBelow { hasNewBelow = false }
    }

    /// 末尾接上了内容、而用户正往上翻着：之后来的有不是状态行的，亮「新消息」。
    func didGrow() {
        guard !followsTail, !hasNewBelow, ConsoleUnseenMessages.count(in: source(), after: lastSeenID) > 0 else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.followsTail else { return }
            self.hasNewBelow = true
        }
    }

    /// 自己发了一条：滚到底、跟着走。
    func willSend() {
        setFollowsTail(true)
    }

    /// 宿主报的视口里看得见的条目（文档的行）。
    func visibleRowsChanged(_ rowIDs: [String]) {
        visibleRows.replace(Set(rowIDs.map(Self.itemID(ofEntry:))))
    }

    /// 排在看得见的第一条前面、等你处理的卡片（离视口近的在前，`ConsolePendingCards`）。
    var pendingAbove: [String] {
        ConsolePendingCards.above(in: source(), visible: visibleRows.ids)
    }

    /// 跳到一张卡片（「待你处理 ↑」）：还没载进来就先把它那一段载进来，文档换好了再滚过去（`reveal` 找不到那一条时
    /// 协调器记着，下一次换上文档后再滚）。
    func jump(toCard itemID: String, reveal: (String) -> Void) {
        let messages = source()
        if let index = messages.firstIndex(where: { $0.id == itemID }) { window.include(index, of: messages, id: \.id) }
        cardEntryID(itemID).map(reveal)
    }

    /// 一张卡片（计划、没答的权限）在文档里的条目编号（「待你处理 ↑」跳过去）。
    func cardEntryID(_ itemID: String) -> String? {
        guard let message = message(itemID) else { return nil }
        switch message.kind {
        case .plan: return Self.entryID(itemID, Slot.plan(itemID).id)
        case .permission: return Self.entryID(itemID, Slot.permission(itemID).id)
        default: return nil
        }
    }

    // MARK: 记录的接口里聊天用不到的

    /// 一打开只交最近一页消息，往上翻再往前接（`ChatTailWindow`，几个聊天共用）。
    @ObservationIgnored let window = ChatTailWindow()

    var reachedStart: Bool { window.start(of: source(), id: \.id) == 0 }
    func loadEarlier() async { window.loadEarlier(source(), id: \.id) }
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
    /// 拖动记录一拖就收键盘（同原来 iOS 控制台的 `.immediately`：输入框挂在 safeAreaInset 里，跟着手指收要拖过整块
    /// 输入区再滑进键盘才收得掉）。
    var keyboardDismissOnDrag: AgentTranscriptKeyboardDismiss { .immediately }
    /// 停下来时离底边这么近算「在底上」，接着跟（iOS 原来的 `followTolerance` 40；Mac 由视图设成原来的 96）。
    @ObservationIgnored var followTolerance: CGFloat = 40
    var reportsVisibleRows: Bool { true }
    func loadLater() async {}
    func subagentLink(for call: AgentToolCall) -> AgentSubagentLink? { nil }
    func isGroupable(_ call: AgentToolCall) -> Bool { false }

    func documentLabels() -> AgentTranscriptDocument.Labels {
        var labels = AgentTranscriptDocument.Labels.current
        let size = bodySize
        labels.bubbleWidth = { AgentTranscriptArtDrawing.bubbleWidth($0, bodySize: size) }
        labels.codeBubbleWidth = { AgentTranscriptArtDrawing.codeBubbleWidth($0) }
        labels.assistantSpeaker = ""
        return labels
    }

    // MARK: 槽

    var slotSource: (any MarkdownDocumentSlotSource)? { slots }

    func message(_ id: String) -> ConsoleChatItem? {
        source().last { $0.id == id }
    }

    /// 槽的内容版本：卡片换了状态、回执变了、附件变了，重量高度。
    func slotVersion(_ slot: Slot) -> Int {
        guard let message = message(slot.itemID) else { return 0 }
        var hasher = Hasher()
        switch slot {
        case .plan:
            hasher.combine(String(describing: message.plan))
            hasher.combine(String(describing: message.itemStates))
            hasher.combine(message.text)
        case .permission:
            hasher.combine(message.verdict)
            hasher.combine(String(describing: message.permission))
        case .attachments:
            hasher.combine(message.attachments.map(\.id))
        case .footer:
            hasher.combine(message.receipt)
            hasher.combine(message.delivered)
            hasher.combine(message.edited)
            hasher.combine(message.recalled)
            hasher.combine(message.steered)
            hasher.combine(message.leftInTerminal)
            hasher.combine(message.dropped)
            hasher.combine(message.steerable)
            hasher.combine(message.interruptible)
            hasher.combine(message.revisedAfterRead)
        }
        return hasher.finalize()
    }

    private final class Slots: MarkdownDocumentSlotSource {
        unowned let owner: ConsoleChatFeed
        init(owner: ConsoleChatFeed) { self.owner = owner }

        func slotContent(_ id: String) -> AnyView? {
            guard let slot = Slot(id: id), let message = owner.message(slot.itemID) else { return nil }
            return owner.slotContent?(slot, message)
        }

        func slotVersion(_ id: String) -> Int {
            guard let slot = Slot(id: id) else { return 0 }
            return owner.slotVersion(slot)
        }
    }

    // MARK: 长按菜单

    func menuItems(itemID: String) -> [MarkdownMenuItem] {
        guard let message = message(Self.itemID(ofEntry: itemID)), message.kind == .message || message.kind == .notify,
              message.recalled != true else { return [] }
        return (message.role == .user ? userMessageMenu : claudeMessageMenu)?(message) ?? []
    }

    /// 你的消息那个气泡是可点的框（只为长按菜单：长按气泡只出菜单、不选字）。
    func clickBoxes() -> (boxes: [(itemID: String, frame: @Sendable (CGRect) -> CGRect)], symbol: String, help: String)? {
        guard userMessageMenu != nil else { return nil }
        let size = bodySize
        var boxes: [(itemID: String, frame: @Sendable (CGRect) -> CGRect)] = []
        let messages = source()
        for message in messages[window.start(of: messages, id: \.id)...]
            where message.role == .user && message.recalled != true && !message.text.isEmpty
            && (message.kind == .message || message.kind == .notify) {
            let width = AgentTranscriptArtDrawing.bubbleWidth(message.text, bodySize: size)
            let frame: @Sendable (CGRect) -> CGRect = { band in
                AgentTranscriptDocument.bubbleFrame(textWidth: width, band: band)
            }
            boxes.append((itemID: Self.entryID(message.id, "text"), frame: frame))
        }
        return boxes.isEmpty ? nil : (boxes: boxes, symbol: "", help: "")
    }
}

/// 控制台的消息里没写成 Markdown 链接的网址、文件路径：拼文档时写成显式的链接（核心不认裸网址、路径）。
/// 认法同原来的 `MarkdownAutolink`（网址 `http(s)://`；路径的规则偏保守，只有文件名的只在行内代码里认）；路径写成
/// `uterm-path:` 地址，点了交给控制台的 `ConsoleLinkOpener` 按控制台的目录解析。围栏代码块、已经是链接的、
/// 尖括号自动链接、行内代码里不是路径的，都原样不动。
nonisolated enum ConsoleAutolink {
    static func markdown(_ text: String) -> String {
        // 绝大多数回复不含 `/`、`://`：整段原样（不逐行切）。
        guard text.contains("/") || text.contains("`") else { return text }
        var result: [Substring] = []
        var fence: (character: Character, count: Int)?
        var changed = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop { $0 == " " }
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let run = trimmed.prefix { $0 == marker }.count
                if run >= 3 {
                    if let open = fence {
                        if open.character == marker, run >= open.count { fence = nil }
                    } else {
                        fence = (marker, run)
                    }
                    result.append(line)
                    continue
                }
            }
            if fence != nil || line.hasPrefix("    ") {
                result.append(line)
                continue
            }
            let linked = self.line(String(line))
            if linked != String(line) { changed = true }
            result.append(Substring(linked))
        }
        return changed ? result.joined(separator: "\n") : text
    }

    /// 一行（不在围栏里）：行内代码、已有的链接原样；别的地方的网址、路径写成链接；整段行内代码是路径的整段做成链接。
    static func line(_ line: String) -> String {
        var output = ""
        var index = line.startIndex
        var plain = ""
        func flushPlain() {
            guard !plain.isEmpty else { return }
            for segment in MarkdownAutolink.segments(in: plain, paths: true) {
                if let link = segment.link, let url = link.url {
                    output += "[" + escaped(segment.text) + "](<" + destination(url) + ">)"
                } else {
                    output += segment.text
                }
            }
            plain = ""
        }
        while index < line.endIndex {
            let character = line[index]
            if character == "`" {
                // 行内代码：同样长的一串反引号收尾；收不了就当普通字。
                let run = line[index...].prefix { $0 == "`" }
                let after = line.index(index, offsetBy: run.count)
                if let close = line[after...].range(of: String(run)) {
                    flushPlain()
                    let code = String(line[after..<close.lowerBound])
                    let span = String(line[index..<close.upperBound])
                    if let link = MarkdownAutolink.inlineCode(code, paths: true), let url = link.url {
                        output += "[" + span + "](<" + destination(url) + ">)"
                    } else {
                        output += span
                    }
                    index = close.upperBound
                    continue
                }
                plain += String(run)
                index = after
                continue
            }
            if character == "[", let end = existingLinkEnd(in: line, from: index) {
                flushPlain()
                output += line[index..<end]
                index = end
                continue
            }
            if character == "<", let close = line[index...].firstIndex(of: ">"),
               line[line.index(after: index)..<close].contains(":") {
                flushPlain()
                output += line[index...close]
                index = line.index(after: close)
                continue
            }
            plain.append(character)
            index = line.index(after: index)
        }
        flushPlain()
        return output
    }

    /// `[文字](地址)` 或 `![文字](地址)` 的末尾（`index` 指着 `[`）；不是链接为 nil。
    private static func existingLinkEnd(in line: String, from index: String.Index) -> String.Index? {
        guard let closeText = line[index...].firstIndex(of: "]") else { return nil }
        let open = line.index(after: closeText)
        guard open < line.endIndex, line[open] == "(", let closeURL = line[open...].firstIndex(of: ")") else { return nil }
        return line.index(after: closeURL)
    }

    /// 链接文字里会被当成标记的字符前面加反斜杠。
    private static func escaped(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\[]*_`<>".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    /// 尖括号地址里不能有的字符编码掉。
    private static func destination(_ url: URL) -> String {
        url.absoluteString.replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E")
            .replacingOccurrences(of: " ", with: "%20")
    }
}
