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
    /// 这次工具调用能不能和相邻的并成一组（会话记录：派了子代理、对上了记录的单独一行；聊天：每次一行）。
    func isGroupable(_ call: AgentToolCall) -> Bool
    /// 过程收不收起来（`AgentTranscriptLayout.buildFolded`）：Code 的会话和历史记录收，侧栏的 Agent、控制台的聊天不收。
    var foldsProcess: Bool { get }
    /// 点一个子代理能做什么。
    var runActions: AgentRunActions { get }

    /// 拼文档用的几句字。气泡多宽由协调器按文档的字号量，不在这里给。
    func documentLabels() -> AgentTranscriptDocument.Labels
    /// 嵌入槽里放什么。
    var slotSource: (any MarkdownDocumentSlotSource)? { get }
    /// 在这一条的框（`clickableItems`）里点了一下。
    func clicked(itemID: String)
    /// 右键（没选中字时）点在这一条上，菜单里追加的项。
    func menuItems(itemID: String) -> [MarkdownMenuItem]
    /// 哪几条你说的话可点（框就是它的气泡，`AgentTranscriptDocument.bubbleBox(ofItem:)`），悬停时露的图标与提示。
    func clickableItems() -> (itemIDs: [String], symbol: String, help: String)?
    /// 读屏的一项是这一条消息的字时，换成别的样子（聊天：你说的话是「点按编辑」的按钮）。nil = 不换。
    func accessibilityEntry(_ entry: MarkdownAccessibilityEntry, itemID: String) -> MarkdownAccessibilityEntry?
    /// 不是记录自己的键（展开、往前读……）时交给它；返回是否认得。
    func keyPressed(_ key: String) -> Bool
    /// 条目变了，文档还没换、跟不跟末尾还没定（控制台：自己发了一条就回到底部）。
    func itemsWillChange()
    /// 末尾接上了内容，而这一次没跟到底（记录自己在读到新条目时就记下了「有新消息」，不用这个）。
    func didGrow()
    /// 要不要视口里看得见的行（控制台：「待你处理 ↑」）。
    var reportsVisibleRows: Bool { get }
    /// 视口里看得见的几行（文档的行编号）变了。
    func visibleRowsChanged(_ rowIDs: [String])
    /// 往前接的下一页里有哪些槽：先量好（`MarkdownDocumentSlots.measureAhead`）。
    func slotsInEarlierPage() -> [String]
    /// 正在某个槽里打字（控制台计划卡片的「其他」）：这期间不跟着末尾。
    var isWritingInSlot: Bool { get }
    /// 打字的那一块在哪。
    var heldArea: MarkdownHeldArea? { get }
}

extension AgentTranscriptFeed {
    var foldsProcess: Bool { false }
    var runActions: AgentRunActions { AgentRunActions() }
    var reportsVisibleRows: Bool { false }
    func visibleRowsChanged(_ rowIDs: [String]) {}
    func slotsInEarlierPage() -> [String] { [] }
    var isWritingInSlot: Bool { false }
    var heldArea: MarkdownHeldArea? { nil }
    func isGroupable(_ call: AgentToolCall) -> Bool { subagentLink(for: call) == nil }
    var slotSource: (any MarkdownDocumentSlotSource)? { nil }
    func clicked(itemID: String) {}
    /// 在卡片上点的一下：显示的是一句人话，实际发给它的原文在这里拷。
    func menuItems(itemID: String) -> [MarkdownMenuItem] {
        guard let item = items.first(where: { $0.id == itemID }), case .sent(let note) = item.kind else { return [] }
        return [MarkdownMenuItem(title: String(localized: "拷贝原文", comment: "右键菜单：拷贝点卡片时实际发出去的文字")) { AgentHistoryPasteboard.copy(note.original) }]
    }
    func clickableItems() -> (itemIDs: [String], symbol: String, help: String)? { nil }
    func accessibilityEntry(_ entry: MarkdownAccessibilityEntry, itemID: String) -> MarkdownAccessibilityEntry? { nil }
    func keyPressed(_ key: String) -> Bool { false }
    func itemsWillChange() {}
    func didGrow() {}

