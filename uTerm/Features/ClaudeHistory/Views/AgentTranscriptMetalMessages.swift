import SwiftUI
import UDesignKit

/// Code 的会话记录整份画成一个 Metal 文档（markdown-core），两端共用这一层：SwiftUI 的外壳、最上最下那一行、
/// 「有新消息」的胶囊，和协调器（换文档、展开收起、往前 / 往后读一页、跟着末尾、搜索命中）。宿主视图是
/// `AgentTranscriptMetalView`（两端共用的一层配置）：通用的 Metal 文档宿主 `MarkdownDocumentView`（两端各一个、接口相同：
/// Mac 在 `uTerm/Features/Markdown/MarkdownDocumentView.swift`，iOS 在
/// `uTermMobile/Screens/Markdown/MarkdownDocumentView+iOS.swift`）加上记录的样子和行内图。
///
/// 文档由 `AgentTranscriptDocument` 拼。工具行、思考、通知这些单行由宿主画成行内图（`AgentTranscriptArtDrawing`），
/// 核心按尺寸排版、要像素时现画。记录最上、最下那一行（读取中、出错重试、加载更早 / 更晚、没有可显示的消息）是文档里宿主画的
/// 一行（`AgentTranscriptDocument.Edges`）；「有新消息」是盖在上面的 SwiftUI 胶囊；搜索命中的那一条由宿主在
/// 画布下面垫一块底色（`markedRange`）。读屏（VoiceOver）看不见 Metal 画的字：文档给出各项
/// （`AgentTranscriptDocument.accessibilityEntries`），宿主挂成元素。
///
/// 内容从哪来由 `AgentTranscriptFeed` 给：会话记录（`AgentTranscriptModel`）与聊天（`AgentChatFeed`，Mac 侧栏的 Agent）
/// 共用这一份协调器与宿主。接上新内容、流式多了字时只把变了的那几行换掉（`AgentTranscriptDocument.update(rows:)`），
/// 花的时间跟着末尾那一条走。聊天的样子（字号、气泡）由 `style` 给。
struct AgentTranscriptMetalMessages: View {
    let transcript: any AgentTranscriptFeed
    var onOpenSubagent: (AgentSubagentLink) -> Void = { _ in }
    /// nil = 会话记录的样子（`MarkdownDocumentStyle.transcript`）。
    var style: MarkdownDocumentStyle?
    var behavior = AgentTranscriptBehavior.transcript
    /// 宿主视图（「有新消息」、测试；聊天发出一条后滚到底）。
    var control: AgentTranscriptMetalControl?
    @State private var ownControl = AgentTranscriptMetalControl()

    var body: some View {
        let control = control ?? ownControl
        // 读这几样，条目变了（往前加页、接上新消息、对上了子代理的记录）、读取的状态变了、要滚到命中那一条时 SwiftUI 才来更新。
        ZStack(alignment: .bottom) {
            AgentTranscriptMetalRepresentable(transcript: transcript, items: transcript.items,
                                              subagentCount: transcript.subagentCount,
                                              edges: Self.edges(of: transcript, behavior: behavior),
                                              isWriting: transcript.isWritingInSlot,
                                              highlightedItemID: transcript.highlightedItemID,
                                              focusGeneration: transcript.focusGeneration,
                                              style: style, behavior: behavior, control: control,
                                              onOpenSubagent: onOpenSubagent)
                #if os(iOS)
                // 会话记录：字滚到 Home 条下面，不在底下空一截；视图自己按安全区留出最后一行的位置。
                // 聊天不这样：底下是输入区（`safeAreaInset` / `safeAreaBar`），它的高度不会变成这个视图的安全区，
                // 铺到它下面最后几条就被输入区盖住；视图摆在输入区上面，输入区、键盘一变视图跟着变高变矮（停在底上的留在底上）。
                .ignoresSafeArea(.container, edges: behavior.underlapsBottomSafeArea ? .bottom : [])
                #endif
            // 胶囊在安全区里面。
            if transcript.hasNewBelow {
                AgentNewMessagesPill {
                    transcript.setFollowsTail(true)
                    control.view?.scrollToEnd()
                }
                .padding(.bottom, 12)
                .transition(.opacity)
            }
        }
    }

