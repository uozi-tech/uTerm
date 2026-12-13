import SwiftUI
import UDesignKit

/// 历史会话对话记录的正文（两端共用一份）：滚动列表、每一行、工具调用折成的组。样子同 Claude Code Desktop：
/// 你说的话靠右一块气泡、回答直接排、工具调用 / 思考 / 输出都是一行可展开的灰字，不标「你」「Claude」。
///
/// 标题行各端自己画（Mac 是 `AgentTranscriptPane`，iOS 是 `ClaudeTranscriptView`）。两端的差别只有
/// 尺寸与几处交互，放在 `AgentTranscriptStyle`；真正不同的几个小件两端各有一份同名的：
/// `AgentTranscriptMarkdown`（两端的 Markdown 排版不是同一套）、`AgentSubagentEntry`、`AgentNewMessagesPill`，
/// 以及 `agentTranscriptCopyMenu` / `agentHistoryPressStyle` / `agentHistoryScrollChrome` 三个修饰。
struct AgentTranscriptMessages: View {
    let transcript: AgentTranscriptModel
    let onOpenSubagent: (AgentSubagentLink) -> Void

    /// 展开了哪些块：每个键单独可观察，展开一块只重画那一块，不让所有已建出来的行都重算。
    @State private var expansion = AgentTranscriptExpansion()
    /// 排好的行按条目缓存：body 因为跟随末尾、高亮、新消息提示重算时不把所有条目重排一遍。
    @State private var layoutCache = AgentTranscriptLayoutCache()
    @State private var pendingAnchor: String?

    private let style = AgentTranscriptStyle.platform
    private static var bottomID: String { "agent-transcript-bottom" }

    var body: some View {
        // 第一页回来之前不挂滚动视图，只露读取中 / 出错重试那一行。挂上时内容已经在了，`.initialOffset` 一次就停在最后一条；
        // 先挂空的再等第一页进来，内容是在已经挂着的滚动视图里长出来的，它留在顶上不动。
        if transcript.items.isEmpty, !transcript.reachedStart {
            VStack(spacing: 0) {
                AgentTranscriptLoadEarlier(transcript: transcript, loadEarlier: loadEarlier)
                    .frame(maxWidth: 780)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, style.columnPadding)
            .padding(.top, style.topPadding)
            .frame(maxWidth: .infinity)
        } else {
            messages
        }
    }

    private var messages: some View {
        // 连续的工具调用折成一行；派出了子代理的那次单独一行，入口露在外面。
        let layout = layoutCache.layout(for: transcript)
        // 末尾这一段（打开时读进来的那一页，加上之后接在末尾的）从这一行起，整段排。
        let tailStart = layoutCache.eagerTailStart(layout, for: transcript)
        return ScrollViewReader { proxy in
            ScrollView {
                // 末尾这一段每一行都排出来、量过，不进懒栈：懒栈里没建出来的行高度是按已建的行估的，行高不齐时
                //（工具调用折成一行二十几点，一条长回答上千点）估出来的文档高度和真的能差几屏。整份对话都在懒栈里的时候，
                // 打开时滚动视图停到的是「估出来的底」，最后一两条还在视口下面，或者滚过了头、下面空一大片，之后也不再纠正
                //（要等用户动一下滚轮）。打开时只读了末尾那一页，全在这一段里，文档的底是准的（`ClaudeTranscriptOpenAtEndTests`）。
                VStack(alignment: .leading, spacing: style.rowSpacing) {
                    AgentTranscriptLoadEarlier(transcript: transcript, loadEarlier: loadEarlier)
                    // 往前加的页：懒栈，没出现过的行不建。
                    if tailStart > 0 {
                        LazyVStack(alignment: .leading, spacing: style.rowSpacing) {
                            ForEach(layout.rows[..<tailStart]) { row in
                                rowView(row)
                            }
                        }
                    }
                    ForEach(layout.rows[tailStart...]) { row in
                        rowView(row)
                    }
                    AgentTranscriptLoadLater(transcript: transcript)
                    if layout.rows.isEmpty, transcript.reachedStart, transcript.errorMessage == nil {
                        Text("这个会话里没有可显示的消息。")
                            .font(style.font(11))
                            .foregroundStyle(UD.text3)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    }
                    // 跟到底时滚到这里。底部留白由它和上面的间距承担：锚点下面再垫 padding，
                    // `scrollTo(_, anchor: .bottom)` 就永远差这一截（见 `TerminalAgentView`）。
                    Color.clear.frame(height: style.bottomAnchorHeight).id(Self.bottomID)
                }
                // 宽窗口里居中一栏，不铺满。
                .frame(maxWidth: 780)
                .padding(.horizontal, style.columnPadding)
                .padding(.top, style.topPadding)
                .frame(maxWidth: .infinity)
                .scrollBounceOff()
            }
            .agentHistoryScrollChrome()
            // 打开时停在最后一条；内容不满一屏时从顶上排起——只写 `.bottom` 的话短对话会贴着底、上面空一大片。
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .modifier(AgentTranscriptGrowthAnchor(enabled: style.anchorsGrowthToEnd, reachedEnd: transcript.reachedEnd))
            .defaultScrollAnchor(.top, for: .alignment)
            .onChange(of: transcript.prependGeneration) { old, _ in
                // 往前加了一页：留在原来最上面那条（可能和新读进来的调用并成了一组，滚到它所在的那一行）。第一页不用。
                guard old > 0, let anchor = pendingAnchor else { return }
                proxy.scrollTo(layout.rowID(for: anchor), anchor: .top)
            }
            .onChange(of: transcript.focusGeneration) { _, _ in
                focusHighlight(layout, proxy: proxy)
            }
            .onAppear {
                // 从命中处打开的：第一页和滚动视图一起出来，上面的 `onChange` 赶不上，挂上时滚过去。
                if transcript.opensAtHit { focusHighlight(layout, proxy: proxy) }
            }
            .modifier(AgentTranscriptTailFollow(transcript: transcript, proxy: proxy, bottomID: Self.bottomID))
            .overlay(alignment: .bottom) {
                if transcript.hasNewBelow {
                    AgentNewMessagesPill {
                        transcript.setFollowsTail(true)
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                    }
                    .padding(.bottom, 12)
                    .transition(.opacity)
                }
            }
        }
    }

