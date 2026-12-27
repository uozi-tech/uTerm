import CoreGraphics
import Foundation

/// 整份会话记录拼成的一篇 Markdown（两端共用，纯值）：Metal 渲染（markdown-core，`AgentTranscriptMetalView`）整份画成一个文档，
/// 拿的就是这一篇。同时记下每一行（`AgentTranscriptLayout.Row`）在源码里占哪一段（UTF-8 字节，`mdcore.h` 的偏移都按字节），
/// 展开、收起一行时只把那一段换掉（`mdcore_replace_text`），核心只重排改了的块。
///
/// 各种行：
/// - 回答：原文照放，只把没写成链接的网址（Mac 的控制台还有文件路径）写成链接（`MarkdownAutolink`）。
/// - 你说的话、命令：靠右的气泡（核心补丁 #2，`Labels.bubbleWidth` 给它多宽）；没有量字的地方放进引用块。
/// - 工具调用、思考、命令输出、压缩摘要、通知、图片、太大没读的：宿主画的一张行内图（`AgentTranscriptArt`，
///   `![这一行的字](uterm-art:<编号>)`）：图标、小一号的灰字、出错的胶囊。可展开的点了图展开，
///   展开的内容是代码块（思考是引用块）。工具组展开成一个列表，每次调用一项，各自还能展开。
///
/// 行与行之间空一行。每一段（这一行的 Markdown 加后面的空行）首尾相接、铺满整篇，区间按顺序排着。
nonisolated struct AgentTranscriptDocument: Sendable {
    /// 界面上的几句字（都是已有的文案）。`AgentHistoryText` 在主线程上，由调用方取好交进来。
    nonisolated struct Labels: Sendable {
        var thinking: String
        var output: String
        var result: String
        var image: String
        var contextCompacted: String
        var compactSummary: String
        var failed: String
        var toolGroup: @Sendable (Int) -> String
        var oversized: @Sendable (Int) -> String
        var subagentEntry: String = "查看子代理的记录"
        var showAll: @Sendable (Int) -> String = { "显示全部（\($0) 字）" }
        var clippedNote: @Sendable (AgentClippedText) -> String = { "内容太长，只显示前 \($0.text.count) 字（共 \($0.totalCount) 字）。" }
        /// 你说的话贴身要多宽（点，正文字体量的）：大于 0 就画成靠右的气泡（核心补丁 #2，`> [!uterm-you-<宽>]`），
        /// 0 = 放进引用块（没有量字的地方：测试）。量法在 `AgentTranscriptArtDrawing.bubbleWidth`。
        var bubbleWidth: @Sendable (String) -> Int = { _ in 0 }
        /// 一行命令（行内代码）放进气泡贴身要多宽，同上；0 = 照旧放进引用块。
        var codeBubbleWidth: @Sendable (String) -> Int = { _ in 0 }
        /// 读屏念你说的话之前的那个称呼。
        var you: String = "你"
        /// 回答里的文件路径写成能点的链接（Mac 的控制台）。网址总是写成链接。
        var linksPaths = false

        /// 测试与没有界面语言要求的地方：中文原文。
        static let plain = Labels(
            thinking: "思考", output: "输出", result: "结果", image: "图片（不显示）",
            contextCompacted: "上下文已压缩", compactSummary: "压缩摘要", failed: "出错",
            toolGroup: { "\($0) 次工具调用" }, oversized: { "这条记录太大（\($0) 字节），没有显示" })
    }

    /// 记录最上、最下的一行（不属于任何一条消息）：顶上「加载更早的消息」/ 读取中 / 出错重试，底下「加载更晚的消息」、
    /// 没有可显示的消息。nil = 没有那一行。由宿主按模型的状态给（`AgentTranscriptMetalMessages`）。
    nonisolated struct Edges: Equatable, Sendable {
        var top: AgentTranscriptArt?
        var bottom: AgentTranscriptArt?

        init(top: AgentTranscriptArt? = nil, bottom: AgentTranscriptArt? = nil) {
            self.top = top
            self.bottom = bottom
        }
    }

    /// 读屏（VoiceOver）的一项，按文档的顺序：一句话、一行工具调用（可展开的是展开三角）、展开出来的内容、按钮……
    /// Metal 画出来的页面读屏看不见，由宿主照这张表给出元素（`MarkdownDocumentView.accessibilityEntries`）。
    typealias AccessibilityEntry = MarkdownAccessibilityEntry

    /// 一行里读屏的一项，位置由文档按行、按项算（`Writer` 记下）。
    fileprivate nonisolated struct Spoken: Sendable {
        /// 工具组里的那一项（条目 ID）；nil = 整行。
        var item: String?
        var role: AccessibilityEntry.Role
        var label = ""
        var text: String
        var key: String?
        /// 字是 Markdown（消息）：给读屏之前去掉标记。去标记要把整段过一遍，等读屏要了才做。
        var isMarkdown = false

        init(item: String?, role: AccessibilityEntry.Role, label: String = "", text: String, key: String? = nil,
             isMarkdown: Bool = false) {
            self.item = item
            self.role = role
            self.label = label
            self.text = text
            self.key = key
            self.isMarkdown = isMarkdown
        }

        /// 一张行内图念成什么。
        init(art: AgentTranscriptArt, item: String?) {
            let role: AccessibilityEntry.Role
            if art.key != nil {
                if art.kind == .line || art.kind == .fold { role = .disclosure(isOpen: art.isOpen) } else { role = .button }
            } else if art.isNote || art.kind == .divider {
                role = .note
            } else {
                role = .text
            }
            self.init(item: item, role: role, text: art.plainText, key: art.key)
        }
    }

    /// 换掉一段：`start..<end` 是换之前那篇里的字节，`text` 是换上去的。
    nonisolated struct Edit: Equatable, Sendable {
        let start: Int
        let end: Int
        let text: String
    }

    private(set) var rowIDs: [String]
    /// 每一行的 Markdown（含后面的空行）。
    private(set) var parts: [String]
    /// 每一行里读屏的几项。
    private var spoken: [[Spoken]]
    /// 每一段从第几个字节起（`parts` 的前缀和，从第一行算起，不含顶上那一行），多一个元素 = 所有行的长度。
    private var starts: [Int]
    private(set) var edges: Edges
    /// 顶上、底下那一行的 Markdown（含后面的空行；没有就是空串）。
    private var topPart: String
    private var bottomPart: String
    /// 顶上那一行占的字节：每一行在整篇里的位置都往后挪这么多。
    private var topBytes: Int { topPart.utf8.count }
    /// 每条消息在哪一行（第几行），工具组里的那几次调用还记着它在这一行里占哪一段（相对这一行的开头）；单条的为 nil = 整行。
    private var itemSpans: [String: (row: Int, range: Range<Int>?)]
    /// 画成气泡的那几条写进原文的宽（`Labels.bubbleWidth`）。
    private var bubbleWidths: [String: Int] = [:]
    /// 展开了哪些（键见 `AgentTranscriptDocument.openKey` / `AgentToolGroup.expansionKey`）。
    private(set) var expanded: Set<String>
    /// 一开始就展开（`AgentToolCall.startsOpen`）、又被用户收起的：重写这一行时不再弹开。
    private(set) var closed: Set<String>
    /// 文档里一开始就展开的那些键（写行时记下）。
    private var startsOpen: Set<String> = []
    /// 键 → 用到它的那一行（第几行）。
    private var keyRows: [String: Int]
    /// 每一行用到的键（换掉一行时把它的键摘掉）。
    private var rowKeys: [[String]]
    /// 文档里的行内图：编号（`uterm-art:` 后面那段）→ 画什么。收起再展开留着旧的，编号由内容算出、同样的图同一个编号。
    private(set) var art: [String: AgentTranscriptArt]
    private var rows: [AgentTranscriptLayout.Row]
    private let labels: Labels
    /// 派子代理的调用（条目 ID）→ 入口上的第二句（类型 · 大小）。有的才画入口（`AgentHistoryModel.subagentLink`）。
    let subagents: [String: String]

    /// `subagents`：派子代理的调用（条目 ID）→ 入口上的第二句（类型 · 大小，可以是空串）。
    /// `reusing`：换之前的那一篇（同一份记录往前接了一页）。末尾那些一样的行照搬它写好的，不重写：写一行要给气泡量宽、拼转义，
    /// 几百行就是几十毫秒，往上翻时每接一页卡一下。`labels` 要和它的一样（字号、语言变了的不能给）。
    init(rows: [AgentTranscriptLayout.Row], expanded: Set<String> = [], closed: Set<String> = [], labels: Labels = .plain,
         subagents: [String: String] = [:], edges: Edges = Edges(), reusing old: AgentTranscriptDocument? = nil) {
        self.rows = rows
        self.labels = labels
        self.subagents = subagents
        self.expanded = expanded
        self.closed = closed
        self.edges = edges
        rowIDs = rows.map(\.id)
        parts = []
        parts.reserveCapacity(rows.count)
        keyRows = [:]
        rowKeys = []
        rowKeys.reserveCapacity(rows.count)
        art = [:]
        itemSpans = [:]
        spoken = []
        spoken.reserveCapacity(rows.count)
        topPart = ""
        bottomPart = ""
        starts = []
        // 从末尾往前数，一样的那些行：新的第几行对着旧的第几行（`index - shift`）。
        let shift = rows.count - (old?.rows.count ?? 0)
        var firstReused = rows.count
        if let old, old.expanded == expanded, old.closed == closed, old.subagents == subagents {
            while firstReused > max(shift, 0), old.rows[firstReused - 1 - shift] == rows[firstReused - 1] { firstReused -= 1 }
            if firstReused < rows.count {
                art = old.art
                startsOpen = old.startsOpen
            }
        }
        for (index, row) in rows.enumerated() {
            if index >= firstReused, let old {
                reuseRow(index, from: old, at: index - shift)
                continue
            }
            var writer = Writer(labels: labels, expanded: expanded, closed: closed, subagents: subagents)
            writer.write(row)
            parts.append(writer.text + "\n\n")
            noteRow(index, writer: writer)
        }
        starts = Self.prefixSums(parts)
        topPart = edgePart(edges.top)
        bottomPart = edgePart(edges.bottom)
    }

    /// 整篇。
    var markdown: String { topPart + parts.joined() + bottomPart }
    var byteCount: Int { topBytes + (starts.last ?? 0) + bottomPart.utf8.count }

    /// 第一行：编号、在整篇里从哪个字节起。
    private var firstRow: (id: String, start: Int)? { rowIDs.first.map { ($0, topBytes) } }

    /// 往前接了一页换成 `next`：这一篇里哪个字节所在的那一块接上之后还在、读者的位置按它留（正停在最顶上时也不跳）。
    /// 不是往前接的为 nil。两篇开头一样的那一截不能用：接上来的一页也以一条回答开头时，说话人那一行一字不差，
    /// 核心当它没动过，位置就留在新的一页的顶上。
    func anchor(whenBecoming next: AgentTranscriptDocument) -> Int? {
        guard let row = firstRow, next.firstRow?.id != row.id, next.range(ofRow: row.id) != nil else { return nil }
        let same = zip(bytes, next.bytes).prefix { $0 == $1 }.count
        return min(max(row.start, same), max(byteCount - 1, 0))
    }

    /// 整篇的字节，用到哪一段才读到哪一段（两篇多半开头一两行就不一样了，不为比个开头把几 MB 拼出来）。
    private var bytes: some Sequence<UInt8> { ([topPart] + parts + [bottomPart]).lazy.flatMap(\.utf8) }

    /// 这一行在整篇里占的字节。
    func range(ofRow id: String) -> Range<Int>? {
        guard let index = rowIDs.firstIndex(of: id) else { return nil }
        return topBytes + starts[index]..<topBytes + starts[index + 1]
    }

    /// 这一条消息在整篇里占的字节：单条的是它那一行；在工具组里的是组展开后它那一项（组收着时是整个组那一行）。
    func range(ofItem id: String) -> Range<Int>? {
        guard let span = itemSpans[id] else { return nil }
        let rowStart = topBytes + starts[span.row]
        guard let inner = span.range, inner.upperBound <= parts[span.row].utf8.count
        else { return rowStart..<topBytes + starts[span.row + 1] }
        return rowStart + inner.lowerBound..<rowStart + inner.upperBound
    }

    /// 这一条的字在源码里占的那一段，不带行与行之间的空行（`range(ofItem:)` 带着：它的最后一个字节落在下一块或
    /// 文档末尾的空块上，核心给的下沿就不是这一条的了）。
    func textRange(ofItem id: String) -> Range<Int>? {
        guard let span = itemSpans[id] else { return nil }
        guard span.range == nil else { return range(ofItem: id) }
        // 每一行写成「这一行的字 + 空行」（`parts`）。
        let rowStart = topBytes + starts[span.row]
        return rowStart..<max(rowStart, topBytes + starts[span.row + 1] - 2)
    }

    /// 这一条的气泡：在源码里的那一段、框怎么从它在一栏里占的那一条算出来。没画成气泡的为 nil。
    func bubbleBox(ofItem id: String) -> MarkdownRowBoxes.Box? {
        guard let width = bubbleWidths[id], let range = textRange(ofItem: id) else { return nil }
        return .init(range: range) { Self.bubbleFrame(textWidth: width, band: $0) }
    }

    /// 换上顶上、底下那一行（读取中、出错、读完了……）。返回要换掉的几段，按给的顺序换（先底下、再顶上，前面的不挪后面的位置）。
    mutating func setEdges(_ new: Edges) -> [Edit] {
        guard new != edges else { return [] }
        var edits: [Edit] = []
        if new.bottom != edges.bottom {
            let text = edgePart(new.bottom)
            let start = topBytes + (starts.last ?? 0)
            edits.append(Edit(start: start, end: start + bottomPart.utf8.count, text: text))
            bottomPart = text
        }
        if new.top != edges.top {
            let text = edgePart(new.top)
            edits.append(Edit(start: 0, end: topBytes, text: text))
            topPart = text
        }
        edges = new
        return edits
    }

    /// 顶上、底下那一行的 Markdown：一张行内图加空行。
    private mutating func edgePart(_ edge: AgentTranscriptArt?) -> String {
        guard let edge else { return "" }
        art[edge.id] = edge
        // 垫底的那一点后面不再空行：文档末尾的空行核心算进最后一块，这一块就成了两行多高（聊天的最后一条下面空出一大截）。
        let tail = edge.kind == .spacer ? "" : "\n\n"
        return "![\(Markup.escaped(edge.plainText))](\(Self.artScheme):\(edge.id))" + tail
    }

    /// 换成这些行的话从第几行起不一样；一样为 nil。`unchangedBefore`：调用方知道前面这么多行没变，从这里起比。
    func firstChange(rows newRows: [AgentTranscriptLayout.Row], unchangedBefore: Int = 0) -> Int? {
        let common = min(rows.count, newRows.count)
        var first = min(unchangedBefore, common)
        while first < common, rows[first] == newRows[first] { first += 1 }
        return first < rows.count || first < newRows.count ? first : nil
    }

    /// 换了几行（接上了新消息、流式多了字、一条换了样子）：从第一处不同的那一行起重写到最后一行，前面的不动。
    /// 返回要换掉的那一段和从第几行起变的；没变返回 nil。顶上、底下那一行不动（另走 `setEdges`）。
    /// 一篇几千行、只有末尾那一条在长时，花的时间跟着末尾那一条走，不跟着整篇（流式）——要在存着它的地方原地改：
    /// 拿一份出来改（`var document = self.document`）的话，手里还有一份，几个数组、字典每次都整个拷一遍。
    /// `unchangedBefore`：调用方知道前面这么多行没变（`AgentTranscriptLayout.update`），从这里起比。
    mutating func update(rows newRows: [AgentTranscriptLayout.Row], unchangedBefore: Int = 0)
        -> (edit: Edit, firstRow: Int)? {
        guard let first = firstChange(rows: newRows, unchangedBefore: unchangedBefore) else { return nil }
        let start = topBytes + starts[first]
        let changedPart = first < parts.count ? parts[first] : ""
        let end = topBytes + (starts.last ?? 0)
        // 摘掉旧行的键、读屏项、消息位置。
        for index in first..<rows.count {
            for key in rowKeys[index] where keyRows[key] == index { keyRows[key] = nil }
            switch rows[index].entry {
            case .item(let item):
                itemSpans[item.id] = nil
                bubbleWidths[item.id] = nil
            case .tools(let group): for item in group.items { itemSpans[item.id] = nil }
            case .process(let process): for item in process.items { itemSpans[item.id] = nil }
            }
        }
        rows.removeSubrange(first...)
        rows.append(contentsOf: newRows[first...])
        rowIDs.removeSubrange(first...)
        rowIDs.append(contentsOf: newRows[first...].map(\.id))
        parts.removeSubrange(first...)
        spoken.removeSubrange(first...)
        rowKeys.removeSubrange(first...)
        starts.removeSubrange((first + 1)...)
        var text = ""
        var total = starts[first]
        for index in first..<rows.count {
            var writer = Writer(labels: labels, expanded: expanded, closed: closed, subagents: subagents)
            writer.write(rows[index])
            let part = writer.text + "\n\n"
            parts.append(part)
            text += part
            total += part.utf8.count
            starts.append(total)
            noteRow(index, writer: writer)
        }
        // 流式每片都是同一条的末尾多了几个字：和换之前一样的那一截不交给核心。
        let same = Self.sharedLines(changedPart, text)
        return (Edit(start: start + same, end: end, text: String(text.utf8.dropFirst(same)) ?? text), first)
    }

    /// 两段开头一样的有多少字节，退到一行的开头：切在一行中间的话，一个槽的地址可能被切成两半，宿主就认不出它了。
    /// 流式每批都要比一遍整条：整块整块地比（二分），不逐个字节走。
    private static func sharedLines(_ old: String, _ new: String) -> Int {
        var old = old, new = new
        return old.withUTF8 { old in
            new.withUTF8 { new in
                guard let a = old.baseAddress, let b = new.baseAddress else { return 0 }
                var same = 0, limit = min(old.count, new.count)
                while same < limit {
                    let middle = (same + limit + 1) / 2
                    if memcmp(a + same, b + same, middle - same) == 0 { same = middle } else { limit = middle - 1 }
                }
                while same > 0, a[same - 1] != UInt8(ascii: "\n") { same -= 1 }
                return same
            }
        }
    }

    /// 记下第几行写出来的键、行内图、每条消息的位置。
    private mutating func noteRow(_ index: Int, writer: Writer) {
        for key in writer.keys { keyRows[key] = index }
        startsOpen.formUnion(writer.startsOpen)
        if index < rowKeys.count { rowKeys[index] = writer.keys } else { rowKeys.append(writer.keys) }
        if index < spoken.count { spoken[index] = writer.spoken } else { spoken.append(writer.spoken) }
        art.merge(writer.art) { old, _ in old }
        switch rows[index].entry {
        case .item(let item):
            itemSpans[item.id] = (index, nil)
            if writer.bubbleWidth > 0 { bubbleWidths[item.id] = writer.bubbleWidth }
        case .tools(let group):
            for item in group.items { itemSpans[item.id] = (index, writer.itemRanges[item.id]) }
        case .process(let process):
            for item in process.items { itemSpans[item.id] = (index, nil) }
        }
    }

    /// 第几行照搬旧的一篇里的那一行（两行一样）。行内图、一开始就展开的键整份拿过来了，不在这里。
    private mutating func reuseRow(_ index: Int, from old: AgentTranscriptDocument, at oldIndex: Int) {
        parts.append(old.parts[oldIndex])
        spoken.append(old.spoken[oldIndex])
        rowKeys.append(old.rowKeys[oldIndex])
        for key in old.rowKeys[oldIndex] { keyRows[key] = index }
        switch rows[index].entry {
        case .item(let item):
            itemSpans[item.id] = (index, nil)
            bubbleWidths[item.id] = old.bubbleWidths[item.id]
        case .tools(let group):
            for item in group.items { itemSpans[item.id] = (index, old.itemSpans[item.id]?.range) }
        case .process(let process):
            for item in process.items { itemSpans[item.id] = (index, nil) }
        }
    }

    /// 这个字节落在哪一行（顶上、底下那一行不算）。
    func rowID(atByte offset: Int) -> String? {
        rowIndex(atByte: offset, clamped: false).map { rowIDs[$0] }
    }

    /// 和这一段源码有交叠的几行（顶上、底下那一行不算）。
    func rowIDs(overlapping range: Range<Int>) -> [String] {
        guard !rowIDs.isEmpty, let first = rowIndex(atByte: range.lowerBound, clamped: true),
              let last = rowIndex(atByte: max(range.upperBound - 1, range.lowerBound), clamped: true), first <= last
        else { return [] }
        return Array(rowIDs[first...last])
    }

    /// 这个字节落在第几行；`clamped`：落在顶上那一行之前、底下那一行之后的算第一行、最后一行。
    private func rowIndex(atByte offset: Int, clamped: Bool) -> Int? {
        let total = starts.last ?? 0
        var offset = offset - topBytes
        if clamped { offset = min(max(offset, 0), max(total - 1, 0)) }
        guard offset >= 0, offset < total else { return nil }
        // 最后一个不大于 offset 的起点。
        var low = 0, high = rowIDs.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// 展开或收起一块：只重写它所在的那一行，返回要换掉的那一段。不认识的键返回 nil。
    mutating func toggle(_ key: String) -> Edit? {
        guard let index = keyRows[key] else { return nil }
        let isOpen = expanded.contains(key) || (startsOpen.contains(key) && !closed.contains(key))
        if isOpen {
            expanded.remove(key)
            if startsOpen.contains(key) { closed.insert(key) }
        } else {
            closed.remove(key)
            expanded.insert(key)
        }
        var writer = Writer(labels: labels, expanded: expanded, closed: closed, subagents: subagents)
        writer.write(rows[index])
        let text = writer.text + "\n\n"
        let edit = Edit(start: topBytes + starts[index], end: topBytes + starts[index + 1], text: text)
        parts[index] = text
        noteRow(index, writer: writer)
        let delta = text.utf8.count - (edit.end - edit.start)
        if delta != 0 {
            for later in (index + 1)..<starts.count { starts[later] += delta }
        }
        return edit
    }

    private static func prefixSums(_ parts: [String]) -> [Int] {
        var starts = [0]
        starts.reserveCapacity(parts.count + 1)
        var total = 0
        for part in parts {
            total += part.utf8.count
            starts.append(total)
        }
        return starts
    }

    /// 一行的字（右键「拷贝文字」）：一条消息的 `plainText`，工具组是每次调用的接起来。
    func plainText(ofRow id: String) -> String? {
        guard let index = rowIDs.firstIndex(of: id) else { return nil }
        switch rows[index].entry {
        case .item(let item):
            return item.plainText
        case .tools(let group):
            return group.items.map(\.plainText).filter { !$0.isEmpty }.joined(separator: "\n\n")
        case .process(let process):
            return process.items.map(\.plainText).filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
    }

    /// 读屏的各项，按文档的顺序（顶上那一行、每一行、底下那一行）。消息的字这时才去掉 Markdown 标记。
    mutating func accessibilityEntries() -> [AccessibilityEntry] {
        // 去标记要把整段过一遍：问过一次就记下，那一行重写了才再做。
        for row in spoken.indices {
            for item in spoken[row].indices where spoken[row][item].isMarkdown {
                spoken[row][item].text = Markup.spoken(spoken[row][item].text)
                spoken[row][item].isMarkdown = false
            }
        }
        var entries: [AccessibilityEntry] = []
        func add(_ piece: Spoken, id: String, range: Range<Int>) {
            let text = piece.text
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            entries.append(AccessibilityEntry(id: id, range: range, role: piece.role, label: piece.label, text: text,
                                              key: piece.key))
        }
        if let top = edges.top { add(Spoken(art: top, item: nil), id: Self.earlierKey, range: 0..<topBytes) }
        for (index, pieces) in spoken.enumerated() {
            let row = topBytes + starts[index]..<topBytes + starts[index + 1]
            var counts: [String: Int] = [:]
            for piece in pieces {
                let scope = piece.item ?? ""
                let number = counts[scope, default: 0]
                counts[scope] = number + 1
                add(piece, id: "\(rowIDs[index])/\(scope)/\(number)", range: piece.item.flatMap(range(ofItem:)) ?? row)
            }
        }
        if let bottom = edges.bottom, bottom.kind != .spacer {
            let start = topBytes + (starts.last ?? 0)
            add(Spoken(art: bottom, item: nil), id: Self.laterKey, range: start..<start + bottomPart.utf8.count)
        }
        return entries
    }

    // MARK: 行内图

    /// 子代理入口那一行的键（点了打开那份记录）：`subagent:<条目 ID>`。
    static func subagentKey(_ itemID: String) -> String { "subagent:\(itemID)" }

    static func subagentItemID(fromKey key: String) -> String? {
        key.hasPrefix("subagent:") ? String(key.dropFirst("subagent:".count)) : nil
    }

    /// 长内容「显示全部」的键。
    static func fullKey(_ itemID: String) -> String { "\(itemID).full" }

    /// 记录最上那一行「加载更早的消息」/「重试」、最下那一行「加载更晚的消息」的键（`Edges`）。
    static let earlierKey = "edge:earlier"
    static let laterKey = "edge:later"

    static let artScheme = "uterm-art"
    /// 气泡的提示块种类（核心补丁 #2）：后面接宽度。
    static let bubbleType = "uterm-you-"

    /// 你说的话那个气泡在页面上的框。`band`：它那一段（`textRange(ofItem:)`，不带结尾的空行）在一栏里占的那一条
    /// （一栏宽，上下是核心的 `range_place`：从字的那一块的上沿到气泡的下沿），`textWidth`：写进气泡种类里的宽
    /// （`Labels.bubbleWidth`，0 = 没有气泡、画成引用块，框就是那一条）。照核心补丁 #2 的画法算
    /// （`vendor/markdown-core/src/layout/alerts.odin`：卡片宽 = 字宽 + 左右各 `BUBBLE_PAD_X` 14，至少 `ROOM_LEAST` 20 + 28，
    /// 至多一栏减 `BUBBLE_INSET` 64，靠右；字的上面多出 `BUBBLE_PAD_Y` 9）。
    /// 和画出来的对不上由 `AssistantChatDocumentTests.testBubbleBoxMatchesTheDrawnBubble` 读像素拦着。
    nonisolated static func bubbleFrame(textWidth: Int, band: CGRect) -> CGRect {
        guard textWidth > 0 else { return band }
        let least: CGFloat = 20 + 2 * 14
        let card = min(max(CGFloat(textWidth) + 2 * 14, least), max(band.width - 64, least))
        return CGRect(x: band.maxX - card, y: band.minY - 9, width: card, height: band.height + 9)
    }

    /// 图片地址是行内图的话给出它画什么。
    func art(forAddress address: String) -> AgentTranscriptArt? {
        let prefix = "\(Self.artScheme):"
        guard address.hasPrefix(prefix) else { return nil }
        return art[String(address.dropFirst(prefix.count))]
    }

    /// 一块展开内容的键：单条消息（工具调用、思考、输出、压缩摘要）用它。
    static func openKey(_ itemID: String) -> String { "\(itemID).open" }
}

// MARK: - 一行写成 Markdown

private nonisolated struct Writer {
    let labels: AgentTranscriptDocument.Labels
    let expanded: Set<String>
    let closed: Set<String>
    let subagents: [String: String]
    var text = ""
    /// 这一行里一开始就展开的键（`AgentToolCall.startsOpen`）。
    var startsOpen: Set<String> = []

    /// 这个键现在是展开着的：展开过的，或一开始就展开、没被收起的。
    private func isOpen(_ key: String) -> Bool {
        expanded.contains(key) || (startsOpen.contains(key) && !closed.contains(key))
    }
    /// 这一行用到的展开键。
    var keys: [String] = []
    /// 这一行的行内图（编号 → 画什么）。
    var art: [String: AgentTranscriptArt] = [:]
    /// 工具组展开时每次调用那一项在这一行里占的字节（相对这一行的开头）。
    var itemRanges: [String: Range<Int>] = [:]
    /// 这一行里读屏的几项，按顺序。
    var spoken: [AgentTranscriptDocument.Spoken] = []
    /// 正在写工具组里的哪一项（读屏的项记在它名下）。
    private var currentItem: String?
    /// 这一行的气泡写了多宽，0 = 不是气泡。
    private(set) var bubbleWidth = 0

    /// 记下读屏的一段字。
    private mutating func speak(_ text: String, label: String = "", isMarkdown: Bool = false) {
        spoken.append(.init(item: currentItem, role: .text, label: label, text: text, isMarkdown: isMarkdown))
    }

    mutating func write(_ row: AgentTranscriptLayout.Row) {
        switch row.entry {
        case .item(let item):
            write(item)
        case .tools(let group):
            writeGroup(group)
        case .process(let process):
            writeProcess(process)
        }
    }

    private mutating func write(_ item: AgentTranscriptItem) {
        switch item.kind {
        case .userText(let value):
            let body = Markup.closingFences(value)
            let width = labels.bubbleWidth(value)
            bubbleWidth = width
            text = width > 0 ? Markup.quote("[!\(AgentTranscriptDocument.bubbleType)\(width)]\n" + body) : Markup.quote(body)
            speak(value, label: labels.you, isMarkdown: true)
        case .assistantText(let value):
            text = MarkdownAutolink.markdown(Markup.closingFences(value), paths: labels.linksPaths)
            speak(value, isMarkdown: true)
        case .command(let command):
            // 放进你说的话那种气泡，等宽字。一行的是行内代码、贴身宽；几行的是代码块、一栏宽。
            let oneLine = !command.contains("\n")
            let width = oneLine ? labels.codeBubbleWidth(command) : labels.bubbleWidth("```")
            let body = oneLine ? Markup.codeSpan(command) : Markup.fence(command)
            text = width > 0 ? Markup.quote("[!\(AgentTranscriptDocument.bubbleType)\(width)]\n" + body) : Markup.quote(Markup.fence(command))
            speak(command)
        case .commandOutput(let output):
            let key = AgentTranscriptDocument.openKey(item.id)
            text = disclosure(key: key, symbol: "text.alignleft", title: labels.output, subtitle: output.firstLine,
                              subtitleIsCode: true)
            if expanded.contains(key) { text += "\n\n" + clipped(output, id: item.id) }
        case .notice(let value):
            text = picture(AgentTranscriptArt(symbol: "bell", title: Markup.oneLine(value), isNote: true))
        case .speaker(let line):
            text = picture(AgentTranscriptArt(kind: .speaker, symbol: line.symbol, title: line.text))
        case .status(let line):
            text = picture(AgentTranscriptArt(symbol: line.symbol, title: Markup.oneLine(line.text), isError: line.isError,
                                              isNote: true))
        case .sent(let note):
            // 一次点击一行，连着的几次紧挨着排。有卡片的点了跳过去，没有的展开看原文。
            let key = AgentTranscriptDocument.openKey(item.id), isOpen = expanded.contains(key)
            text = note.rows.map { row in
                let card = row.card?.itemID.map { AgentSentText.cardKeyPrefix + $0 }
                if card == nil { keys.append(key) }
                return picture(AgentTranscriptArt(symbol: row.symbol, title: Markup.oneLine(row.text), key: card ?? key, isOpen: card == nil && isOpen,
                                                  isNote: true, hint: note.original))
            }.joined(separator: "\n")
            if isOpen { text += "\n\n" + Markup.fence(note.original) }
        case .thinking(let thinking):
            let key = AgentTranscriptDocument.openKey(item.id)
            text = disclosure(key: key, symbol: "brain", title: labels.thinking, subtitle: thinking.firstLine,
                              subtitleIsCode: false)
            if expanded.contains(key) {
                let body = thinking.text.trimmingCharacters(in: .whitespacesAndNewlines) + (thinking.isClipped ? "\n…" : "")
                text += "\n\n" + Markup.quote(Markup.closingFences(body))
                speak(body, isMarkdown: true)
            }
        case .toolCall, .toolResult:
            text = toolLine(item)
        case .image:
            text = picture(AgentTranscriptArt(symbol: "photo", title: labels.image, isNote: true))
        case .compactSummary(let summary):
            let key = AgentTranscriptDocument.openKey(item.id)
            guard !summary.text.isEmpty else {
                text = picture(AgentTranscriptArt(kind: .divider, symbol: "", title: labels.contextCompacted))
                break
            }
            text = picture(AgentTranscriptArt(kind: .divider, symbol: "", title: labels.contextCompacted)) + "\n\n"
                + disclosure(key: key, symbol: "rectangle.compress.vertical", title: labels.compactSummary,
                             subtitle: summary.firstLine, subtitleIsCode: false)
            if expanded.contains(key) { text += "\n\n" + clipped(summary, id: item.id) }
        case .oversized(let bytes):
            text = picture(AgentTranscriptArt(symbol: "exclamationmark.circle", title: labels.oversized(bytes), isNote: true))
        case .usage, .turn:
            text = ""
        case .slot(let id):
            text = MarkdownDocumentSlot.markdown(id: id)
        }
    }

    /// 一次工具调用：一行，展开是参数与结果（代码块）。
    private mutating func toolLine(_ item: AgentTranscriptItem) -> String {
        let key = AgentTranscriptDocument.openKey(item.id)
        switch item.kind {
        case .toolCall(let call):
            let shown = AgentToolPresentation(call)
            if call.startsOpen { startsOpen.insert(key) }
            let isOpen = isOpen(key)
            // 结果值不值得给（`showsResult`）要把整份结果过一遍：有参数可展开、又没展开的，不必看。
            let result = isOpen || shown.detail.isEmpty ? call.result.flatMap { shown.showsResult($0) ? $0 : nil } : nil
            let expandable = !shown.detail.isEmpty || result != nil
            var line = disclosure(key: expandable ? key : nil, symbol: AgentToolSymbol.systemImage(for: call.name),
                                  title: shown.label, subtitle: shown.target, subtitleIsCode: shown.targetIsCode,
                                  isError: call.result?.isError == true, errorLabel: call.errorLabel, note: call.note ?? "",
                                  isMuted: call.isSkipped)
            if expandable, isOpen {
                if let checklist = shown.checklist {
                    // 计划画成清单：一步一行，做完的打勾、正在做的点亮、没做的空圈。
                    line += "\n\n" + checklist.map { picture(AgentTranscriptArt(step: $0)) }.joined(separator: "\n\n")
                } else if !shown.detail.isEmpty {
                    // 命令前面带一个 `$`。
                    let detail = shown.kind == .shell ? "$ " + shown.detail : shown.detail
                    line += "\n\n" + Markup.fence(detail)
                    speak(detail)
                }
                if let result { line += "\n\n" + clipped(result.content, id: item.id) }
            }
            if subagents[item.id] != nil { line += "\n\n" + subagentEntry(item.id) }
            return line
        case .toolResult(let result):
            var line = disclosure(key: key, symbol: "arrow.turn.down.right", title: labels.result,
                                  subtitle: result.content.firstLine, subtitleIsCode: true, isError: result.isError,
                                  mirrorsIcon: true)
            if expanded.contains(key) { line += "\n\n" + clipped(result.content, id: item.id) }
            return line
        default:
            return ""
        }
    }

    /// 收起来的过程：一行；展开的内容是嵌进来的一块（`AgentProcessSteps`），几百步也只占文档里的一个槽。
    private mutating func writeProcess(_ process: AgentProcess) {
        keys.append(process.key)
        let isOpen = isOpen(process.key)
        text = picture(AgentTranscriptArt(kind: .fold, symbol: "", title: AgentProcessText.title(process), isError: process.failed > 0,
                                          key: process.key, isOpen: isOpen, failedLabel: AgentProcessText.failed(process.failed)))
        if isOpen { text += "\n\n" + MarkdownDocumentSlot.markdown(id: process.slotID) }
    }

    /// 连续几次工具调用：一行，展开是列表，每次调用一项（各自还能展开）。
    private mutating func writeGroup(_ group: AgentToolGroup) {
        let key = group.expansionKey
        text = disclosure(key: key, symbol: "square.stack.3d.up", title: labels.toolGroup(group.items.count),
                          subtitle: group.summary, subtitleIsCode: false, isError: group.hasError, keepsSubtitleWhenOpen: true)
        guard expanded.contains(key) else { return }
        var list: [String] = []
        var cursor = text.utf8.count + 2
        defer { currentItem = nil }
        for item in group.items {
            currentItem = item.id
            let line = toolLine(item)
            // 列表项里的后续几行缩进两格，才算在这一项里面（展开的代码块）。
            let entry = "- " + line.split(separator: "\n", omittingEmptySubsequences: false)
                .enumerated().map { $0.offset == 0 ? String($0.element) : ($0.element.isEmpty ? "" : "  " + $0.element) }
                .joined(separator: "\n")
            let length = entry.utf8.count
            itemRanges[item.id] = cursor..<cursor + length
            cursor += length + 1
            list.append(entry)
        }
        text += "\n\n" + list.joined(separator: "\n")
    }

    /// 长文字展开后的内容：先给前几行（代码块），下面「显示全部（N 字）」，点了才给全部（仍有上限，超了注明）。
    private mutating func clipped(_ content: AgentClippedText, id: String) -> String {
        let key = AgentTranscriptDocument.fullKey(id)
        keys.append(key)
        let preview = content.preview(lines: AgentTranscriptLimits.previewLines,
                                      characters: AgentTranscriptLimits.previewCharacters)
        let showsAll = expanded.contains(key) || preview.count >= content.text.count
        let shown = showsAll ? content.text : preview
        speak(shown)
        var text = Markup.fence(shown)
        if !showsAll {
            text += "\n\n" + picture(AgentTranscriptArt(kind: .action, symbol: "", title: labels.showAll(content.text.count),
                                                         key: key))
        } else if content.isClipped {
            text += "\n\n" + picture(AgentTranscriptArt(symbol: "", title: labels.clippedNote(content), isNote: true))
        }
        return text
    }

    /// 派子代理的调用下面那个入口：点了打开子代理的记录。
    private mutating func subagentEntry(_ itemID: String) -> String {
        picture(AgentTranscriptArt(kind: .entry, symbol: "arrow.turn.down.right", title: labels.subagentEntry,
                                   subtitle: subagents[itemID] ?? "", key: AgentTranscriptDocument.subagentKey(itemID),
                                   mirrorsIcon: true))
    }

    /// 一行（可展开的话点了展开）：宿主画的行内图。`key` 为 nil = 不能展开。
    private mutating func disclosure(key: String?, symbol: String, title: String, subtitle: String, subtitleIsCode: Bool,
                                     isError: Bool = false, keepsSubtitleWhenOpen: Bool = false,
                                     mirrorsIcon: Bool = false, errorLabel: String? = nil, note: String = "",
                                     isMuted: Bool = false) -> String {
        if let key { keys.append(key) }
        let isOpen = key.map(isOpen) ?? false
        return picture(AgentTranscriptArt(
            symbol: symbol, title: title,
            subtitle: isOpen && !keepsSubtitleWhenOpen ? "" : Markup.oneLine(subtitle),
            subtitleIsCode: subtitleIsCode, isError: isError, key: key, isOpen: isOpen, mirrorsIcon: mirrorsIcon,
            failedLabel: isError ? errorLabel ?? labels.failed : "", note: note, isMuted: isMuted))
    }

    /// 一张行内图：替代文字是这一行的字（选中拷贝时拷出来的就是它）。
    private mutating func picture(_ item: AgentTranscriptArt) -> String {
        let id = item.id
        art[id] = item
        spoken.append(.init(art: item, item: currentItem))
        return "![\(Markup.escaped(item.plainText))](\(AgentTranscriptDocument.artScheme):\(id))"
    }
}

/// 记录里由宿主画的一行（文档里是一张行内图）：图标、标题、灰字摘要、出错的胶囊、展开箭头。
/// 两端共用的纯值；怎么画在 `AgentTranscriptArtDrawing`。
nonisolated struct AgentTranscriptArt: Hashable, Sendable {
    nonisolated enum Kind: Hashable, Sendable {
        /// 一行：图标、标题、摘要。
        case line
        /// 收起来的过程：一句灰字，出错的接一句红字，后面是箭头。
        case fold
        /// 横贯一栏的分隔线，中间一句字（「上下文已压缩」）。
        case divider
        /// 强调色的一句可点的字（「显示全部（N 字）」）。
        case action
        /// 子代理入口：淡强调色底的小块，「↳ 查看子代理的记录 · 类型 · 大小 ›」。
        case entry
        /// 计划清单的一步：做完的打勾、正在做的点亮、没做的空圈。
        case step(AgentToolPresentation.ChecklistItem.Mark)
        /// 记录最上、最下那一行，居中：`subtitle` 是一句警示（出错），`title` 是一个按钮（可点：`key`），
        /// `isNote` 的标题是一句淡字（没有可显示的消息）；标题空、不是淡字 = 读取中（一个省略号）。
        case edge
        /// 一段回答上面的说话人（聊天：头像加「Agent」）：只是标签，替代文字是空的，选字拷不走、读屏不念。
        case speaker
        /// 文档最后垫的一点（1 点高，什么都不画，聊天用）：核心把文档末尾的空行算进最后一块，垫了它最后一条消息的
        /// 那一块才只是它自己（`AgentTranscriptBehavior.endsWithSpacer`）。拿掉它、按最后一个字裁页面不行：最后一条是你说的话时，
        /// 气泡连着末尾的空行一起画，底下长出一截（2026-12-19 试过，`testBubbleBoxMatchesTheDrawnBubble` 拦着）。
        case spacer
    }

    var kind: Kind = .line
    /// SF Symbols 的名字；空 = 不画图标。
    var symbol: String
    var title: String
    var subtitle: String = ""
    var subtitleIsCode = false
    var isError = false
    /// 点了展开、收起哪一块；nil = 不能展开。
    var key: String?
    var isOpen = false
    /// 图标有方向（「↳ 结果」）：从右到左的界面语言下镜像。
    var mirrorsIcon = false
    /// 通知、图片、太大没读的：字小一号、更淡，没有可点的样子。
    var isNote = false
    /// 出错的胶囊上的字。
    var failedLabel: String = ""
    /// 行尾的一句淡字（聊天：「AI 已批准」「已跳过」）。
    var note: String = ""
    /// 指针停在上面时的说明（Mac）。
    var hint: String = ""
    /// 跳过了的：字淡一档、摘要划掉。
    var isMuted = false

    var isExpandable: Bool { key != nil }

    init(kind: Kind = .line, symbol: String, title: String, subtitle: String = "", subtitleIsCode: Bool = false,
         isError: Bool = false, key: String? = nil, isOpen: Bool = false, mirrorsIcon: Bool = false, isNote: Bool = false,
         failedLabel: String = "", note: String = "", isMuted: Bool = false, hint: String = "") {
        self.hint = hint
        self.kind = kind
        self.symbol = symbol
        self.title = title
        self.subtitle = subtitle
        self.subtitleIsCode = subtitleIsCode
        self.isError = isError
        self.key = key
        self.isOpen = isOpen
        self.mirrorsIcon = mirrorsIcon
        self.isNote = isNote
        self.failedLabel = failedLabel
        self.note = note
        self.isMuted = isMuted
    }

    /// 计划清单的一步。
    init(step: AgentToolPresentation.ChecklistItem) {
        let symbol = switch step.mark {
        case .done: "checkmark.circle.fill"
        case .active: "circle.inset.filled"
        case .pending: "circle"
        }
        self.init(kind: .step(step.mark), symbol: symbol, title: step.title)
    }

    /// 拷贝时这一行的字。说话人那一行没有（只是标签）。
    var plainText: String {
        if kind == .speaker || kind == .spacer { return "" }
        var parts = [title]
        if !subtitle.isEmpty { parts.append(subtitle) }
        if isError, !failedLabel.isEmpty { parts.append(failedLabel) }
        if !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " · ")
    }

    /// 由内容算出的编号（FNV-1a 64 位，十六进制）：同样的图同一个编号，地址只有字母数字。
    var id: String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ text: String) {
            for byte in text.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            hash ^= 0x1F
            hash = hash &* 0x0000_0100_0000_01b3
        }
        switch kind {
        case .line: mix("l")
        case .fold: mix("f")
        case .divider: mix("d")
        case .action: mix("a")
        case .entry: mix("e")
        case .step(let mark): mix("s\(mark)")
        case .edge: mix("g")
        case .speaker: mix("p")
        case .spacer: mix("z")
        }
        mix(symbol); mix(title); mix(subtitle); mix(key ?? "")
        mix([subtitleIsCode, isError, isOpen, mirrorsIcon, isNote].map { $0 ? "1" : "0" }.joined())
        mix(failedLabel)
        // 只有聊天用的两样，空着时不搅（会话记录的编号不变）。
        if !note.isEmpty || isMuted { mix(note); mix(isMuted ? "m" : "") }
        if !hint.isEmpty { mix(hint) }
        return String(hash, radix: 16)
    }
}