    /// 最上、最下那一行：出错重试、读取中、「加载更早 / 更晚的消息」、没有可显示的消息。
    static func edges(of transcript: any AgentTranscriptFeed, behavior: AgentTranscriptBehavior) -> AgentTranscriptDocument.Edges {
        var edges = AgentTranscriptDocument.Edges()
        if let error = transcript.errorMessage {
            edges.top = AgentTranscriptArt(kind: .edge, symbol: "", title: String(localized: "重试"), subtitle: error,
                                           key: AgentTranscriptDocument.earlierKey)
        } else if transcript.isLoading {
            edges.top = AgentTranscriptArt(kind: .edge, symbol: "", title: "")
        } else if !transcript.reachedStart {
            edges.top = AgentTranscriptArt(kind: .edge, symbol: "arrow.up", title: String(localized: "加载更早的消息"),
                                           key: AgentTranscriptDocument.earlierKey)
        }
        if !transcript.reachedEnd {
            if transcript.isLoadingLater {
                edges.bottom = AgentTranscriptArt(kind: .edge, symbol: "", title: "")
            } else {
                edges.bottom = AgentTranscriptArt(kind: .edge, symbol: "arrow.down", title: AgentHistoryText.loadLater,
                                                  subtitle: transcript.laterErrorMessage ?? "",
                                                  key: AgentTranscriptDocument.laterKey)
            }
        } else if behavior.showsEmptyNote, transcript.reachedStart, transcript.errorMessage == nil,
                  !transcript.items.contains(where: \.isDisplayed) {
            edges.bottom = AgentTranscriptArt(kind: .edge, symbol: "", title: String(localized: "这个会话里没有可显示的消息。"),
                                              isNote: true)
        } else if behavior.endsWithSpacer {
            edges.bottom = AgentTranscriptArt(kind: .spacer, symbol: "", title: "")
        }
        return edges
    }
}

/// SwiftUI 那一侧拿得到的宿主视图（「有新消息」点了滚到底）。
@MainActor
final class AgentTranscriptMetalControl {
    weak var view: AgentTranscriptMetalView?
    /// 滚到这一条，顶边对齐视口顶边（控制台：「待你处理 ↑」跳到那张卡片）。
    fileprivate(set) var revealItem: (String) -> Void = { _ in }

    func reveal(itemID: String) { revealItem(itemID) }

    /// 视图拆掉再装上时回到原处（右侧面板的标签）；别处换会话都从末尾看起。
    let keepsPosition: Bool
    fileprivate var position: Position?

    struct Position {
        var transcript: ObjectIdentifier
        /// nil = 停在底上。
        var scrollY: CGFloat?
        var expanded: Set<String>
        var closed: Set<String>
        var process: AgentProcessState
    }

    init(keepsPosition: Bool = false) { self.keepsPosition = keepsPosition }
}

#if canImport(AppKit)
private typealias TranscriptViewRepresentable = NSViewRepresentable
#else
private typealias TranscriptViewRepresentable = UIViewRepresentable
#endif