    private func rowView(_ row: AgentTranscriptLayout.Row) -> some View {
        rowView(row.entry, showsTaskLabel: row.startsRun && transcript.subagent != nil)
            // 换了说话的一方：上面多空一点（代替原来的「你」/「Claude」标签）。
            .padding(.top, row.hasGapAbove ? style.turnGap : 0)
            .id(row.id)
    }

    /// 外面包一层 `VStack`：懒栈里每行是一个视图，不是裸 `switch`（裸的走慢路径）。
    private func rowView(_ entry: AgentTranscriptEntry, showsTaskLabel: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            switch entry {
            case .item(let item):
                AgentTranscriptRow(item: item, showsTaskLabel: showsTaskLabel, subagent: subagentLink(item),
                                   onOpenSubagent: onOpenSubagent, isHighlighted: item.id == transcript.highlightedItemID,
                                   expansion: expansion)
            case .tools(let group):
                AgentToolGroupRow(group: group, highlightedID: transcript.highlightedItemID, expansion: expansion)
            }
        }
    }

    private func subagentLink(_ item: AgentTranscriptItem) -> AgentSubagentLink? {
        guard case .toolCall(let call) = item.kind else { return nil }
        return transcript.subagentLink(for: call)
    }

    /// 搜索命中的那一条：在折起来的组里就先展开，再滚到中间（等这一轮布局完）。
    private func focusHighlight(_ layout: AgentTranscriptLayout, proxy: ScrollViewProxy) {
        guard let id = transcript.highlightedItemID else { return }
        var opened: Set<String> = []
        let rowID = layout.reveal(id, expanding: &opened)
        for key in opened { expansion.set(key, true) }
        Task { @MainActor in proxy.scrollTo(rowID, anchor: .center) }
    }

    private func loadEarlier() {
        pendingAnchor = transcript.firstItemID
        // 要往前看：不再跟着末尾走（内容不满一屏时点「加载更早」也不会被拽回底部）。
        transcript.setFollowsTail(false)
        Task { await transcript.loadEarlier() }
    }
}

