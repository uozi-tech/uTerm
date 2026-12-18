import SwiftUI
import UDesignKit

/// Code 标签页的会话记录整份画成一个 Metal 文档（markdown-core），两端共用这一层：SwiftUI 的外壳、最上最下那一行、
/// 「有新消息」的胶囊，和协调器（换文档、展开收起、往前 / 往后读一页、跟着末尾、搜索命中）。宿主视图是
/// `AgentTranscriptMetalView`（两端共用的一层配置）：通用的 Metal 文档宿主 `MarkdownDocumentView`（两端各一个、接口相同：
/// Mac 在 `uTerm/Features/Markdown/MarkdownDocumentView.swift`，iOS 在
/// `uTermMobile/Screens/Markdown/MarkdownDocumentView+iOS.swift`）加上记录的样子和行内图。
///
/// 文档由 `AgentTranscriptDocument` 拼。工具行、思考、通知这些单行由宿主画成行内图（`AgentTranscriptArtDrawing`），
/// 核心按尺寸排版、要像素时现画。记录最上、最下那一行（读取中、出错重试、加载更早 / 更晚、没有可显示的消息）是文档里宿主画的
/// 一行（`AgentTranscriptDocument.Edges`）；「有新消息」是盖在上面的 SwiftUI 胶囊（同之前的记录）；搜索命中的那一条由宿主在
/// 画布下面垫一块底色（`markedRange`）。读屏（VoiceOver）看不见 Metal 画的字：文档给出各项
/// （`AgentTranscriptDocument.accessibilityEntries`），宿主挂成元素。
struct AgentTranscriptMetalMessages: View {
    let transcript: AgentTranscriptModel
    var onOpenSubagent: (AgentSubagentLink) -> Void = { _ in }
    @State private var control = AgentTranscriptMetalControl()

    var body: some View {
        // 读这几样，条目变了（往前加页、接上新消息、对上了子代理的记录）、读取的状态变了、要滚到命中那一条时 SwiftUI 才来更新。
        ZStack(alignment: .bottom) {
            AgentTranscriptMetalRepresentable(transcript: transcript, items: transcript.items,
                                              subagentCount: transcript.subagentLinks.count,
                                              edges: Self.edges(of: transcript),
                                              highlightedItemID: transcript.highlightedItemID,
                                              focusGeneration: transcript.focusGeneration,
                                              control: control, onOpenSubagent: onOpenSubagent)
                #if os(iOS)
                // 字滚到 Home 条下面（同之前的 SwiftUI 列表），不在底下空一截；视图自己按安全区留出最后一行的位置。
                .ignoresSafeArea(.container, edges: .bottom)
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

    /// 最上、最下那一行，照现在的记录（`AgentTranscriptLoadEarlier`、`AgentTranscriptLoadLater`、没有可显示的消息）。
    static func edges(of transcript: AgentTranscriptModel) -> AgentTranscriptDocument.Edges {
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
        } else if transcript.reachedStart, transcript.errorMessage == nil, !transcript.items.contains(where: \.isDisplayed) {
            edges.bottom = AgentTranscriptArt(kind: .edge, symbol: "", title: String(localized: "这个会话里没有可显示的消息。"),
                                              isNote: true)
        }
        return edges
    }
}

/// SwiftUI 那一侧拿得到的宿主视图（「有新消息」点了滚到底）。
@MainActor
final class AgentTranscriptMetalControl {
    weak var view: AgentTranscriptMetalView?
}

#if canImport(AppKit)
private typealias TranscriptViewRepresentable = NSViewRepresentable
#else
private typealias TranscriptViewRepresentable = UIViewRepresentable
#endif

/// 两端各有一个 `MarkdownDocumentView`（Mac 是 `NSView`、iOS 是 `UIView`），对这里给的是同一组接口。
private struct AgentTranscriptMetalRepresentable: TranscriptViewRepresentable {
    let transcript: AgentTranscriptModel
    let items: [AgentTranscriptItem]
    let subagentCount: Int
    let edges: AgentTranscriptDocument.Edges
    let highlightedItemID: String?
    let focusGeneration: Int
    let control: AgentTranscriptMetalControl
    let onOpenSubagent: (AgentSubagentLink) -> Void
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator() }

    #if canImport(AppKit)
    func makeNSView(context: Context) -> AgentTranscriptMetalView { makeView(context: context) }
    func updateNSView(_ view: AgentTranscriptMetalView, context: Context) { update(view, context: context) }
    #else
    func makeUIView(context: Context) -> AgentTranscriptMetalView { makeView(context: context) }
    func updateUIView(_ view: AgentTranscriptMetalView, context: Context) { update(view, context: context) }
    #endif

    private func makeView(context: Context) -> AgentTranscriptMetalView {
        let view = AgentTranscriptMetalView(frame: .zero)
        let coordinator = context.coordinator
        view.onLink = { [weak coordinator] link in coordinator?.linkClicked(link) }
        view.onArt = { [weak coordinator] art in art.key.map { coordinator?.keyPressed($0) } }
        view.onKey = { [weak coordinator] key in coordinator?.keyPressed(key) }
        view.accessibilityEntries = { [weak coordinator] in coordinator?.accessibilityEntries() ?? [] }
        view.rowText = { [weak coordinator] offset in coordinator?.rowText(atByte: offset) }
        view.onNearTop = { [weak coordinator] in coordinator?.nearTop() }
        view.onUserScroll = { [weak coordinator] atEnd in coordinator?.userScrolled(atEnd: atEnd) }
        coordinator.view = view
        control.view = view
        return view
    }