/// 拼 Markdown 的几样小工具。
nonisolated enum AgentTranscriptMarkup {
    /// 普通文字：ASCII 标点都转义（CommonMark 允许任何 ASCII 标点前加反斜杠），不会被当成标记。按字节做：一份记录几百行，
    /// 逐个字符建 `Character` 要好几毫秒。
    static func escaped(_ text: String) -> String {
        let text = native(text)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count + 16)
        for byte in text.utf8 {
            if isPunctuation(byte) { bytes.append(UInt8(ascii: "\\")) }
            bytes.append(byte)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isPunctuation(_ byte: UInt8) -> Bool {
        (33...47).contains(byte) || (58...64).contains(byte) || (91...96).contains(byte) || (123...126).contains(byte)
    }

    /// 摘要只占一行：换行、制表换成空格。
    static func oneLine(_ text: String) -> String {
        let text = native(text)
        guard text.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) else {
            return text.trimmingCharacters(in: .whitespaces)
        }
        let bytes = text.utf8.map { $0 == 0x0A || $0 == 0x0D || $0 == 0x09 ? UInt8(ascii: " ") : $0 }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// 给读屏的字：去掉行内的 Markdown 标记（加粗、链接、行内代码……），换行照留。解析不了就原样给。
    static func spoken(_ markdown: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        guard let attributed = try? AttributedString(markdown: markdown, options: options) else { return markdown }
        return String(attributed.characters)
    }

    /// 行内代码：反引号比内容里最长的一串多一个；内容挨着反引号时两边各垫一个空格。
    static func codeSpan(_ text: String) -> String {
        let ticks = String(repeating: "`", count: longestRun(of: "`", in: text) + 1)
        let pad = text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
        return ticks + pad + text + pad + ticks
    }

    /// 代码块：围栏比内容里任何一行开头的反引号都长（至少三个）。
    static func fence(_ text: String, language: String = "") -> String {
        let ticks = String(repeating: "`", count: max(3, longestRun(of: "`", in: text) + 1))
        let body = text.hasSuffix("\n") ? String(text.dropLast()) : text
        return ticks + language + "\n" + body + "\n" + ticks
    }

    /// 引用块：每一行前面加「> 」。用 Foundation 整段替换，不逐字节拼（一条六七万字的消息逐字节拼要几毫秒）。
    static func quote(_ text: String) -> String {
        "> " + text.replacingOccurrences(of: "\n", with: "\n> ")
    }

    /// 一段 Markdown 末尾还开着的代码块补上收尾，否则后面几行全被吞进这个代码块里。按字节扫，只看行首。
    static func closingFences(_ text: String) -> String {
        // 大多数消息里没有围栏，不用逐行扫。
        guard text.containsBytes("```") || text.containsBytes("~~~") else { return text }
        var source = text
        source.makeContiguousUTF8()
        guard let open = source.withUTF8(openFence) else { return text }
        return text + "\n" + String(repeating: Character(Unicode.Scalar(open.char)), count: open.count)
    }

    /// 扫到末尾还开着的围栏：哪种字符、几个。
    private static func openFence(_ bytes: UnsafeBufferPointer<UInt8>) -> (char: UInt8, count: Int)? {
        let backtick = UInt8(ascii: "`"), tilde = UInt8(ascii: "~"), space = UInt8(ascii: " "), tab = UInt8(ascii: "\t")
        var open: (char: UInt8, count: Int)?
        var index = 0
        while index < bytes.count {
            var lineEnd = index
            while lineEnd < bytes.count, bytes[lineEnd] != 0x0A { lineEnd += 1 }
            var cursor = index
            while cursor < lineEnd, cursor - index < 4, bytes[cursor] == space { cursor += 1 }
            if cursor - index <= 3, cursor < lineEnd, bytes[cursor] == backtick || bytes[cursor] == tilde {
                let char = bytes[cursor]
                var run = 0
                while cursor + run < lineEnd, bytes[cursor + run] == char { run += 1 }
                if run >= 3 {
                    let rest = bytes[(cursor + run)..<lineEnd]
                    if let current = open {
                        // 收尾：同一种字符、不短于开头、后面只有空白。
                        if char == current.char, run >= current.count, rest.allSatisfy({ $0 == space || $0 == tab }) {
                            open = nil
                        }
                    } else if char == tilde || !rest.contains(backtick) {
                        // 反引号围栏的信息串里不能有反引号（那是行内代码）。
                        open = (char, run)
                    }
                }
            }
            index = lineEnd + 1
        }
        return open
    }

    /// 记录里的字多半是从 JSON 解出来的、桥接的 `NSString`：逐字节读它每个字节都要经过 Objective-C，一条六七万字的消息要几毫秒。
    /// 先换成 Swift 自己的连续 UTF-8（本来就是的不拷贝）。
    static func native(_ text: String) -> String {
        var copy = text
        copy.makeContiguousUTF8()
        return copy
    }

    private static func longestRun(of character: Character, in text: String) -> Int {
        let text = native(text)
        let target = character.asciiValue ?? 0
        var longest = 0, current = 0
        for byte in text.utf8 {
            if byte == target {
                current += 1
                longest = max(longest, current)
            } else {
                current = 0
            }
        }
        return longest
    }
}

private typealias Markup = AgentTranscriptMarkup

extension AgentTranscriptDocument.Labels {
    /// 界面语言下的文案：和 `AgentHistoryText` 是同一批键。
    @MainActor static var current: Self {
        Self(
            thinking: String(localized: "思考"), output: String(localized: "输出"), result: String(localized: "结果"),
            image: String(localized: "图片（不显示）"), contextCompacted: String(localized: "上下文已压缩"),
            compactSummary: String(localized: "压缩摘要"), failed: AgentHistoryText.toolFailed,
            toolGroup: { count in
                String(localized: "\(count) 次工具调用", comment: "对话记录：连续几次工具调用折成一行时的标题")
            },
            oversized: { bytes in
                String(localized: "这条记录太大（\(Int64(bytes).formatted(.byteCount(style: .file)))），没有显示")
            },
            subagentEntry: AgentHistoryText.subagentEntry,
            // 同 `AgentHistoryText.showAll` / `clippedNote` 的键（那两个在主线程上，这里的闭包不在）。
            showAll: { count in String(localized: "显示全部（\(count) 字）") },
            clippedNote: { text in String(localized: "内容太长，只显示前 \(text.text.count) 字（共 \(text.totalCount) 字）。") },
            you: String(localized: "你"))
    }
}