/// 两端排版上的差别（同 `HostAvatar` 按平台取默认值）：手机上字大一号、留够点按的高度、没有悬停（展开箭头常显）、
/// 长行横着滚（窄屏折行读不了日志）、只有气泡能长按拷贝（长按别的行会和滚动、选字打架）。
nonisolated struct AgentTranscriptStyle: Sendable {
    /// 比 Mac 大几号。
    var textBump: CGFloat
    /// 对话页标题行的标题。
    var titleSize: CGFloat
    /// 标题行下面的横条前面画图标、只排一行（Mac）；手机上不画图标、字多折两行。
    var bannerShowsIcon: Bool
    var columnPadding: CGFloat
    var topPadding: CGFloat
    var bottomAnchorHeight: CGFloat
    /// 可展开那一行的图标宽与图标后的间距；展开的内容缩进到标题文字下面（两者之和）。
    var iconWidth: CGFloat
    var lineSpacing: CGFloat
    var lineMinHeight: CGFloat?
    /// 行与行之间的空（工具调用、思考这些单行之间）。
    var rowSpacing: CGFloat
    /// 回答正文上下再多留的空：大段文字和夹在中间的工具调用行拉开，不贴着。
    var proseInset: CGFloat
    /// 换了说话的一方（你 ↔ Agent）时上面多空的。
    var turnGap: CGFloat
    /// 你说的话、回答的正文字号；nil = 跟外面的 `.font`（手机上是跟着「文字大小」的正文）。
    var proseFont: Font?
    /// 展开箭头只在悬停时出现（Mac）；手机上常显。
    var revealsChevronOnHover: Bool
    var bubbleInset: CGFloat
    var bubbleRadius: CGFloat
    var cardRadius: CGFloat
    /// 气泡、展开卡片的底色。
    var surface: Color
    /// 气泡、展开卡片只描一圈边、不垫灰底（Mac；2026-12-11 用户定：记录里的内容块不用灰底，用边框）。
    var outlinesBlocks: Bool
    /// 工具结果、命令输出的长行折行（Mac）；手机上横着滚。
    var wrapsLongLines: Bool
    /// 每一行（含工具组）都能右键拷贝（Mac）；手机上只有气泡长按拷贝。
    var copiesEveryRow: Bool
    var noticeLineLimit: Int
    /// 内容变高时（往后读了一页、新消息）读到末尾的就贴着底。手机上一直没设，靠 `AgentTranscriptTailFollow` 补滚。
    var anchorsGrowthToEnd: Bool

    var detailIndent: CGFloat { iconWidth + lineSpacing }

    /// 手机上跟着「文字大小」缩放（`Font.scaledSystem`），Mac 上同 `.system(size:)`。
    func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        #if os(macOS)
        // 常规字重的字（工具行、思考、提示）和正文一样细一档，见 `ReadingFont`。
        if weight == .regular { return ReadingFont.font(size: size + textBump) }
        #endif
        return .scaledSystem(size: size + textBump, weight: weight)
    }

    func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .scaledSystem(size: size + textBump, weight: weight, design: .monospaced)
    }

    #if os(macOS)
    // 正文 14（行高 21，见 `MarkdownStyle.transcript`）：照 Claude Code Desktop 的正文档（2026-12-12 用户定），
    // 拉丁字母的字重同它细一档（`ReadingFont`：SF 380，中文苹方常规；同日用户报偏粗，细体又太轻）。
    // 之前 13 读长回答太小、15 又显得大、14.5 偏松（2026-12-11 用户先后报）。工具行、思考大一号。
    // 圆角都放大一档（卡片 12、气泡 18），记录里的块不显得方正。
    static let platform = AgentTranscriptStyle(
        textBump: 1, titleSize: 13, bannerShowsIcon: true, columnPadding: 28, topPadding: 18, bottomAnchorHeight: 4,
        iconWidth: 16, lineSpacing: 8, lineMinHeight: nil, rowSpacing: 12, proseInset: 6, turnGap: 18,
        proseFont: ReadingFont.font(size: 14), revealsChevronOnHover: true,
        bubbleInset: 64, bubbleRadius: 18, cardRadius: 12, surface: UD.fillSoft, outlinesBlocks: true,
        wrapsLongLines: true, copiesEveryRow: true, noticeLineLimit: 2, anchorsGrowthToEnd: true)
    #else
    // 可展开那一行：最小高度 36 加上下各 4 的内边距，点按区 44pt。
    static let platform = AgentTranscriptStyle(
        textBump: 1, titleSize: 14.5, bannerShowsIcon: false, columnPadding: 16, topPadding: 14, bottomAnchorHeight: 2,
        iconWidth: 15, lineSpacing: 8, lineMinHeight: 36, rowSpacing: 8, proseInset: 0, turnGap: 12, proseFont: nil,
        revealsChevronOnHover: false,
        bubbleInset: 40, bubbleRadius: 16, cardRadius: 10, surface: UD.fillFaint, outlinesBlocks: false,
        wrapsLongLines: false, copiesEveryRow: false, noticeLineLimit: 3, anchorsGrowthToEnd: false)
    #endif
}