    func documentLabels() -> AgentTranscriptDocument.Labels { .current }
}

extension AgentTranscriptModel: AgentTranscriptFeed {
    var foldsProcess: Bool { true }
    var subagentCount: Int { subagentLinks.count }
}

/// 聊天（Agent、控制台）的数据源：消息都在手里，没有后半截、读取状态、搜索命中、子代理；往前的在 `window` 里一页页交。
/// 槽由它自己给。跟随与「有新消息」的规则两边不同（控制台要数没看过的），各写各的。
@MainActor
protocol AgentTranscriptChatFeed: AgentTranscriptFeed, MarkdownDocumentSlotSource {}

extension AgentTranscriptChatFeed {
    var reachedEnd: Bool { true }
    var isLoading: Bool { false }
    var isLoadingLater: Bool { false }
    var errorMessage: String? { nil }
    var laterErrorMessage: String? { nil }
    var highlightedItemID: String? { nil }
    var focusGeneration: Int { 0 }
    var subagentCount: Int { 0 }
    func loadLater() async {}
    func subagentLink(for call: AgentToolCall) -> AgentSubagentLink? { nil }
    func isGroupable(_ call: AgentToolCall) -> Bool { false }
    var slotSource: (any MarkdownDocumentSlotSource)? { self }
}

/// 界面每次重算时拿同一份数据源（跟随状态、编辑草稿在它身上）；换了模型才换一份。
@MainActor
final class ChatFeedCache<Owner: AnyObject, Feed> {
    private let make: @MainActor (Owner) -> Feed
    private var feed: Feed?
    private weak var owner: Owner?

    init(make: @escaping @MainActor (Owner) -> Feed) { self.make = make }

    func feed(for owner: Owner) -> Feed {
        if let feed, self.owner === owner { return feed }
        let feed = make(owner)
        self.feed = feed
        self.owner = owner
        return feed
    }
}

/// 界面怎么待这份文档（不随内容变）：外壳按自己是记录还是聊天给 `AgentTranscriptMetalMessages`。
nonisolated struct AgentTranscriptBehavior: Sendable {
    /// 手机上拖着滚时键盘怎么收。
    nonisolated enum KeyboardDismiss: Sendable {
        case never, interactively, immediately
    }

    /// 一条消息也没有时底下说一句「这个会话里没有可显示的消息。」（聊天的空状态在文档外面）。
    var showsEmptyNote = true
    /// 字滚到底部安全区下面（手机的 Home 条）。下面是输入区的不行：输入区的高度不变成这个视图的安全区，最后几条会被它盖住。
    var underlapsBottomSafeArea = true
    /// 视口变矮（键盘上来、输入区上面多了排队的一条）时停在底上的留在底上。
    var keepsEndOnResize = false
    /// 跟着末尾时就算在底上，不看停在哪。会话记录从命中处打开、往后一页页读时不能这样，会被拉到底。
    var countsFollowingAsAtEnd = false
    /// 用户自己滚、停下来时离底边多近还算在底上。
    var followTolerance: CGFloat = 4
    /// 文档最后垫一点（`AgentTranscriptArt.Kind.spacer`），页面在它的顶上收尾：最后一条下面紧挨着输入区。
    var endsWithSpacer = false
    var keyboardDismissOnDrag = KeyboardDismiss.never

    static let transcript = AgentTranscriptBehavior()

    static func chat(followTolerance: CGFloat = 4, keyboardDismissOnDrag: KeyboardDismiss = .never) -> AgentTranscriptBehavior {
        AgentTranscriptBehavior(showsEmptyNote: false, underlapsBottomSafeArea: false, keepsEndOnResize: true,
                                countsFollowingAsAtEnd: true, followTolerance: followTolerance, endsWithSpacer: true,
                                keyboardDismissOnDrag: keyboardDismissOnDrag)
    }
}
