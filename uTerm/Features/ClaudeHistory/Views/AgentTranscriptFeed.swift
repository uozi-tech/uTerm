import CoreGraphics
import Foundation

/// 整段对话画成一个 Metal 文档（`AgentTranscriptMetalMessages`）时，协调器从哪里拿东西、往哪里报：条目、往前 / 往后读一页、
/// 跟着末尾与「有新消息」、搜索命中。会话记录（`AgentTranscriptModel`）与聊天（`AgentChatFeed`）各实现一份，协调器、
/// 宿主、跟随与胶囊只有一份。
///
/// 聊天另用到几样（都有默认的「没有」）：嵌入槽（审批卡、思考中、正在编辑的一条）、点一条消息、右键追加项、悬停露小图标、
/// 读屏项的补充（你说的话是个按钮）、自己的键。
@MainActor
protocol AgentTranscriptFeed: AnyObject {
    var items: [AgentTranscriptItem] { get }
    /// 前面没有更早的了。
    var reachedStart: Bool { get }
    /// 后面读到末尾了（从搜索命中处打开的，往后一页页读到末尾才是）。
    var reachedEnd: Bool { get }
    var isLoading: Bool { get }
    var isLoadingLater: Bool { get }
    var errorMessage: String? { get }
    var laterErrorMessage: String? { get }

    /// 用户停在底上、跟着新内容走。
    var followsTail: Bool { get }
    /// 末尾来了新内容，而用户正往上翻着：底部的「有新消息」。
    var hasNewBelow: Bool { get }
    /// 界面报的：用户停在底上没有（回到底了把「有新消息」消掉）。
    func setFollowsTail(_ follows: Bool)

    func loadEarlier() async
    func loadLater() async

    /// 高亮的那一条（搜索命中）；要界面滚过去时 `focusGeneration` 加一。
    var highlightedItemID: String? { get }
    var focusGeneration: Int { get }

    /// 对上了几个子代理的记录（变了要重拼文档：入口出来了）。
    var subagentCount: Int { get }
    func subagentLink(for call: AgentToolCall) -> AgentSubagentLink?
    /// 这次工具调用能不能和相邻的并成一组（会话记录：派了子代理、对上了记录的单独一行；聊天：每次一行，同原来一张卡一次）。
    func isGroupable(_ call: AgentToolCall) -> Bool

    /// 拼文档用的几句字与量法（会话记录、聊天各自的字号与称呼）。
    func documentLabels() -> AgentTranscriptDocument.Labels
    /// 一条消息也没有时底下那一行「这个会话里没有可显示的消息。」（聊天的空状态在文档外面）。
    var showsEmptyNote: Bool { get }
    /// 视口变矮（输入区上面多了排队的一条）时停在底上的留在底上（聊天）。
    var keepsEndOnResize: Bool { get }
    /// 手机上拖着滚时键盘怎么收（Agent：跟着手指收，同之前 `scrollDismissesKeyboard(.interactively)`；控制台：一拖就收，
    /// 同之前的 `.immediately`）。
    var keyboardDismissOnDrag: AgentTranscriptKeyboardDismiss { get }
    /// 用户自己滚、停下来时离底边多近还算「在底上」（控制台放宽，见 `ConsoleChatFeed.followTolerance`）。
    var followTolerance: CGFloat { get }
    /// 读完了的文档最后垫一点（`AgentTranscriptArt.Kind.spacer`）：最后一条消息的那一块只是它自己，按块算的框
    /// （聊天：气泡）才对得上。会话记录不垫（画面不变）。
    var endsWithSpacer: Bool { get }

    /// 嵌入槽里放什么。
    var slotSource: (any MarkdownDocumentSlotSource)? { get }
    /// 在这一条的框（`clickBoxes`）里点了一下。
    func clicked(itemID: String)
    /// 右键（没选中字时）点在这一条上，菜单里追加的项。
    func menuItems(itemID: String) -> [MarkdownMenuItem]
    /// 可点的框：哪几条、各自的框怎么从那一条在一栏里占的那一条算出来，悬停时露的图标与提示。
    func clickBoxes() -> (boxes: [(itemID: String, frame: @Sendable (CGRect) -> CGRect)], symbol: String, help: String)?
    /// 读屏的一项是这一条消息的字时，换成别的样子（聊天：你说的话是「点按编辑」的按钮）。nil = 不换。
    func accessibilityEntry(_ entry: MarkdownAccessibilityEntry, itemID: String) -> MarkdownAccessibilityEntry?
    /// 不是记录自己的键（展开、往前读……）时交给它；返回是否认得。
    func keyPressed(_ key: String) -> Bool
    /// 末尾接上了内容，而这一次没跟到底（记录自己在读到新条目时就记下了「有新消息」，不用这个）。
    func didGrow()
    /// 要不要视口里看得见的行（控制台：「待你处理 ↑」）。
    var reportsVisibleRows: Bool { get }
    /// 视口里看得见的几行（文档的行编号）变了。
    func visibleRowsChanged(_ rowIDs: [String])
}

extension AgentTranscriptFeed {
    var showsEmptyNote: Bool { true }
    var keepsEndOnResize: Bool { false }
    var keyboardDismissOnDrag: AgentTranscriptKeyboardDismiss { .never }
    var followTolerance: CGFloat { 4 }
    var endsWithSpacer: Bool { false }
    var reportsVisibleRows: Bool { false }
    func visibleRowsChanged(_ rowIDs: [String]) {}
    func isGroupable(_ call: AgentToolCall) -> Bool { subagentLink(for: call) == nil }
    var slotSource: (any MarkdownDocumentSlotSource)? { nil }
    func clicked(itemID: String) {}
    func menuItems(itemID: String) -> [MarkdownMenuItem] { [] }
    func clickBoxes() -> (boxes: [(itemID: String, frame: @Sendable (CGRect) -> CGRect)], symbol: String, help: String)? { nil }
    func accessibilityEntry(_ entry: MarkdownAccessibilityEntry, itemID: String) -> MarkdownAccessibilityEntry? { nil }
    func keyPressed(_ key: String) -> Bool { false }
    func didGrow() {}

    /// 会话记录的字（界面语言），你说的话按 Mac 的正文量气泡宽。
    func documentLabels() -> AgentTranscriptDocument.Labels {
        var labels = AgentTranscriptDocument.Labels.current
        labels.bubbleWidth = { AgentTranscriptArtDrawing.bubbleWidth($0) }
        labels.codeBubbleWidth = { AgentTranscriptArtDrawing.codeBubbleWidth($0) }
        return labels
    }
}

extension AgentTranscriptModel: AgentTranscriptFeed {
    var subagentCount: Int { subagentLinks.count }
}

/// 手机上拖着滚时键盘怎么收（`AgentTranscriptFeed.keyboardDismissOnDrag`）。
nonisolated enum AgentTranscriptKeyboardDismiss: Sendable {
    case never, interactively, immediately
}