/// 内容变高时的锚点：读到末尾就贴着底；从命中处打开、后面还没读完时往后加页不把视口拽到底（不然会一页接一页读下去）。
private struct AgentTranscriptGrowthAnchor: ViewModifier {
    let enabled: Bool
    let reachedEnd: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.defaultScrollAnchor(reachedEnd ? .bottom : .top, for: .sizeChanges)
        } else {
            content
        }
    }
}

/// 对话里展开了哪些块（`AgentTranscriptKey` 的键）。每个键一个可观察的小盒子：读的是哪一块就只有那一块跟着它更新；
/// 行拿到的是这个对象（按身份比较），展开别的块时行的输入不变、不重算。
@MainActor
final class AgentTranscriptExpansion {
    @Observable
    final class Slot {
        var isOn = false
    }

    private var slots: [String: Slot] = [:]

    private func slot(_ key: String) -> Slot {
        if let slot = slots[key] { return slot }
        let slot = Slot()
        slots[key] = slot
        return slot
    }

    func isOn(_ key: String) -> Bool { slot(key).isOn }

    func set(_ key: String, _ isOn: Bool) {
        let slot = slot(key)
        if slot.isOn != isOn { slot.isOn = isOn }
    }

    func binding(_ key: String) -> Binding<Bool> {
        Binding(get: { self.isOn(key) }, set: { self.set(key, $0) })
    }
}

/// `AgentTranscriptLayout` 按条目缓存。数组、字典判等先看是不是同一块存储，条目没变时几乎不花时间；变了才重排。
@MainActor
final class AgentTranscriptLayoutCache {
    private var transcriptID: ObjectIdentifier?
    private var items: [AgentTranscriptItem] = []
    private var links: [String: AgentSubagentLink] = [:]
    private var cached: AgentTranscriptLayout?

    func layout(for transcript: AgentTranscriptModel) -> AgentTranscriptLayout {
        let id = ObjectIdentifier(transcript)
        if let cached, transcriptID == id, items == transcript.items, links == transcript.subagentLinks {
            return cached
        }
        let layout = AgentTranscriptLayout(items: transcript.items) { transcript.subagentLink(for: $0) == nil }
        transcriptID = id
        items = transcript.items
        links = transcript.subagentLinks
        cached = layout
        return layout
    }

    /// 末尾整段排的那一段从哪一行起（`AgentTranscriptLayout.eagerTailStart`）。按高度估的分界在打开时定一次、记住那一行：
    /// 之后接上新消息不再重估，行不在整段排与懒栈之间来回搬（搬一次那一行就要拆了重建）。换了会话、打开时那一页变了才重定。
    private var eagerKey: (transcript: ObjectIdentifier, tailStartID: String?)?
    private var eagerAnchor: String?

    func eagerTailStart(_ layout: AgentTranscriptLayout, for transcript: AgentTranscriptModel) -> Int {
        let key = (transcript: ObjectIdentifier(transcript), tailStartID: transcript.tailStartID)
        if let eagerKey, eagerKey == key, let eagerAnchor {
            return layout.eagerTailStart(from: eagerAnchor, heightBudget: .infinity, minimumRows: 0)
        }
        let start = layout.eagerTailStart(from: transcript.tailStartID, heightBudget: Self.heightBudget)
        if start < layout.rows.count {
            eagerKey = key
            eagerAnchor = layout.rows[start].id
        }
        return start
    }
}

extension AgentTranscriptLayoutCache {
    /// 末尾整段排的那一段估到多高就够。要量准的只有打开时视口里的那些行，视口不会比屏幕高：取最高那块屏的高度再放四分之一
    /// （估高对代码块会略偏高，留出余量），不超过 `AgentTranscriptLimits.eagerTailHeight`。原来固定按两块 6K 屏的高度排：
    /// 1080 点高的屏上打开一份记录要多排两三倍的行，带表格的长回答一条就是几十毫秒（2026-12-11 用户报「点了之后过好一会才显示」）。
    static var heightBudget: Double {
        #if os(macOS)
        let tallest = NSScreen.screens.map(\.frame.height).max() ?? 0
        guard tallest > 0 else { return AgentTranscriptLimits.eagerTailHeight }
        return min(AgentTranscriptLimits.eagerTailHeight, Double(tallest) * 1.25)
        #else
        return AgentTranscriptLimits.eagerTailHeight
        #endif
    }
}

// MARK: - 行