    private func update(_ view: AgentTranscriptMetalView, context: Context) {
        control.view = view
        context.coordinator.openURL = openURL
        context.coordinator.onOpenSubagent = onOpenSubagent
        context.coordinator.update(transcript: transcript, items: items, subagentCount: subagentCount, edges: edges,
                                   highlightedItemID: highlightedItemID, focusGeneration: focusGeneration)
    }

    @MainActor
    final class Coordinator {
        weak var view: AgentTranscriptMetalView?
        var openURL: OpenURLAction?
        var onOpenSubagent: (AgentSubagentLink) -> Void = { _ in }
        private weak var transcript: AgentTranscriptModel?
        private var transcriptID: ObjectIdentifier?
        private var items: [AgentTranscriptItem] = []
        private var subagentCount = 0
        private var document: AgentTranscriptDocument?
        private var layout: AgentTranscriptLayout?
        private var highlightedItemID: String?
        private var focusGeneration = 0
        /// 上一次更新时已经读到了文件末尾（从命中处往后一页页读，读完那一页之前不跟到底）。
        private var reachedEnd = true

        func update(transcript: AgentTranscriptModel, items: [AgentTranscriptItem], subagentCount: Int,
                    edges: AgentTranscriptDocument.Edges, highlightedItemID: String?, focusGeneration: Int) {
            guard let view else { return }
            let id = ObjectIdentifier(transcript)
            let isNew = id != transcriptID
            // 这一次换上的内容让页面变高时跟不跟到底：按换之前读没读到末尾（读完最后一页的那一次不跟，不跳过那一页）。
            view.keepsEndOnGrowth = isNew ? transcript.reachedEnd : reachedEnd
            if isNew || items != self.items || subagentCount != self.subagentCount {
                let start = CACurrentMediaTime()
                defer { view.updateDurations.append((CACurrentMediaTime() - start) * 1000) }
                let follows = !isNew && reachedEnd && transcript.followsTail
                self.subagentCount = subagentCount
                var expanded = isNew ? [] : document?.expanded ?? []
                self.transcript = transcript
                transcriptID = id
                self.items = items
                let layout = AgentTranscriptLayout(items: items) { transcript.subagentLink(for: $0) == nil }
                self.layout = layout
                // 从命中处打开的：命中那一条在折起来的组里就先展开。
                let revealsHit = isNew && highlightedItemID != nil
                if revealsHit, let hit = highlightedItemID { _ = layout.reveal(hit, expanding: &expanded) }
                var labels = AgentTranscriptDocument.Labels.current
                labels.bubbleWidth = { AgentTranscriptArtDrawing.bubbleWidth($0) }
                labels.codeBubbleWidth = { AgentTranscriptArtDrawing.codeBubbleWidth($0) }
                let document = AgentTranscriptDocument(rows: layout.rows, expanded: expanded, labels: labels,
                                                       subagents: subagentEntries(items, transcript: transcript), edges: edges)
                self.document = document
                self.highlightedItemID = highlightedItemID
                if isNew { self.focusGeneration = focusGeneration }
                view.artLookup = { [weak self] address in self?.document?.art(forAddress: address) }
                // 新打开的停在最后一条（从命中处打开的停在命中那一条）；接上了新消息、跟着末尾的到底；
                // 往前加了一页的，核心把读者看着的字留在原处。
                view.setMarkdown(document.markdown, isNewDocument: isNew, scrollsToEnd: isNew ? !revealsHit : follows)
                view.markedRange = highlightedItemID.flatMap(document.range(ofItem:))
                if revealsHit, let range = view.markedRange { view.reveal(range) }
            } else if var document, edges != document.edges {
                for edit in document.setEdges(edges) { view.replace(edit) }
                self.document = document
                view.markedRange = highlightedItemID.flatMap(document.range(ofItem:))
            }
            reachedEnd = transcript.reachedEnd
            view.keepsEndOnGrowth = transcript.reachedEnd
            if highlightedItemID != self.highlightedItemID || focusGeneration != self.focusGeneration {
                self.highlightedItemID = highlightedItemID
                let refocus = focusGeneration != self.focusGeneration
                self.focusGeneration = focusGeneration
                focus(on: highlightedItemID, scrolls: refocus)
            }
        }

        /// 高亮这一条（nil = 不高亮了）；`scrolls`：命中那一条在折起来的组里就展开，再滚到视口中间。
        private func focus(on itemID: String?, scrolls: Bool) {
            guard let view, var document else { return }
            guard let itemID else {
                view.markedRange = nil
                return
            }
            if scrolls, let layout {
                var opened: Set<String> = []
                _ = layout.reveal(itemID, expanding: &opened)
                for key in opened where !document.expanded.contains(key) {
                    if let edit = document.toggle(key) { view.replace(edit) }
                }
                self.document = document
            }
            view.markedRange = document.range(ofItem: itemID)
            if scrolls, let range = view.markedRange { view.reveal(range) }
        }

        /// 派子代理的调用（对上了它的记录的）→ 入口上的第二句（类型 · 大小）。
        private func subagentEntries(_ items: [AgentTranscriptItem], transcript: AgentTranscriptModel) -> [String: String] {
            guard !transcript.subagentLinks.isEmpty else { return [:] }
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

        /// 读屏的各项（`AgentTranscriptDocument.accessibilityEntries`）。
        func accessibilityEntries() -> [AgentTranscriptDocument.AccessibilityEntry] {
            document?.accessibilityEntries() ?? []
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
            guard var document, let edit = document.toggle(key) else { return }
            self.document = document
            view?.replace(edit)
            view?.markedRange = highlightedItemID.flatMap(document.range(ofItem:))
        }

        func linkClicked(_ link: String) {
            if let key = AgentTranscriptDocument.expansionKey(fromLink: link) {
                guard var document, let edit = document.toggle(key) else { return }
                self.document = document
                view?.replace(edit)
            } else if let url = URL(string: link) {
                openURL?(url)
            }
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