/// 两端各有一个 `MarkdownDocumentView`（Mac 是 `NSView`、iOS 是 `UIView`），对这里给的是同一组接口。
private struct AgentTranscriptMetalRepresentable: TranscriptViewRepresentable {
    let transcript: any AgentTranscriptFeed
    let items: [AgentTranscriptItem]
    let subagentCount: Int
    let edges: AgentTranscriptDocument.Edges
    let isWriting: Bool
    let highlightedItemID: String?
    let focusGeneration: Int
    let style: MarkdownDocumentStyle?
    let behavior: AgentTranscriptBehavior
    let control: AgentTranscriptMetalControl
    let onOpenSubagent: (AgentSubagentLink) -> Void
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator() }

    #if canImport(AppKit)
    func makeNSView(context: Context) -> AgentTranscriptMetalView { makeView(context: context) }
    func updateNSView(_ view: AgentTranscriptMetalView, context: Context) { update(view, context: context) }
    static func dismantleNSView(_ view: AgentTranscriptMetalView, coordinator: Coordinator) { coordinator.savePosition() }
    #else
    func makeUIView(context: Context) -> AgentTranscriptMetalView { makeView(context: context) }
    func updateUIView(_ view: AgentTranscriptMetalView, context: Context) { update(view, context: context) }
    #endif

    private func makeView(context: Context) -> AgentTranscriptMetalView {
        let view = style.map { AgentTranscriptMetalView(frame: .zero, style: $0) } ?? AgentTranscriptMetalView(frame: .zero)
        let coordinator = context.coordinator
        view.onLink = { [weak coordinator] link in coordinator?.linkClicked(link) }
        view.onArt = { [weak coordinator] art in art.key.map { coordinator?.keyPressed($0) } }
        view.onKey = { [weak coordinator] key in coordinator?.keyPressed(key) }
        view.accessibilityEntries = { [weak coordinator] in coordinator?.accessibilityEntries() ?? [] }
        view.rowText = { [weak coordinator] offset in coordinator?.rowText(atByte: offset) }
        view.onNearTop = { [weak coordinator] in coordinator?.nearTop() }
        view.onUserScroll = { [weak coordinator] atEnd in coordinator?.userScrolled(atEnd: atEnd) }
        view.onBoxClick = { [weak coordinator] offset in coordinator?.clicked(atByte: offset) }
        view.menuItems = { [weak coordinator] offset in coordinator?.menuItems(atByte: offset) ?? [] }
        view.rowBoxes = { [weak coordinator] in coordinator?.rowBoxes() }
        view.keepsEndOnResize = behavior.keepsEndOnResize
        view.followTolerance = behavior.followTolerance
        view.trimsLastBlock = behavior.endsWithSpacer
        if behavior.countsFollowingAsAtEnd { view.isFollowingEnd = { [weak coordinator] in coordinator?.followsTail ?? false } }
        view.heldArea = { [weak coordinator] in coordinator?.heldArea }
        #if os(iOS)
        view.onBodySizeChange = { [weak coordinator] in coordinator?.bodySizeChanged() }
        switch behavior.keyboardDismissOnDrag {
        case .never: view.keyboardDismissMode = .none
        case .interactively: view.keyboardDismissMode = .interactive
        case .immediately: view.keyboardDismissMode = .onDrag
        }
        #endif
        coordinator.view = view
        coordinator.control = control
        control.view = view
        control.revealItem = { [weak coordinator] id in coordinator?.reveal(itemID: id) }
        return view
    }

    private func update(_ view: AgentTranscriptMetalView, context: Context) {
        control.view = view
        context.coordinator.openURL = openURL
        context.coordinator.onOpenSubagent = onOpenSubagent
        context.coordinator.update(transcript: transcript, items: items, subagentCount: subagentCount, edges: edges,
                                   isWriting: isWriting, highlightedItemID: highlightedItemID, focusGeneration: focusGeneration)
    }

    @MainActor
    final class Coordinator {
        weak var view: AgentTranscriptMetalView?
        weak var control: AgentTranscriptMetalControl?
        var openURL: OpenURLAction?
        var onOpenSubagent: (AgentSubagentLink) -> Void = { _ in }
        private weak var transcript: (any AgentTranscriptFeed)?
        private var transcriptID: ObjectIdentifier?
        private var preparedFor: ObjectIdentifier?
        private var items: [AgentTranscriptItem] = []
        private var subagentCount = 0
        private var document: AgentTranscriptDocument?
        private var layout: AgentTranscriptLayout?
        private var highlightedItemID: String?
        private var focusGeneration = 0
        /// 上一次更新时已经读到了文件末尾（从命中处往后一页页读，读完那一页之前不跟到底）。
        private var reachedEnd = true

        func update(transcript: any AgentTranscriptFeed, items: [AgentTranscriptItem], subagentCount: Int,
                    edges: AgentTranscriptDocument.Edges, isWriting: Bool, highlightedItemID: String?, focusGeneration: Int) {
            guard let view else { return }
            let loadedFrom = self.items.first?.id
            defer {
                // 前面的变了（刚打开、刚接了一页）：趁现在把再前面一页的卡片量好。
                if items.first?.id != loadedFrom || ObjectIdentifier(transcript) != preparedFor {
                    preparedFor = ObjectIdentifier(transcript)
                    view.measureSlotsAhead(transcript.slotsInEarlierPage())
                }
            }
            writingChanged(to: isWriting, transcript: transcript, view: view)
            let id = ObjectIdentifier(transcript)
            let isNew = id != transcriptID
            // 这一次换上的内容让页面变高时跟不跟到底：按换之前读没读到末尾（读完最后一页的那一次不跟，不跳过那一页）。
            view.keepsEndOnGrowth = isNew ? transcript.reachedEnd : reachedEnd
            let kept = isNew ? control?.position.flatMap { $0.transcript == id ? $0 : nil } : nil
            if isNew {
                if transcript.foldsProcess {
                    processSlots.others = transcript.slotSource
                    processSlots.state = kept?.process ?? AgentProcessState()
                    processSlots.process = { [weak self] in self?.layout?.process(slotID: $0) }
                    processSlots.actions = { [weak transcript] in transcript?.runActions ?? AgentRunActions() }
                    processSlots.record = { [weak self] in self?.record(of: $0) }
                    view.slotSource = processSlots
                } else {
                    view.slotSource = transcript.slotSource
                }
                slotVersions = [:]
            }
            let changedFrom = isNew ? 0 : Self.firstDifference(self.items, items)
            if isNew || changedFrom != nil || subagentCount != self.subagentCount {
                let start = CACurrentMediaTime()
                defer { view.updateDurations.append((CACurrentMediaTime() - start) * 1000) }
                transcript.itemsWillChange()
                let follows = !isNew && reachedEnd && transcript.followsTail && !isWriting
                let subagentsChanged = subagentCount != self.subagentCount
                self.subagentCount = subagentCount
                var expanded = isNew ? kept?.expanded ?? [] : document?.expanded ?? []
                let closed = isNew ? kept?.closed ?? [] : document?.closed ?? []
                self.transcript = transcript
                transcriptID = id
                self.items = items
                // 只有末尾变了（流式、接上新消息）：前面那些行照旧，从变了的那一行起重排。
                var unchangedRows = 0
                if !isNew, !subagentsChanged, let changedFrom,
                   let firstRow = self.layout?.update(items: items, changedFrom: changedFrom, isGroupable: { transcript.isGroupable($0) }) {
                    unchangedRows = firstRow
                } else {
                    self.layout = AgentTranscriptLayout(items: items, folds: transcript.foldsProcess) { transcript.isGroupable($0) }
                }
                guard let layout = self.layout else { return }
                // 从命中处打开的：命中那一条在折起来的组里就先展开。
                let revealsHit = isNew && highlightedItemID != nil
                if revealsHit, let hit = highlightedItemID { _ = layout.reveal(hit, expanding: &expanded) }
                self.highlightedItemID = highlightedItemID
                if isNew { self.focusGeneration = focusGeneration }
                // 接上了新消息、流式多了字、末尾那条换了样子：只换掉变了的那几行（第一行就变了的——往前加了一页——整篇换，
                // 核心把读者看着的字留在原处）。
                var handled = false
                if !isNew, !subagentsChanged, document?.edges == edges {
                    if let firstRow = document?.firstChange(rows: layout.rows, unchangedBefore: unchangedRows) {
                        // （整篇换的那条路要拿旧的一份对照，先别动它。）
                        if firstRow > 0, let change = document?.update(rows: layout.rows, unchangedBefore: firstRow) {
                            view.replace(change.edit, announces: false)
                            // 停在底上的不用这一下：页面变高时宿主自己留在底上（`keepsEndOnGrowth`），流式时不在主线程上
                            // 每批画一帧。不在底上又要跟（刚发出一条）的才滚。
                            if follows, !view.isAtEnd { view.scrollToEnd() }
                            if !follows { transcript.didGrow() }
                            handled = true
                        }
                    } else {
                        // 条目变了但画出来的一样（用量这类不画的）。
                        handled = true
                    }
                }
                if !handled {
                    let document = AgentTranscriptDocument(rows: layout.rows, expanded: expanded, closed: closed,
                                                           labels: labels(for: transcript, in: view),
                                                           subagents: subagentEntries(items, transcript: transcript), edges: edges,
                                                           reusing: isNew ? nil : self.document)
                    let keeping = isNew ? nil : self.document.flatMap { $0.anchor(whenBecoming: document) }
                    self.document = document
                    view.artLookup = { [weak self] address in self?.document?.art(forAddress: address) }
                    // 新打开的停在最后一条（从命中处打开的停在命中那一条）；接上了新消息、跟着末尾的到底；
                    // 往前加了一页的，核心把读者看着的字留在原处。
                    view.setMarkdown(document.markdown, isNewDocument: isNew, scrollsToEnd: isNew ? !revealsHit : follows,
                                     keeping: keeping)
                    if let y = kept?.scrollY { view.restoreScroll(y) }
                }
                view.markedRange = highlightedItemID.flatMap { self.document?.range(ofItem: $0) }
                if revealsHit, let range = view.markedRange { view.reveal(range) }
            } else if let edits = document?.setEdges(edges), !edits.isEmpty {
                // 文档已经是新的了：换掉那一段时宿主要按它查行内图（`prepareArt`）。
                for edit in edits { view.replace(edit) }
                view.markedRange = highlightedItemID.flatMap { document?.range(ofItem: $0) }
            }
            refreshSlots(items, transcript: transcript)
            // 放在换好文档之后：从不要到要时宿主马上报一次，那时要按新文档换成行。
            if transcript.reportsVisibleRows != (view.onVisibleRange != nil) {
                view.onVisibleRange = transcript.reportsVisibleRows ? { [weak self] range in self?.visibleRangeChanged(range) } : nil
            }
            if let pendingReveal, let range = document?.range(ofItem: pendingReveal) {
                self.pendingReveal = nil
                view.reveal(range)
            }
            // 框跟着用处的状态变（忙的时候不能编辑），文档不变也要重新要。
            view.refreshRowBoxes()
            reachedEnd = transcript.reachedEnd
            view.keepsEndOnGrowth = transcript.reachedEnd
            if highlightedItemID != self.highlightedItemID || focusGeneration != self.focusGeneration {
                self.highlightedItemID = highlightedItemID
                let refocus = focusGeneration != self.focusGeneration
                self.focusGeneration = focusGeneration
                focus(on: highlightedItemID, scrolls: refocus)
            }
        }

        /// 视图要拆了：记下读到哪、展开了哪些。
        func savePosition() {
            guard let control, control.keepsPosition, let view, let transcriptID, let document else { return }
            control.position = .init(transcript: transcriptID, scrollY: view.isAtEnd ? nil : view.scrollY, expanded: document.expanded, closed: document.closed,
                                     process: processSlots.state)
        }

        private var isWriting = false
        var heldArea: MarkdownHeldArea? { transcript?.heldArea }

        /// 开始在槽里打字：不跟着末尾，那一块露出来。打完了按停在哪算跟不跟。跟随状态露在界面上，等这一轮更新过去再改。
        private func writingChanged(to isWriting: Bool, transcript: any AgentTranscriptFeed, view: AgentTranscriptMetalView) {
            guard isWriting != self.isWriting else { return }
            self.isWriting = isWriting
            if isWriting { view.scheduleHeldReveal() }
            Task { @MainActor [weak self, weak transcript, weak view] in
                guard let self, let transcript, let view, self.isWriting == isWriting else { return }
                transcript.setFollowsTail(!isWriting && view.isNearEnd)
            }
        }

        /// 高亮这一条（nil = 不高亮了）；`scrolls`：命中那一条在折起来的组里就展开，再滚到视口中间。
        private func focus(on itemID: String?, scrolls: Bool) {
            guard let view, document != nil else { return }
            guard let itemID else {
                view.markedRange = nil
                return
            }
            if scrolls, let layout {
                var opened: Set<String> = []
                _ = layout.reveal(itemID, expanding: &opened)
                for key in opened where document?.expanded.contains(key) == false {
                    guard let edit = document?.toggle(key) else { continue }
                    view.replace(edit)
                }
            }
            view.markedRange = document?.range(ofItem: itemID)
            if scrolls, let range = view.markedRange { view.reveal(range) }
        }

        /// 视口里看得见的那一段源码变了：换成行交给用处。
        private func visibleRangeChanged(_ range: Range<Int>) {
            guard let document else { return }
            transcript?.visibleRowsChanged(document.rowIDs(overlapping: range))
        }

        /// 滚到这一条（文档里它那一段的开头），用户此后不跟着末尾。
        func reveal(itemID: String) {
            transcript?.setFollowsTail(false)
            guard let view, let range = document?.range(ofItem: itemID) else {
                // 还没在文档里（用处刚把它那一段载进来，文档下一次更新才有）：换上之后再滚。
                pendingReveal = itemID
                return
            }
            pendingReveal = nil
            view.reveal(range)
        }

        private var pendingReveal: String?

        /// 两份条目从第几条起不一样；一样返回 nil。
        static func firstDifference(_ old: [AgentTranscriptItem], _ new: [AgentTranscriptItem]) -> Int? {
            let common = min(old.count, new.count)
            var index = 0
            while index < common, old[index] == new[index] { index += 1 }
            return index == old.count && index == new.count ? nil : index
        }

        /// 每个槽上一次的内容版本：变了的叫宿主换上新内容、重量高度（审批卡变成运行中……）。
        private var slotVersions: [String: Int] = [:]
        private let processSlots = AgentProcessSlots()

        /// 派子代理的调用对上了记录：怎么打开它。
        private func record(of call: AgentToolCall) -> (() -> Void)? {
            guard let link = transcript?.subagentLink(for: call) else { return nil }
            return { [weak self] in self?.onOpenSubagent(link) }
        }

        private func refreshSlots(_ items: [AgentTranscriptItem], transcript: any AgentTranscriptFeed) {
            let open = openProcesses
            guard let source = transcript.slotSource ?? (open.isEmpty ? nil : processSlots), let view else {
                if !slotVersions.isEmpty { slotVersions = [:] }
                return
            }
            var versions: [String: Int] = [:]
            var changed: [String] = []
            for item in items {
                guard case .slot(let id) = item.kind else { continue }
                let version = source.slotVersion(id)
                versions[id] = version
                if let old = slotVersions[id], old != version { changed.append(id) }
            }
            for process in open {
                let version = processSlots.version(of: process)
                versions[process.slotID] = version
                if let old = slotVersions[process.slotID], old != version { changed.append(process.slotID) }
            }
            slotVersions = versions
            if !changed.isEmpty { view.refreshSlots(changed) }
        }

        private var openProcesses: [AgentProcess] {
            guard let document, !document.expanded.isEmpty, let layout else { return [] }
            return layout.rows.compactMap { row in
                guard case .process(let process) = row.entry, document.expanded.contains(process.key) else { return nil }
                return process
            }
        }

        /// 派子代理的调用（对上了它的记录的）→ 入口上的第二句（类型 · 大小）。
        private func subagentEntries(_ items: [AgentTranscriptItem], transcript: any AgentTranscriptFeed) -> [String: String] {
            guard transcript.subagentCount > 0 else { return [:] }
            var entries: [String: String] = [:]
            for item in items {
                guard case .toolCall(let call) = item.kind, let link = transcript.subagentLink(for: call) else { continue }
                entries[item.id] = AgentHistoryText.subagentEntryDetail(link)
            }
            return entries
        }

        /// 右键「拷贝文字」：点的地方（源码里的字节）落在哪一行，给那一行的字。
        func rowText(atByte offset: Int) -> String? {
            guard let document, let row = document.rowID(atByte: offset) else { return nil }
            return document.plainText(ofRow: row)
        }

        /// 读屏的各项（`AgentTranscriptDocument.accessibilityEntries`）；聊天可以把某几项换个样子（你说的话是按钮）。
        func accessibilityEntries() -> [AgentTranscriptDocument.AccessibilityEntry] {
            guard let entries = document?.accessibilityEntries(), let document else { return [] }
            guard let transcript else { return entries }
            return entries.map { entry in
                guard let itemID = document.rowID(atByte: entry.range.lowerBound),
                      let changed = transcript.accessibilityEntry(entry, itemID: itemID) else { return entry }
                return changed
            }
        }

        /// 点了一条消息（聊天：点你说的话进入编辑）。
        func clicked(atByte offset: Int) {
            guard let document, let itemID = document.rowID(atByte: offset) else { return }
            transcript?.clicked(itemID: itemID)
        }

        /// 右键菜单里按这一条追加的项（聊天：拷贝命令）。
        func menuItems(atByte offset: Int) -> [MarkdownMenuItem] {
            guard let document, let itemID = document.rowID(atByte: offset) else { return [] }
            return transcript?.menuItems(itemID: itemID) ?? []
        }

        var followsTail: Bool { transcript?.followsTail ?? false }

        /// 拼文档用的字，气泡按这份文档的正文字号量宽。
        private func labels(for transcript: any AgentTranscriptFeed, in view: AgentTranscriptMetalView) -> AgentTranscriptDocument.Labels {
            var labels = transcript.documentLabels()
            let size = view.bodySize
            labels.bubbleWidth = { AgentTranscriptArtDrawing.bubbleWidth($0, bodySize: size) }
            labels.codeBubbleWidth = { AgentTranscriptArtDrawing.codeBubbleWidth($0, bodySize: size) }
            return labels
        }

        #if os(iOS)
        /// 「文字大小」变了：气泡的宽写在文档里，按新字号重拼一遍。
        func bodySizeChanged() {
            guard let view, let transcript, let layout, let old = document else { return }
            let document = AgentTranscriptDocument(rows: layout.rows, expanded: old.expanded, closed: old.closed,
                                                   labels: labels(for: transcript, in: view), subagents: old.subagents,
                                                   edges: old.edges)
            self.document = document
            view.setMarkdown(document.markdown, isNewDocument: false, scrollsToEnd: reachedEnd && transcript.followsTail)
            view.markedRange = highlightedItemID.flatMap(document.range(ofItem:))
            view.refreshRowBoxes()
        }
        #endif

        /// 可点的那几条的气泡在文档里的位置。
        func rowBoxes() -> MarkdownRowBoxes? {
            guard let document, let spec = transcript?.clickableItems() else { return nil }
            let boxes = spec.itemIDs.compactMap(document.bubbleBox(ofItem:))
            return MarkdownRowBoxes(boxes: boxes.sorted { $0.range.lowerBound < $1.range.lowerBound },
                                    symbol: spec.symbol, help: spec.help)
        }

        /// 点了一行（行内图，或读屏按下了它）：子代理入口打开那份记录，最上最下那一行往前 / 往后读一页，能展开的展开、收起。
        func keyPressed(_ key: String) {
            if key == AgentTranscriptDocument.earlierKey {
                guard let transcript else { return }
                // 要往前看：不再跟着末尾走（内容不满一屏时点「加载更早」也不会被拽回底部）。
                transcript.setFollowsTail(false)
                Task { await transcript.loadEarlier() }
                return
            }
            if key == AgentTranscriptDocument.laterKey {
                guard let transcript else { return }
                Task { await transcript.loadLater() }
                return
            }
            if let itemID = AgentTranscriptDocument.subagentItemID(fromKey: key) {
                guard let item = items.first(where: { $0.id == itemID }), case .toolCall(let call) = item.kind,
                      let link = transcript?.subagentLink(for: call) else { return }
                onOpenSubagent(link)
                return
            }
            if transcript?.keyPressed(key) == true { return }
            guard let edit = document?.toggle(key) else { return }
            view?.replace(edit)
            view?.markedRange = highlightedItemID.flatMap { document?.range(ofItem: $0) }
        }

        func linkClicked(_ link: String) {
            if let url = URL(string: link) { openURL?(url) }
        }

        /// 用户自己滚动（滚轮、触控板、拖滚动条）：停在底上就跟着末尾走、「有新消息」消掉；往上翻了就不跟。
        /// 从命中处打开、后面还没读完的，滚到底再往后读一页（不自动一口气读到末尾）。
        func userScrolled(atEnd: Bool) {
            guard let transcript else { return }
            if transcript.followsTail != atEnd || (atEnd && transcript.hasNewBelow) { transcript.setFollowsTail(atEnd) }
            if atEnd, !transcript.reachedEnd { Task { await transcript.loadLater() } }
        }

        /// 滚到了顶上附近：往前读一页。
        func nearTop() {
            guard let transcript, !transcript.reachedStart, !transcript.isLoading else { return }
            transcript.setFollowsTail(false)
            Task { await transcript.loadEarlier() }
        }
    }
}