/// 对话里的一条（工具调用折成组的不在这里，见 `AgentToolGroupRow`）。
private struct AgentTranscriptRow: View {
    let item: AgentTranscriptItem
    /// 子代理的记录：「用户」那一侧标成「任务」（那是派它的主代理交给它的，不是你说的）。
    let showsTaskLabel: Bool
    /// 这次调用派出的子代理（找得到记录的才有）。
    let subagent: AgentSubagentLink?
    let onOpenSubagent: (AgentSubagentLink) -> Void
    var isHighlighted = false
    let expansion: AgentTranscriptExpansion

    private let style = AgentTranscriptStyle.platform

    var body: some View {
        let isUser = item.role == .user
        VStack(alignment: isUser ? .trailing : .leading, spacing: 4) {
            if showsTaskLabel, isUser {
                Text(AgentHistoryText.subagentTask)
                    .font(style.font(11, weight: .semibold))
                    .foregroundStyle(UD.text3)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .modifier(AgentTranscriptHighlight(isOn: isHighlighted))
        .modifier(AgentTranscriptCopyable(enabled: style.copiesEveryRow && item.hasPlainText) { item.plainText })
    }

    @ViewBuilder private var content: some View {
        switch item.kind {
        case .userText(let text):
            AgentUserBubble(copyText: text) {
                AgentTranscriptMarkdown(text: text)
                    .modifier(AgentProseFont(font: style.proseFont))
                    .textSelection(.enabled)
            }
        case .assistantText(let text):
            AgentTranscriptMarkdown(text: text)
                .modifier(AgentProseFont(font: style.proseFont))
                .textSelection(.enabled)
                .padding(.vertical, style.proseInset)
        case .command(let command):
            AgentUserBubble(copyText: command) {
                Text(verbatim: command)
                    .font(style.mono(12, weight: .medium))
                    .foregroundStyle(UD.text)
                    .textSelection(.enabled)
            }
        case .commandOutput(let output):
            AgentDisclosureLine(systemImage: "text.alignleft", title: String(localized: "输出"),
                                subtitle: output.firstLine, isOpen: expansion.binding(AgentTranscriptKey.open(item.id))) {
                AgentDetailCard {
                    AgentClippedBody(id: item.id, text: output, isError: false, expansion: expansion)
                        .padding(12)
                }
            }
        case .notice(let text):
            Label { Text(verbatim: text) } icon: { Image(systemName: "bell") }
                .font(style.font(11.5))
                .foregroundStyle(UD.text3)
                .lineLimit(style.noticeLineLimit)
        case .thinking(let text):
            AgentDisclosureLine(systemImage: "brain", title: String(localized: "思考"),
                                subtitle: text.firstLine, subtitleIsCode: false,
                                isOpen: expansion.binding(AgentTranscriptKey.open(item.id))) {
                // 不用斜体：中文没有斜体字形，系统硬拧出来的倾斜难读。
                // 去掉首尾空行：思考常以空行结尾，左边那道竖线会空拖一截。
                Text(verbatim: text.text.trimmingCharacters(in: .whitespacesAndNewlines) + (text.isClipped ? "\n…" : ""))
                    .font(style.font(12.5))
                    .lineSpacing(4)
                    .foregroundStyle(UD.text3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                    .padding(.vertical, 2)
                    .overlay(alignment: .leading) { Capsule().fill(UD.border).frame(width: 2.5) }
            }
        case .toolCall, .toolResult:
            AgentToolLine(item: item, subagent: subagent, onOpenSubagent: onOpenSubagent, expansion: expansion)
        case .image:
            Label(String(localized: "图片（不显示）"), systemImage: "photo")
                .font(style.font(11.5))
                .foregroundStyle(UD.text3)
        case .compactSummary(let summary):
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Rectangle().fill(UD.border).frame(height: 1)
                    Text("上下文已压缩")
                        .font(style.font(11, weight: .medium))
                        .foregroundStyle(UD.text3)
                        .fixedSize()
                    Rectangle().fill(UD.border).frame(height: 1)
                }
                AgentDisclosureLine(systemImage: "rectangle.compress.vertical", title: String(localized: "压缩摘要"),
                                    subtitle: summary.firstLine, subtitleIsCode: false,
                                    isOpen: expansion.binding(AgentTranscriptKey.open(item.id))) {
                    AgentDetailCard {
                        AgentClippedBody(id: item.id, text: summary, isError: false, expansion: expansion)
                            .padding(12)
                    }
                }
            }
            .padding(.vertical, 6)
        case .oversized(let bytes):
            Label(AgentHistoryText.oversized(bytes), systemImage: "exclamationmark.circle")
                .font(style.font(11.5))
                .foregroundStyle(UD.text3)
        case .usage:
            EmptyView()
        }
    }
}

/// 展开状态的键（`AgentTranscriptExpansion` 里）。
private enum AgentTranscriptKey {
    static func open(_ id: String) -> String { "\(id).open" }
    static func full(_ id: String) -> String { "\(id).full" }
}

/// 搜索命中的那一条：底色加左边一道线，画在边界外，不挤动排版。
private struct AgentTranscriptHighlight: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        content
            .background {
                if isOn {
                    RoundedRectangle(cornerRadius: AgentTranscriptStyle.platform.cardRadius, style: .continuous)
                        .fill(UD.accentSoft)
                        .overlay(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 1.5).fill(UD.accent).frame(width: 3)
                        }
                        .padding(.horizontal, -8)
                        .padding(.vertical, -5)
                }
            }
            .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// 能拷贝这一条的文字。文字在点的时候才拼（工具组的结果加起来可能有几百 KB，不能每次重画都拼一遍）。
private struct AgentTranscriptCopyable: ViewModifier {
    let enabled: Bool
    let text: () -> String

    func body(content: Content) -> some View {
        if enabled {
            content.agentTranscriptCopyMenu(text)
        } else {
            content
        }
    }
}

/// 你说的话：靠右、宽度贴着内容的一块。左边至少空出一截，长消息也看得出是哪一方。
private struct AgentUserBubble<Content: View>: View {
    let copyText: String
    @ViewBuilder let content: () -> Content

    private let style = AgentTranscriptStyle.platform

    var body: some View {
        // 长消息不量贴身宽度（量一遍要排成一整行，反正会撑满）。`utf8.count` 不用逐字数。
        AgentHuggingWidth(hugs: copyText.utf8.count <= 1_500) {
            content()
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .modifier(AgentBlockSurface(radius: style.bubbleRadius))
                // 每一行都能拷贝的那一端，行上已经有了。
                .modifier(AgentTranscriptCopyable(enabled: !style.copiesEveryRow) { copyText })
        }
        .padding(.leading, style.bubbleInset)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// 可展开的一行灰字：图标、标题、一行摘要、（出错）、展开箭头。工具调用、思考、命令输出都用它。
private struct AgentDisclosureLine<Detail: View>: View {
    let systemImage: String
    let title: String
    var subtitle: String = ""
    /// 摘要是命令、路径这类：用等宽字。
    var subtitleIsCode = true
    var isError = false
    var isExpandable = true
    /// 展开后摘要就在下面：标题行上不再重复（工具组的名字列表下面没有，照留）。
    var keepsSubtitleWhenOpen = false
    /// 图标有方向（如「↳ 结果」）：从右到左的界面语言下跟着镜像。
    var mirrorsIcon = false
    @Binding var isOpen: Bool
    @ViewBuilder let detail: () -> Detail

    @State private var hovering = false
    private let style = AgentTranscriptStyle.platform

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard isExpandable else { return }
                withAnimation(.easeOut(duration: 0.15)) { isOpen.toggle() }
            } label: {
                header
            }
            .agentHistoryPressStyle()
            .onHover { hovering = $0 }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isExpandable ? .isButton : [])
            if isOpen, isExpandable {
                detail()
                    .padding(.leading, style.detailIndent)
            }
        }
    }

    private var header: some View {
        HStack(spacing: style.lineSpacing) {
            Image(systemName: systemImage)
                .flipsForRightToLeftLayoutDirection(mirrorsIcon)
                .font(style.font(11))
                .foregroundStyle(UD.text3)
                .frame(width: style.iconWidth)
            // 常规字重：中文的 medium 在这个字号看着就是粗体，一屏工具行全是粗字，压过了回答正文。
            Text(verbatim: title)
                .font(style.font(12.5))
                .foregroundStyle(UD.text2)
                .fixedSize()
            if !subtitle.isEmpty, keepsSubtitleWhenOpen || !isOpen {
                Text(verbatim: subtitle)
                    .font(subtitleIsCode ? style.mono(11.5) : style.font(12))
                    .foregroundStyle(UD.text3)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if isError {
                Text(AgentHistoryText.toolFailed)
                    .font(style.font(10.5, weight: .medium))
                    .foregroundStyle(UD.danger)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background { Capsule().fill(UD.danger.opacity(0.12)) }
                    .fixedSize()
            }
            if isExpandable {
                Image(systemName: "chevron.forward")
                    .font(style.font(9, weight: .semibold))
                    .foregroundStyle(UD.text4)
                    .disclosureChevronRotation(isOpen)
                    .opacity(!style.revealsChevronOnHover || hovering || isOpen ? 1 : 0)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: style.lineMinHeight)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hovering && isExpandable && style.revealsChevronOnHover ? UD.panelHover : .clear)
        }
        .padding(.horizontal, -6)
        .contentShape(Rectangle())
    }
}

/// 气泡、展开卡片的外形：Mac 上描边，手机上垫底色（`AgentTranscriptStyle.outlinesBlocks`）。
private struct AgentBlockSurface: ViewModifier {
    let radius: CGFloat

    func body(content: Content) -> some View {
        let style = AgentTranscriptStyle.platform
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if style.outlinesBlocks {
            content.overlay { shape.strokeBorder(UD.border, lineWidth: 1) }
        } else {
            content.background { shape.fill(style.surface) }
        }
    }
}

/// 展开后的卡片。
private struct AgentDetailCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let style = AgentTranscriptStyle.platform
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(AgentBlockSurface(radius: style.cardRadius))
    }
}

/// 一次工具调用（或找不到调用的一份结果）：一行，展开是调用的参数和结果。
private struct AgentToolLine: View {
    let item: AgentTranscriptItem
    var subagent: AgentSubagentLink? = nil
    var onOpenSubagent: (AgentSubagentLink) -> Void = { _ in }
    let expansion: AgentTranscriptExpansion

    private let style = AgentTranscriptStyle.platform

    var body: some View {
        let isOpen = expansion.binding(AgentTranscriptKey.open(item.id))
        VStack(alignment: .leading, spacing: 4) {
            switch item.kind {
            case .toolCall(let call):
                let shown = AgentToolPresentation(call)
                let result = call.result.flatMap { shown.showsResult($0) ? $0 : nil }
                AgentDisclosureLine(systemImage: AgentToolSymbol.systemImage(for: call.name), title: shown.label,
                                    subtitle: shown.target, subtitleIsCode: shown.targetIsCode,
                                    isError: call.result?.isError == true,
                                    isExpandable: result != nil || !shown.detail.isEmpty, isOpen: isOpen) {
                    if let checklist = shown.checklist {
                        // 计划画成清单，不垫灰底卡片。
                        VStack(alignment: .leading, spacing: 8) {
                            AgentPlanChecklist(items: checklist)
                            if let result { AgentDetailCard { resultBody(result) } }
                        }
                    } else {
                        AgentDetailCard {
                            if !shown.detail.isEmpty {
                                AgentToolInputText(text: shown.detail, isCode: shown.detailIsCode,
                                                   isCommand: shown.kind == .shell)
                                    .padding(12)
                            }
                            if let result {
                                if !shown.detail.isEmpty { Rectangle().fill(UD.border).frame(height: 1) }
                                resultBody(result)
                            }
                        }
                    }
                }
                if let subagent {
                    AgentSubagentEntry(link: subagent) { onOpenSubagent(subagent) }
                        .padding(.leading, style.detailIndent)
                }
            case .toolResult(let result):
                AgentDisclosureLine(systemImage: "arrow.turn.down.right", title: String(localized: "结果"),
                                    subtitle: result.content.firstLine, isError: result.isError, mirrorsIcon: true, isOpen: isOpen) {
                    AgentDetailCard { resultBody(result) }
                }
            default:
                EmptyView()
            }
        }
    }

    private func resultBody(_ result: AgentToolResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            AgentClippedBody(id: item.id, text: result.content, isError: result.isError, expansion: expansion)
            if result.imageCount > 0 {
                Label(AgentHistoryText.resultImages(result.imageCount), systemImage: "photo")
                    .font(style.font(11))
                    .foregroundStyle(UD.text3)
            }
        }
        .padding(12)
    }
}

/// 计划的展开：一步一行，做完的打勾、正在做的点亮、没做的空圈。
private struct AgentPlanChecklist: View {
    let items: [AgentToolPresentation.ChecklistItem]

    private let style = AgentTranscriptStyle.platform

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: symbol(item.mark))
                        .font(style.font(11))
                        .foregroundStyle(tint(item.mark))
                    Text(verbatim: item.title)
                        .font(style.font(12.5))
                        .foregroundStyle(item.mark == .done ? UD.text3 : UD.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .textSelection(.enabled)
        .padding(.vertical, 2)
    }

    private func symbol(_ mark: AgentToolPresentation.ChecklistItem.Mark) -> String {
        switch mark {
        case .done: "checkmark.circle.fill"
        case .active: "circle.inset.filled"
        case .pending: "circle"
        }
    }

    private func tint(_ mark: AgentToolPresentation.ChecklistItem.Mark) -> Color {
        switch mark {
        case .done: UD.success
        case .active: UD.accent
        case .pending: UD.text4
        }
    }
}

/// 正文字号：没给（手机）就不动外面的 `.font`（`.font(nil)` 会把它清成默认的）。
private struct AgentProseFont: ViewModifier {
    let font: Font?

    func body(content: Content) -> some View {
        if let font { content.font(font) } else { content }
    }
}

/// 展开后的参数：命令前面带一个灰的 `$`，计划清单、子代理的任务用正文字。
private struct AgentToolInputText: View {
    let text: String
    let isCode: Bool
    let isCommand: Bool

    private let style = AgentTranscriptStyle.platform

    var body: some View {
        Group {
            if isCommand {
                Text(verbatim: "$ ").foregroundStyle(UD.text3) + Text(verbatim: text).foregroundStyle(UD.text)
            } else {
                Text(verbatim: text).foregroundStyle(UD.text)
            }
        }
        .font(isCode ? style.mono(11.5) : style.font(12.5))
        .lineSpacing(isCode ? 2 : 4)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.layoutDirection, isCode ? .leftToRight : layoutDirection)
    }

    @Environment(\.layoutDirection) private var layoutDirection
}

/// 连续几次工具调用：折成一行「N 次工具调用 · Bash、Read」，展开是每一次各一行。
private struct AgentToolGroupRow: View {
    let group: AgentToolGroup
    let highlightedID: String?
    let expansion: AgentTranscriptExpansion

    var body: some View {
        AgentDisclosureLine(systemImage: "square.stack.3d.up", title: AgentHistoryText.toolGroupTitle(group.items.count),
                            subtitle: group.summary, subtitleIsCode: false, isError: group.hasError, keepsSubtitleWhenOpen: true,
                            isOpen: expansion.binding(group.expansionKey)) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(group.items) { item in
                    AgentToolLine(item: item, expansion: expansion)
                        .modifier(AgentTranscriptHighlight(isOn: item.id == highlightedID))
                }
            }
            .padding(.leading, 12)
            .overlay(alignment: .leading) { Rectangle().fill(UD.border).frame(width: 1) }
        }
        .modifier(AgentTranscriptCopyable(enabled: AgentTranscriptStyle.platform.copiesEveryRow) {
            group.items.map(\.plainText).filter { !$0.isEmpty }.joined(separator: "\n\n")
        })
    }
}

/// 长文字（工具结果、命令输出、压缩摘要）展开后的内容：先给前几行，再点才给全部（仍有上限）。
private struct AgentClippedBody: View {
    let id: String
    let text: AgentClippedText
    let isError: Bool
    let expansion: AgentTranscriptExpansion

    private let style = AgentTranscriptStyle.platform

    var body: some View {
        let fullKey = AgentTranscriptKey.full(id)
        let showsAll = expansion.isOn(fullKey)
        let preview = text.preview(lines: AgentTranscriptLimits.previewLines,
                                   characters: AgentTranscriptLimits.previewCharacters)
        VStack(alignment: .leading, spacing: 6) {
            textView(showsAll ? text.text : preview)
            if !showsAll, preview.count < text.text.count {
                Button(AgentHistoryText.showAll(text.text.count)) { expansion.set(fullKey, true) }
                    .buttonStyle(.udPlain)
                    .font(style.font(11))
                    .foregroundStyle(UD.accent)
            }
            if text.isClipped, showsAll || preview.count >= text.text.count {
                Text(AgentHistoryText.clippedNote(text))
                    .font(style.font(11))
                    .foregroundStyle(UD.text4)
            }
        }
    }

    @ViewBuilder private func textView(_ string: String) -> some View {
        let body = Text(verbatim: string)
            .font(style.mono(11))
            .lineSpacing(2)
            .foregroundStyle(isError ? UD.danger : UD.text2)
            .textSelection(.enabled)
        if style.wrapsLongLines {
            body.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ScrollView(.horizontal) {
                body.fixedSize(horizontal: true, vertical: false)
            }
            .scrollIndicators(.hidden)
        }
    }
}
