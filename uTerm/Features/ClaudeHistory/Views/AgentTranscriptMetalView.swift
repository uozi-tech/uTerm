import AppKit
import MarkdownCore
import QuartzCore
import SwiftUI
import UDesignKit

/// Code 标签页的会话记录整份画成一个 Metal 文档（markdown-core，只 Mac）。开关
/// `DefaultsKey.transcriptMetalRenderer`（默认开、设置里没有，`defaults write` 关掉），关着时是旧的 `AgentTranscriptMessages`。
///
/// 文档由 `AgentTranscriptDocument` 拼；这里只管宿主：`NSScrollView` 里一块和页面一样高的空视图（`TranscriptPageArea`）
/// 接鼠标、给滚动条一个高度，上面盖一块和视口一样大的 `CAMetalLayer`（`TranscriptPageCanvas`）跟着滚动挪，核心往里画当前那一屏。
/// 做法照上游 markdown-preview 的 `NativeRendererView`（MIT），只抄了排版、画帧、滚动、选字、⌘C、点链接这几样，
/// 没有编辑（光标、输入法）、图片、图表。
///
/// 工具行、思考、通知这些单行由宿主画成行内图（`AgentTranscriptArtDrawing`），核心按尺寸排版、要像素时现画。
///
/// 记录最上、最下那一行（读取中、出错重试、加载更早 / 更晚、没有可显示的消息）是文档里宿主画的一行（`AgentTranscriptDocument.Edges`）；
/// 「有新消息」是盖在上面的 SwiftUI 胶囊（同现在的记录）；搜索命中的那一条由宿主在画布下面垫一块底色（`markedRange`）。
///
/// 读屏（VoiceOver）看不见 Metal 画的字：文档给出各项（`AgentTranscriptDocument.accessibilityEntries`），这里挂成元素。
///
/// 还没有的：悬停时整行的淡底色（行内图画不到自己外面）、跟随实时输出时的动画。
struct AgentTranscriptMetalMessages: View {
    let transcript: AgentTranscriptModel
    var onOpenSubagent: (AgentSubagentLink) -> Void = { _ in }
    @State private var control = AgentTranscriptMetalControl()

    var body: some View {
        // 读这几样，条目变了（往前加页、接上新消息、对上了子代理的记录）、读取的状态变了、要滚到命中那一条时 SwiftUI 才来更新。
        AgentTranscriptMetalRepresentable(transcript: transcript, items: transcript.items,
                                          subagentCount: transcript.subagentLinks.count,
                                          edges: Self.edges(of: transcript),
                                          highlightedItemID: transcript.highlightedItemID,
                                          focusGeneration: transcript.focusGeneration,
                                          control: control, onOpenSubagent: onOpenSubagent)
            .overlay(alignment: .bottom) {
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

private struct AgentTranscriptMetalRepresentable: NSViewRepresentable {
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

    func makeNSView(context: Context) -> AgentTranscriptMetalView {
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

    func updateNSView(_ view: AgentTranscriptMetalView, context: Context) {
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

// MARK: - 宿主视图

@MainActor
final class AgentTranscriptMetalView: NSView {
    /// 核心的渲染器。`deinit` 里要读，所以是 unsafe。
    nonisolated(unsafe) private var ctx: UnsafeMutableRawPointer?
    nonisolated(unsafe) private var renderLoop: AgentTranscriptRenderLoop!
    private let scrollView = TranscriptScrollView()
    fileprivate let page = TranscriptPageArea()
    private let canvas = TranscriptPageCanvas()
    private(set) var hasDocument = false
    private var laidOutSize = NSSize.zero
    private var laidOutScale = 0.0
    /// 下一次排版完停到末尾。
    private var pendingEnd = false
    private var styleIsStale = false
    /// 用户自己滚过（滚轮、拖滚动条）：之后滚到顶上附近才往前读。打开时程序滚到底不算。
    private var userScrolled = false
    /// 字体要活到核心拿走为止（核心自己留一份引用）；留着也方便下一次给样式。
    private var fonts: [NSFont] = []

    /// 点了链接（文档里原样的目标）。
    var onLink: ((String) -> Void)?
    /// 点了一行宿主画的行内图。
    var onArt: ((AgentTranscriptArt) -> Void)?
    /// 读屏按下了一项（它的键，同点行内图）。
    var onKey: ((String) -> Void)?
    /// 读屏的各项（由协调器按文档给），文档变了才重新要。
    var accessibilityEntries: (() -> [AgentTranscriptDocument.AccessibilityEntry])?
    /// 文档每变一次加一：读屏的元素表按它作废。
    private var documentGeneration = 0
    private var accessibilityCache: (generation: Int, elements: [TranscriptAccessibilityElement])?
    /// 编号 → 元素：文档变了同一项还是同一个元素，读屏的焦点不丢。
    private var accessibilityElementsByID: [String: TranscriptAccessibilityElement] = [:]
    /// 源码里的一个字节落在哪一行，给那一行的字（右键「拷贝文字」）。
    var rowText: ((Int) -> String?)?
    /// 图片地址 → 宿主画的行内图（`AgentTranscriptDocument.art(forAddress:)`）。
    var artLookup: ((String) -> AgentTranscriptArt?)?
    /// 上次答行内图尺寸时的栏宽：栏宽变了就让核心重要尺寸（一行最宽到栏宽，摘要截得不一样）。
    private var artColumnWidth: CGFloat = 0
    /// 给过核心像素的行内图（地址 → 核心要的像素尺寸）：悬停时按这个尺寸重画一张换上去。
    private var artPixels: [String: (width: Int, height: Int)] = [:]
    /// 指针下面那一行可展开的行内图的地址（露出箭头）。
    private var hoveredArt: String?
    /// 指针下面的代码块的「拷贝」按钮（同 `ChatCodeBlock` 的顶栏按钮，核心不画）。
    private let codeCopy = TranscriptCodeCopyButton()
    /// 用户滚到了页面顶上附近。
    var onNearTop: (() -> Void)?
    /// 用户自己滚动时报一次停在了哪：到底了没有（程序滚的不报）。
    var onUserScroll: ((Bool) -> Void)?
    /// 搜索命中的那一条在源码里占的字节：画布下面垫一块强调色的淡底、左边一道线（同现在的记录的 `AgentTranscriptHighlight`），
    /// 画在一栏外面一点，不挤动排版。nil = 不垫。
    var markedRange: Range<Int>? {
        didSet { if markedRange != oldValue { placeMark() } }
    }
    private let mark = TranscriptRowMark()
    /// 下一次排版完滚到这一段（视口中间）。
    private var pendingReveal: Range<Int>?
    /// 滚到了中间的那一段：上面的行要了尺寸、排准了估高的部分，它会被挤开，用户自己滚之前每次排版变了都再放回中间。
    private var centeredRange: Range<Int>?
    /// 最近一次滚轮事件的时刻、是不是正在拖滚动条 / 触控板在滚：这时候的滚动是用户的。
    private var lastWheel: CFTimeInterval = 0
    private var isLiveScrolling = false
    /// 程序自己在滚（停到末尾、滚到命中那一条）：不当成用户滚的。
    private var isScrollingItself = false
    /// 能横着滚的块（比一栏宽的表格、没折行的长代码行）：核心给的位置和滚到哪了，按 `sidewaysWindow` 那一段页面问的。
    private var sideways: [mdcore_scrolling_code] = []
    private var sidewaysWindow: ClosedRange<CGFloat>?
    /// 每个能横着滚的块下面一条滚动条（核心不画），按块的编号。
    private var sidewaysBars: [Int: TranscriptSidewaysBar] = [:]
    /// 这一次触控板手势是横着滚哪一块（手势开始时按方向定下，之后连惯性都照它走）；nil = 竖着滚。
    private var sidewaysGesture: Int?

    /// 字画得重多少（核心补丁 #4，`mdcore_style.glyph_weight`）：核心不做字体平滑、按灰度覆盖率画，同样的字重看着比
    /// AppKit 画的细；2026-12-13 用户报「字体可以稍微加粗一点点」。中日韩字（苹方常规与中等之间没有别的档）一起加粗。
    nonisolated static let defaultGlyphWeight = 0.25
    var glyphWeight = AgentTranscriptMetalView.defaultGlyphWeight {
        didSet {
            guard glyphWeight != oldValue else { return }
            styleIsStale = true
            needsLayout = true
        }
    }

    /// 页面变高时停在底上的跟着到底（行内图要了尺寸、接上了新消息、排准了估高的部分）。从命中处打开、后面还没读完时关着：
    /// 往后读了一页不把视口拽到底（同现在的记录的 `AgentTranscriptGrowthAnchor`）。
    var keepsEndOnGrowth = true
    /// 这份文档的第一帧在主线程上画完的时刻（`CACurrentMediaTime`），探针量打开耗时用。换文档清零。
    private(set) var firstFrameTime: CFTimeInterval?
    /// 主线程上画了几帧（显示链接画的不算），测试用。
    private(set) var mainThreadFrames = 0
    /// ⌘C 写到哪块剪贴板（测试换成自己的，不动用户的剪贴板）。
    var pasteboard: NSPasteboard = .general
    /// 核心画的那一层（测试读回像素用）。
    var canvasLayer: TranscriptMetalLayer { canvas.metalLayer }

    /// 画面已经画到当前滚动位置（测试读回像素前等它）。
    var frameIsCurrent: Bool { renderLoop.hasDrawn(at: scrollY) }
    /// 每次换上新条目（拼文档 + 交给核心 + 主线程上画的那一帧）在主线程上花了多久（毫秒），测试用。
    var updateDurations: [Double] = []
    /// 取走画帧循环记下的每帧耗时（毫秒），测试用。
    func takeDrawDurations() -> [Double] { renderLoop.takeDrawDurations() }

    /// 核心手里的 Markdown 原文。
    var sourceText: String {
        var length = 0
        guard let source = mdcore_source(ctx, &length) else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: source, count: length), as: UTF8.self)
    }

    /// 页面在文档坐标里的范围（顶和高）。
    var pageFrame: NSRect { page.frame }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        ctx = mdcore_create(Unmanaged.passUnretained(canvas.metalLayer).toOpaque())
        renderLoop = AgentTranscriptRenderLoop(ctx: ctx)
        renderLoop.didChangeLayout = { [weak self] in
            self?.updatePageArea()
            self?.recenter()
            self?.placeMark()
            self?.refreshSideways(force: true)
        }
        renderLoop.wantsImages = { [weak self] in self?.answerImageRequests() }
        giveStyleToCore()

        page.owner = self
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        // 滚到头不回弹（2026-12-12 用户要求，同现在的记录与 Markdown 预览）。
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .none
        scrollView.documentView = page
        page.addSubview(mark)
        page.addSubview(canvas)
        page.addSubview(codeCopy)
        codeCopy.onCopy = { [weak self] id in self?.copyCode(id) }
        addSubview(scrollView)
        placeCanvas()
        scrollView.sidewaysScroll = { [weak self] event in
            guard let self else { return false }
            return scrollSideways(event, at: page.convert(event.locationInWindow, from: nil))
        }
        scrollView.onUserScroll = { [weak self] in
            self?.userScrolled = true
            self?.lastWheel = CACurrentMediaTime()
            self?.centeredRange = nil
        }
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(pageDidScroll),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(userWillScroll),
                                               name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        NotificationCenter.default.addObserver(self, selector: #selector(userDidScroll),
                                               name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        renderLoop.stop()
        mdcore_destroy(ctx)
    }

    // MARK: 文档

    /// 换上一篇 Markdown。同一份记录的新文字（接上了新消息、往前加了一页）核心只重排变了的块、留住读者的位置；
    /// `isNewDocument` 是另一份记录：清掉选区。`scrollsToEnd`：排完停到末尾。
    func setMarkdown(_ markdown: String, isNewDocument: Bool, scrollsToEnd: Bool) {
        var text = markdown
        text.makeContiguousUTF8()
        text.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { chars in
                if let base = chars.baseAddress {
                    mdcore_set_markdown(ctx, base, chars.count)
                } else {
                    "".withCString { mdcore_set_markdown(ctx, $0, 0) }
                }
            }
        }
        if isNewDocument {
            mdcore_select_none(ctx)
            firstFrameTime = nil
            userScrolled = false
            pendingReveal = nil
            centeredRange = nil
        }
        hasDocument = true
        documentGeneration += 1
        if scrollsToEnd { pendingEnd = true }
        relayout(force: true)
    }

    /// 换掉文档里的一段（展开、收起一行）。
    func replace(_ edit: AgentTranscriptDocument.Edit) {
        var text = edit.text
        text.makeContiguousUTF8()
        text.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { chars in
                "".withCString { empty in
                    mdcore_replace_text(ctx, edit.start, edit.end, chars.baseAddress ?? empty, chars.count)
                }
            }
        }
        documentGeneration += 1
        // 展开、收起了一行：读屏重新读元素表（展开的内容多出来几项）。
        NSAccessibility.post(element: page, notification: .layoutChanged)
        setNeedsDraw()
    }

    /// 滚到页面底上（「有新消息」点了）。
    func scrollToEnd() {
        guard hasPageToDraw else {
            pendingEnd = true
            return
        }
        let viewHeight = visibleHeight
        drawNow { [ctx] in
            mdcore_layout_end(ctx)
            var top = 0.0, height = 0.0
            _ = mdcore_page_area(ctx, &top, &height)
            return Self.clamped(top + height, top: top, height: height, viewHeight: viewHeight)
        }
    }

    /// 把源码里这一段滚到视口中间（比视口高的，顶上留一截）。还没排过版的等排版时再滚。
    func reveal(_ range: Range<Int>) {
        centeredRange = range
        guard hasPageToDraw, laidOutSize != .zero else {
            pendingReveal = range
            pendingEnd = false
            return
        }
        let viewHeight = visibleHeight
        drawNow { [ctx] in Self.revealTarget(ctx, range: range, viewHeight: viewHeight) }
        placeMark()
    }

    /// 排版变了：滚到中间的那一段放回中间（用户还没自己滚的话）。
    private func recenter() {
        guard let range = centeredRange, hasPageToDraw, laidOutSize != .zero,
              let target = Self.revealTarget(ctx, range: range, viewHeight: visibleHeight) else { return }
        updatePageArea()
        guard abs(target - scrollY) > 0.5 else { return }
        isScrollingItself = true
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped(target)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isScrollingItself = false
        setNeedsDraw()
    }

    /// 这一段滚到视口中间时视口的顶在哪；不在文档里为 nil（不动）。
    nonisolated private static func revealTarget(_ ctx: UnsafeMutableRawPointer?, range: Range<Int>,
                                                 viewHeight: CGFloat) -> Double? {
        var top = 0.0, bottom = 0.0
        guard mdcore_range_place(ctx, range.lowerBound, range.upperBound, &top, &bottom) else { return nil }
        var pageTop = 0.0, height = 0.0
        _ = mdcore_page_area(ctx, &pageTop, &height)
        let target = bottom - top > viewHeight - 48 ? top - 24 : (top + bottom) / 2 - viewHeight / 2
        return clamped(target, top: pageTop, height: height, viewHeight: viewHeight)
    }

    /// 命中那一条的底色挪到它现在的位置（排版变了、栏宽变了之后）。
    private func placeMark() {
        guard let range = markedRange, hasDocument else {
            mark.isHidden = true
            return
        }
        var top = 0.0, bottom = 0.0
        guard mdcore_range_place(ctx, range.lowerBound, range.upperBound, &top, &bottom) else {
            mark.isHidden = true
            return
        }
        let width = columnWidth
        let frame = NSRect(x: (bounds.width - width) / 2 - 8, y: top - 5, width: width + 16, height: bottom - top + 10)
        if mark.frame != frame { mark.frame = frame }
        mark.isHidden = false
    }

    /// 视口停在页面底上（差几个点也算）。
    var isAtEnd: Bool {
        guard hasDocument else { return true }
        return scrollY >= page.frame.maxY - visibleHeight - 4
    }

    // MARK: 排版与画帧

    private var scrollY: CGFloat { scrollView.contentView.bounds.origin.y }
    private var visibleHeight: CGFloat { scrollView.contentView.bounds.height }
    private var hasPageToDraw: Bool { hasDocument && window != nil && bounds.width > 0 && bounds.height > 0 }

    private func clamped(_ y: CGFloat) -> CGFloat {
        Self.clamped(y, top: page.frame.minY, height: page.frame.height, viewHeight: visibleHeight)
    }

    nonisolated private static func clamped(_ y: CGFloat, top: CGFloat, height: CGFloat, viewHeight: CGFloat) -> CGFloat {
        min(max(top, y), max(top, top + height - viewHeight))
    }

    /// 画布盖在页面露出来的那一块上，和视图一样大，跟着滚动挪，在屏幕上不动。
    private func placeCanvas() {
        let frame = NSRect(x: 0, y: scrollY, width: bounds.width, height: bounds.height)
        if canvas.frame != frame { canvas.frame = frame }
    }

    @objc private func pageDidScroll() {
        placeCanvas()
        mdcore_note_scroll(ctx, scrollY)
        setNeedsDraw()
        if userScrolled, hasDocument, scrollY - page.frame.minY < 600 { onNearTop?() }
        refreshSideways()
        // 用户在滚（滚轮和触控板的惯性都会来滚轮事件，拖滚动条在 live scroll 里）：报一次到没到底。
        if hasDocument, !isScrollingItself, isLiveScrolling || CACurrentMediaTime() - lastWheel < 0.3 {
            onUserScroll?(isAtEnd)
        }
    }

    @objc private func userWillScroll() {
        userScrolled = true
        isLiveScrolling = true
        centeredRange = nil
    }

    @objc private func userDidScroll() {
        isLiveScrolling = false
        if hasDocument { onUserScroll?(isAtEnd) }
    }

    private func setNeedsDraw() {
        guard hasPageToDraw else { return }
        renderLoop.requestFrame(at: scrollY)
    }

    /// 页面在核心里的范围（顶和高）给滚动视图。核心排了估高的部分后，顶不一定是 0，露着的字的位置不变。
    fileprivate func updatePageArea() {
        var top = 0.0, height = 0.0
        _ = mdcore_page_area(ctx, &top, &height)
        let frame = NSRect(x: 0, y: top, width: bounds.width, height: max(height, visibleHeight, 1))
        guard page.frame != frame else { return }
        let wasAtEnd = keepsEndOnGrowth && hasDocument && laidOutSize != .zero && isAtEnd
        page.frame = frame
        page.setBoundsOrigin(frame.origin)
        placeCanvas()
        placeMark()
        if wasAtEnd, !isAtEnd {
            isScrollingItself = true
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped(frame.maxY - visibleHeight)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            isScrollingItself = false
            setNeedsDraw()
        }
    }

    /// 把尺寸给核心、画一帧。同一个尺寸不重复给。
    private func relayout(force: Bool = false) {
        if force { laidOutSize = .zero }
        if styleIsStale {
            styleIsStale = false
            giveStyleToCore()
            laidOutSize = .zero
        }
        guard hasPageToDraw else { return }
        let scale = Double(window?.backingScaleFactor ?? 2)
        guard bounds.size != laidOutSize || scale != laidOutScale else { return }
        laidOutSize = bounds.size
        laidOutScale = scale
        if artColumnWidth != 0, artColumnWidth != columnWidth {
            artColumnWidth = 0
            artPixels = [:]
            mdcore_forget_images(ctx)
        }
        let size = bounds.size
        let offset = scrollY
        let viewHeight = visibleHeight
        let toEnd = pendingEnd
        let reveal = pendingReveal
        pendingEnd = false
        pendingReveal = nil
        drawNow { [ctx] in
            mdcore_resize(ctx, size.width, size.height, scale)
            // 滚到命中那一条：排它所在的那几块，滚到视口中间。
            if let reveal, let target = Self.revealTarget(ctx, range: reveal, viewHeight: viewHeight) { return target }
            // 停到末尾：先把最后几屏排准（没排过的部分高度是估的），底才是真的底。
            if toEnd { mdcore_layout_end(ctx) }
            var top = 0.0, height = 0.0
            _ = mdcore_page_area(ctx, &top, &height)
            return Self.clamped(toEnd ? top + height : offset, top: top, height: height, viewHeight: viewHeight)
        }
        placeMark()
        refreshSideways(force: true)
    }

    /// 在主线程上马上画一帧（第一帧、新尺寸：要和窗口一起出现）。`before` 给要画的位置，滚动视图跟着去。
    private func drawNow(before: (() -> Double?)? = nil) {
        guard hasPageToDraw else { return }
        mdcore_note_scroll(ctx, scrollY)
        let drawn = renderLoop.frameNow(at: scrollY, before: before)
        mainThreadFrames += 1
        if firstFrameTime == nil { firstFrameTime = CACurrentMediaTime() }
        updatePageArea()
        if abs(drawn - scrollY) > 0.01 {
            isScrollingItself = true
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped(drawn)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            isScrollingItself = false
            if abs(drawn - scrollY) > 0.5 { setNeedsDraw() }
        }
    }

    override func updateLayer() {}

    override func layout() {
        relayout()
        super.layout()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeCanvas()
        relayout()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        relayout()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(followDisplay),
                                                   name: NSWindow.didChangeScreenNotification, object: window)
            followDisplay()
            relayout()
        } else {
            renderLoop.releaseDrawables()
        }
    }

    @objc private func followDisplay() {
        guard let number = window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return }
        renderLoop.setDisplay(CGDirectDisplayID(number.uint32Value))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        styleIsStale = true
        // 行内图的颜色随外观：丢掉旧像素，核心重要一遍。
        artPixels = [:]
        mdcore_forget_images(ctx)
        needsLayout = true
    }

    // MARK: 横着滚

    /// 问核心视口上下各一屏里有哪些块能横着滚，摆好它们的滚动条。滚动时视口离开问过的那一段才再问（`force` 照问）。
    private func refreshSideways(force: Bool = false) {
        guard hasDocument, laidOutSize != .zero else {
            sideways = []
            sidewaysWindow = nil
            placeSidewaysBars()
            return
        }
        let viewHeight = visibleHeight
        if !force, let window = sidewaysWindow, window.contains(scrollY), window.contains(scrollY + viewHeight) { return }
        let top = scrollY - viewHeight, bottom = scrollY + viewHeight * 2
        var buffer = [mdcore_scrolling_code](repeating: mdcore_scrolling_code(), count: 16)
        var count = mdcore_scrolling_codes(ctx, top, bottom, &buffer, buffer.count)
        if count > buffer.count {
            buffer = [mdcore_scrolling_code](repeating: mdcore_scrolling_code(), count: count)
            count = mdcore_scrolling_codes(ctx, top, bottom, &buffer, buffer.count)
        }
        sideways = Array(buffer.prefix(max(0, min(count, buffer.count))))
        sidewaysWindow = top...bottom
        placeSidewaysBars()
    }

    /// 滚动条横着占的那一段：代码块是它的卡片；表格核心给的是整个视图宽，取一栏（表格只在这一栏里横着滚）。
    private func sidewaysSpan(_ block: mdcore_scrolling_code) -> (x: CGFloat, width: CGFloat) {
        if block.width >= Double(bounds.width) - 1 {
            let width = columnWidth
            return ((bounds.width - width) / 2, width)
        }
        return (CGFloat(block.x), CGFloat(block.width))
    }

    private func placeSidewaysBars() {
        var kept: Set<Int> = []
        for block in sideways where block.most_x > 0.5 {
            let id = block.id
            kept.insert(id)
            let bar = sidewaysBars[id] ?? {
                let bar = TranscriptSidewaysBar()
                bar.onDrag = { [weak self] fraction in self?.scrollSideways(id: id, toFraction: fraction) }
                page.addSubview(bar, positioned: .below, relativeTo: canvas)
                sidewaysBars[id] = bar
                return bar
            }()
            let span = sidewaysSpan(block)
            // 表格下面核心留了 20 点给滚动条；代码块贴着卡片底边里面。
            let isTable = block.width >= Double(bounds.width) - 1
            let barY = isTable ? CGFloat(block.y + block.height) - 16 : CGFloat(block.y + block.height) - 14
            let frame = NSRect(x: span.x, y: barY, width: span.width, height: 12)
            if bar.frame != frame { bar.frame = frame }
            bar.update(offset: CGFloat(block.scroll_x), most: CGFloat(block.most_x), visible: span.width)
        }
        for (id, bar) in sidewaysBars where !kept.contains(id) {
            bar.removeFromSuperview()
            sidewaysBars[id] = nil
        }
        // 滚动条要盖在画布上面才看得见、拖得到。
        for bar in sidewaysBars.values where bar.superview === page { page.addSubview(bar, positioned: .above, relativeTo: canvas) }
    }

    /// 滚轮、触控板横着滚：指针在能横着滚的块上、方向以横为主就横着滚那一块（Shift + 鼠标滚轮系统已经给成横的）。
    /// 触控板的一次手势开始时定下方向，之后连惯性都照它走：竖着滚过表格不会被它截走。处理了返回 true。
    fileprivate func scrollSideways(_ event: NSEvent, at point: NSPoint) -> Bool {
        if event.phase == .mayBegin { return false }
        let isGesture = event.phase != [] || event.momentumPhase != []
        if !isGesture || event.phase == .began {
            let dx = abs(event.scrollingDeltaX), dy = abs(event.scrollingDeltaY)
            sidewaysGesture = dx > dy ? sidewaysBlock(at: point)?.id : nil
        }
        guard let id = sidewaysGesture, let block = sideways.first(where: { $0.id == id }) else { return false }
        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * 10
        scrollSideways(id: id, to: CGFloat(block.scroll_x) - step)
        if !isGesture { sidewaysGesture = nil }
        return true
    }

    /// 页面上这一点落在哪个能横着滚的块里。
    private func sidewaysBlock(at point: NSPoint) -> mdcore_scrolling_code? {
        sideways.first { block in
            block.most_x > 0.5 && point.y >= block.y && point.y < block.y + block.height
                && point.x >= block.x && point.x < block.x + block.width
        }
    }

    /// 把一块横着滚到 `to`（行首在原位左边多少点，0…最远）。
    private func scrollSideways(id: Int, to: CGFloat) {
        guard let index = sideways.firstIndex(where: { $0.id == id }) else { return }
        let target = min(max(to, 0), CGFloat(sideways[index].most_x))
        guard abs(target - CGFloat(sideways[index].scroll_x)) > 0.01 else { return }
        guard mdcore_code_scroll_to(ctx, id, Double(target)) else { return }
        sideways[index].scroll_x = Double(target)
        let block = sideways[index]
        sidewaysBars[id]?.update(offset: target, most: CGFloat(block.most_x), visible: sidewaysSpan(block).width)
        setNeedsDraw()
    }

    private func scrollSideways(id: Int, toFraction fraction: CGFloat) {
        guard let block = sideways.first(where: { $0.id == id }) else { return }
        scrollSideways(id: id, to: fraction * CGFloat(block.most_x))
    }

    /// 测试用：视口附近能横着滚的块（编号、滚到哪、最远）。
    var sidewaysForTesting: [(id: Int, offset: Double, most: Double, frame: NSRect)] {
        sideways.map { ($0.id, $0.scroll_x, $0.most_x, NSRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)) }
    }

    /// 测试用：一次滚轮事件落在页面上这一点。
    func scrollWheelForTesting(_ event: NSEvent, at point: NSPoint) -> Bool { scrollSideways(event, at: point) }

    // MARK: 行内图

    /// 一栏的宽（同 `giveStyleToCore`：最宽 780、两边至少留 28）。
    private var columnWidth: CGFloat { max(min(780, bounds.width - 56), 1) }

    /// 答核心要的图片：尺寸一次答完（这些块一起重排），像素当场画（几毫秒）。不认识的地址答「没有图」。
    private func answerImageRequests() {
        guard hasDocument else { return }
        var length = 0, pixelWidth = 0, pixelHeight = 0
        var sizes: [(address: String, size: CGSize)] = []
        let maxWidth = columnWidth
        while let bytes = mdcore_image_wanted(ctx, &length, &pixelWidth, &pixelHeight) {
            let address = String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
            let art = artLookup?(address)
            guard pixelWidth > 0, pixelHeight > 0 else {
                sizes.append((address, art.map { AgentTranscriptArtDrawing.size(of: $0, maxWidth: maxWidth) } ?? .zero))
                continue
            }
            guard let art else { continue }
            let size = AgentTranscriptArtDrawing.size(of: art, maxWidth: maxWidth)
            guard let drawn = AgentTranscriptArtDrawing.pixels(of: art, size: size, pixelWidth: pixelWidth,
                                                               pixelHeight: pixelHeight, appearance: effectiveAppearance,
                                                               hovered: address == hoveredArt)
            else { continue }
            artPixels[address] = (pixelWidth, pixelHeight)
            drawn.bytes.withUnsafeBytes { pixels in
                mdcore_set_image_pixels(ctx, bytes, length, pixels.baseAddress, pixelWidth, pixelHeight, drawn.bytesPerRow)
            }
        }
        artColumnWidth = maxWidth
        if !sizes.isEmpty {
            let names = sizes.map { strdup($0.address) }
            defer { names.forEach { free($0) } }
            let answers = zip(sizes, names).map { entry, name in
                mdcore_image_size(address: name, length: entry.address.utf8.count, width: entry.size.width,
                                  height: entry.size.height, pixels_wide: 0)
            }
            mdcore_set_image_sizes(ctx, answers, answers.count)
            updatePageArea()
        }
        setNeedsDraw()
    }

    /// 点下去的地方是一行宿主画的行内图的话给出它。
    fileprivate func art(at point: NSPoint) -> AgentTranscriptArt? { artHit(at: point)?.art }

    private func artHit(at point: NSPoint) -> (address: String, art: AgentTranscriptArt)? {
        guard hasDocument else { return nil }
        var image = mdcore_image()
        guard mdcore_image_at(ctx, point.x, point.y, &image), let address = image.address else { return nil }
        let text = String(decoding: UnsafeRawBufferPointer(start: address, count: image.address_length), as: UTF8.self)
        return artLookup?(text).map { (text, $0) }
    }

    /// 指针移到了这一行可展开的行内图上（nil = 移开了）：旧的那张换回不带箭头的，新的换成露出箭头的。
    fileprivate func hoverArt(_ address: String?) {
        guard address != hoveredArt else { return }
        let old = hoveredArt
        hoveredArt = address
        if let old { repaintArt(old) }
        if let address { repaintArt(address) }
    }

    /// 按核心上次要的像素尺寸重画一张行内图换上去（悬停露出、收起箭头）；核心还没要过像素的不动，要的时候照悬停画。
    private func repaintArt(_ address: String) {
        guard let art = artLookup?(address), let pixels = artPixels[address], artColumnWidth > 0 else { return }
        let size = AgentTranscriptArtDrawing.size(of: art, maxWidth: artColumnWidth)
        guard let drawn = AgentTranscriptArtDrawing.pixels(of: art, size: size, pixelWidth: pixels.width,
                                                           pixelHeight: pixels.height, appearance: effectiveAppearance,
                                                           hovered: address == hoveredArt) else { return }
        var name = address
        name.makeContiguousUTF8()
        name.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { chars in
                drawn.bytes.withUnsafeBytes { buffer in
                    mdcore_set_image_frame(ctx, chars.baseAddress, chars.count, buffer.baseAddress, pixels.width,
                                           pixels.height, drawn.bytesPerRow)
                }
            }
        }
        setNeedsDraw()
    }

    /// 测试用：指针下面那一行露出了箭头的行内图（地址）。
    var hoveredArtForTesting: String? { hoveredArt }

    // MARK: 代码块的拷贝按钮

    /// 指针在代码块上：卡片右上角露出「拷贝」；离开代码块就收起来。核心正忙（-1）时照旧。
    fileprivate func hoverCode(at point: NSPoint?) {
        guard let point, hasDocument else {
            codeCopy.hide()
            return
        }
        var block = mdcore_code_block()
        switch mdcore_code_block_at(ctx, point.x, point.y, &block) {
        case 1:
            let size = codeCopy.fittingSize
            codeCopy.show(id: block.id, frame: NSRect(x: block.x + block.width - size.width - 8, y: block.y + 6,
                                                      width: size.width, height: size.height))
        case 0:
            if !codeCopy.frame.contains(point) { codeCopy.hide() }
        default:
            break
        }
    }

    private func copyCode(_ id: Int) {
        var length = 0
        guard let bytes = mdcore_code_text(ctx, id, &length) else { return }
        let text = String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
        pasteboard.clearContents()
        pasteboard.setString(text.trimmingCharacters(in: .newlines), forType: .string)
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: String(localized: "已拷贝代码"), .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// 测试用：代码块的拷贝按钮露着没有、在哪；按一下。
    var codeCopyFrameForTesting: NSRect? { codeCopy.isHidden ? nil : codeCopy.frame }
    func pressCodeCopyForTesting() { codeCopy.press() }
    func hoverForTesting(at point: NSPoint?) {
        if let point { updatePointerShape(at: point) } else { pointerLeft() }
    }

    // MARK: 样式

    /// 和现在的记录同一组数（`MarkdownStyle.transcript`、`AgentTranscriptStyle`）：正文 14、行高 21（1.5 倍），
    /// 一栏最宽 780、两边至少留 28。核心画字不做字体平滑，是有意的（用户嫌平滑太粗）。
    private func giveStyleToCore() {
        let size = MarkdownStyle.transcriptBodySize
        let body = NSFont.systemFont(ofSize: size)
        let bold = NSFont.systemFont(ofSize: size, weight: .semibold)
        let heading = NSFont.systemFont(ofSize: size, weight: .semibold)
        let code = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        fonts = [body, bold, heading, code]
        let appearance = effectiveAppearance
        func resolved(_ color: NSColor) -> mdcore_color {
            var result = mdcore_color(r: 0, g: 0, b: 0, a: 255)
            appearance.performAsCurrentDrawingAppearance {
                guard let rgb = color.usingColorSpace(.sRGB) else { return }
                func byte(_ value: CGFloat) -> UInt8 { UInt8((min(max(value, 0), 1) * 255).rounded()) }
                result = mdcore_color(r: byte(rgb.redComponent), g: byte(rgb.greenComponent), b: byte(rgb.blueComponent),
                                      a: byte(rgb.alphaComponent))
            }
            return result
        }
        var style = mdcore_style()
        style.body_size = Double(size)
        style.line_height = 1.5
        style.column_width = 780
        style.page_padding = 28
        style.text = resolved(.labelColor)
        style.secondary = resolved(.secondaryLabelColor)
        style.link = resolved(.linkColor)
        style.code_background = resolved(.quaternarySystemFill)
        style.code_border = resolved(NSColor(UD.border))
        style.code_block = resolved(.quinarySystemFill)
        style.rule = resolved(.separatorColor)
        style.quote_bar = resolved(.tertiaryLabelColor)
        style.selection = resolved(.selectedTextBackgroundColor)
        style.selection_edge = resolved(.controlAccentColor)
        style.find = resolved(.findHighlightColor)
        style.find_active = resolved(.findHighlightColor)
        style.token = style.selection
        style.token_hover = style.selection
        // 你说的话的气泡（核心补丁 #2）：垫这一栏的底色（不透明，描边才画满一圈），同现在的记录只描边、不铺灰底。
        style.bubble = resolved(NSColor(UD.card))
        style.glyph_weight = glyphWeight
        style.body_font = UnsafeRawPointer(Unmanaged.passUnretained(body).toOpaque())
        style.bold_font = UnsafeRawPointer(Unmanaged.passUnretained(bold).toOpaque())
        style.heading_font = UnsafeRawPointer(Unmanaged.passUnretained(heading).toOpaque())
        style.code_font = UnsafeRawPointer(Unmanaged.passUnretained(code).toOpaque())
        withExtendedLifetime(fonts) { mdcore_set_style(ctx, &style) }
    }

    // MARK: 鼠标、选字、拷贝

    fileprivate func link(at point: NSPoint) -> String? {
        var length = 0
        guard hasDocument, let target = mdcore_link_at(ctx, point.x, point.y, &length) else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: target, count: length), as: UTF8.self)
    }

    /// 页面上的一次按下 / 拖动（`mdcore_mouse` 的 phase：0 按下、1 拖动、2 双击、3 三击）。坐标是核心的文档坐标。
    fileprivate func pointer(at point: NSPoint, phase: Int32) {
        if phase != 1 { window?.makeFirstResponder(self) }
        mdcore_mouse(ctx, point.x, point.y, phase)
        setNeedsDraw()
    }

    fileprivate func updatePointerShape(at point: NSPoint) {
        guard hasDocument else { return }
        hoverCode(at: point)
        let hit = artHit(at: point)
        hoverArt(hit?.art.isExpandable == true && hit?.art.kind == .line ? hit?.address : nil)
        if hit?.art.isExpandable == true {
            NSCursor.pointingHand.set()
            return
        }
        switch mdcore_pointer_shape(ctx, point.x, point.y, nil, nil) {
        case MDCORE_POINTER_LINK: NSCursor.pointingHand.set()
        case MDCORE_POINTER_TEXT: NSCursor.iBeam.set()
        case MDCORE_POINTER_BUSY: break
        default: NSCursor.arrow.set()
        }
    }

    /// 指针离开了页面：收起悬停露出的箭头和拷贝按钮。
    fileprivate func pointerLeft() {
        hoverArt(nil)
        hoverCode(at: nil)
    }

    // MARK: 读屏

    /// 页面上读屏的元素，按文档的顺序；文档没变就用上一次的。
    fileprivate func transcriptAccessibilityElements() -> [TranscriptAccessibilityElement] {
        if let cache = accessibilityCache, cache.generation == documentGeneration { return cache.elements }
        let entries = hasDocument ? accessibilityEntries?() ?? [] : []
        var next: [String: TranscriptAccessibilityElement] = [:]
        let elements = entries.map { entry in
            let element = accessibilityElementsByID[entry.id] ?? TranscriptAccessibilityElement(owner: self)
            element.entry = entry
            element.setAccessibilityParent(page)
            next[entry.id] = element
            return element
        }
        accessibilityElementsByID = next
        accessibilityCache = (documentGeneration, elements)
        return elements
    }

    /// 源码里这一段在屏幕上的位置（读屏画框、找元素用）。还没排到的块核心这时排出来，页面可能因此变高。
    fileprivate func accessibilityScreenFrame(of range: Range<Int>) -> NSRect {
        guard hasDocument, let window else { return .zero }
        var top = 0.0, bottom = 0.0
        guard mdcore_range_place(ctx, range.lowerBound, range.upperBound, &top, &bottom) else { return .zero }
        updatePageArea()
        let width = columnWidth
        let rect = NSRect(x: (bounds.width - width) / 2, y: top, width: width, height: max(bottom - top, 1))
        return window.convertToScreen(page.convert(rect, to: nil))
    }

    /// 测试用：页面给读屏的子元素。
    var accessibilityChildrenForTesting: [Any] { page.accessibilityChildren() ?? [] }

    /// 选中的字（照页面上显示的样子，不是 Markdown 源码）。
    var selectedText: String? {
        guard hasDocument, mdcore_has_selection(ctx) else { return nil }
        var length = 0
        guard let text = mdcore_selection_text(ctx, &length) else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: text, count: length), as: UTF8.self)
    }

    @objc func copy(_ sender: Any?) {
        guard let text = selectedText else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    override func selectAll(_ sender: Any?) {
        guard hasDocument else { return }
        mdcore_select_all(ctx)
        setNeedsDraw()
    }

    /// 右键：选中了字就是拷贝选中的字，没选中就是「拷贝文字」拷这一行（同现在的记录）。
    fileprivate func contextMenu(at point: NSPoint) -> NSMenu? {
        guard hasDocument else { return nil }
        let menu = NSMenu()
        if selectedText != nil {
            menu.addItem(withTitle: String(localized: "拷贝"), action: #selector(copy(_:)), keyEquivalent: "").target = self
            return menu
        }
        // 点在哪一行：把光标放到离这一点最近的字上，读它在源码里的位置，再拿走光标。
        guard mdcore_caret_set(ctx, point.x, point.y) else { return nil }
        let offset = mdcore_caret_offset(ctx)
        mdcore_caret_clear(ctx)
        guard offset >= 0, let text = rowText?(offset), !text.isEmpty else { return nil }
        let item = NSMenuItem(title: String(localized: "拷贝文字"), action: #selector(copyRowText(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = text
        menu.addItem(item)
        return menu
    }

    /// 测试用：命中那一条垫的底在页面上的位置；没垫为 nil。
    var markFrameForTesting: NSRect? { mark.isHidden ? nil : mark.frame }

    /// 测试用：这一点的右键菜单（坐标是页面坐标）。
    func contextMenuForTesting(at point: NSPoint) -> NSMenu? { contextMenu(at: point) }

    @objc private func copyRowText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    fileprivate func autoscroll(for event: NSEvent) {
        page.autoscroll(with: event)
    }
}

extension AgentTranscriptMetalView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:)) { return selectedText != nil }
        if menuItem.action == #selector(selectAll(_:)) { return hasDocument }
        return true
    }
}

/// 记下用户自己滚过：滚轮事件（鼠标滚轮没有 phase，系统不发 `willStartLiveScroll`，只靠那个通知的话鼠标翻到顶不往前读）。
private final class TranscriptScrollView: NSScrollView {
    var onUserScroll: (() -> Void)?
    /// 先问宿主要不要横着滚指针下的块（宽表格、长代码行）；横着滚了就不交给竖着的滚动。
    var sidewaysScroll: ((NSEvent) -> Bool)?

    override func scrollWheel(with event: NSEvent) {
        if sidewaysScroll?(event) == true { return }
        onUserScroll?()
        super.scrollWheel(with: event)
    }
}

/// 能横着滚的块下面那条滚动条：细的圆角滑块（悬停、拖动时加粗加深），按住拖动横着滚。轨道不画，同系统的浮层滚动条。
private final class TranscriptSidewaysBar: NSView {
    var onDrag: ((CGFloat) -> Void)?
    private var offset: CGFloat = 0
    private var most: CGFloat = 0
    private var visible: CGFloat = 1
    private var dragStart: (x: CGFloat, offset: CGFloat)?
    private var isHovered = false

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(offset: CGFloat, most: CGFloat, visible: CGFloat) {
        guard offset != self.offset || most != self.most || visible != self.visible else { return }
        self.offset = offset
        self.most = most
        self.visible = max(visible, 1)
        needsDisplay = true
    }

    /// 滑块：宽 = 看得见的占全部的比例，位置按滚到哪。
    private var thumb: NSRect {
        let total = visible + most
        let width = max(bounds.width * visible / total, 24)
        let x = most > 0 ? (bounds.width - width) * offset / most : 0
        let height: CGFloat = isHovered || dragStart != nil ? 7 : 5
        return NSRect(x: x, y: (bounds.height - height) / 2, width: width, height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = thumb
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.labelColor.withAlphaComponent(isHovered || dragStart != nil ? 0.38 : 0.22).setFill()
        }
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        let rect = thumb
        if !rect.insetBy(dx: 0, dy: -6).contains(NSPoint(x: x, y: rect.midY)) {
            // 点在滑块外：滑块中心跳到这里。
            let room = bounds.width - rect.width
            if room > 0 { onDrag?(min(max((x - rect.width / 2) / room, 0), 1)) }
        }
        dragStart = (x, offset)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let room = bounds.width - thumb.width
        guard room > 0, most > 0 else { return }
        onDrag?(min(max((start.offset / most) + (x - start.x) / room, 0), 1))
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
        needsDisplay = true
    }
}

/// 代码块右上角的「拷贝」（同 `ChatCodeBlock` 顶栏的按钮）：灰字带图标，按了一下变成绿的「已拷贝」，1.2 秒后复原。
/// 盖在画布上面，跟着页面滚。
private final class TranscriptCodeCopyButton: NSView {
    var onCopy: ((Int) -> Void)?
    private var id = 0
    private var copied = false
    private var resetTask: Task<Void, Never>?
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        layer?.cornerRadius = 6
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 10.5)
        addSubview(icon)
        addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 22),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(id: Int, frame: NSRect) {
        if id != self.id { copied = false; refresh() }
        self.id = id
        if self.frame != frame { self.frame = frame }
        isHidden = false
    }

    func hide() { isHidden = true }

    func press() {
        onCopy?(id)
        copied = true
        refresh()
        resetTask?.cancel()
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, let self else { return }
            copied = false
            refresh()
        }
    }

    private func refresh() {
        let color = copied ? NSColor(UD.success) : NSColor(UD.text3)
        label.stringValue = copied ? String(localized: "已拷贝") : String(localized: "拷贝")
        label.textColor = color
        let configuration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        icon.image = NSImage(systemSymbolName: copied ? "checkmark" : "doc.on.doc", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        setAccessibilityLabel(copied ? String(localized: "已拷贝代码") : String(localized: "拷贝代码"))
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor(UD.card).cgColor
            layer?.borderColor = NSColor(UD.border).cgColor
        }
        layer?.borderWidth = 1
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { press() }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }
}

/// 搜索命中那一条垫的底：强调色淡底、左边一道 3 点的强调色线，圆角同卡片（`AgentTranscriptHighlight`）。在画布下面，不接鼠标。
private final class TranscriptRowMark: NSView {
    private let bar = CALayer()

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        layer?.cornerRadius = AgentTranscriptStyle.platform.cardRadius
        layer?.cornerCurve = .continuous
        bar.cornerRadius = 1.5
        layer?.addSublayer(bar)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor(UD.accentSoft).cgColor
            bar.backgroundColor = NSColor(UD.accent).cgColor
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bar.frame = CGRect(x: 0, y: 0, width: 3, height: bounds.height)
        CATransaction.commit()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 画布：一块 `CAMetalLayer`，核心往里画。不接鼠标（下面的页面接）。
private final class TranscriptPageCanvas: NSView {
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    var metalLayer: TranscriptMetalLayer {
        // swiftlint:disable:next force_cast
        layer as! TranscriptMetalLayer
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeBackingLayer() -> CALayer {
        let layer = TranscriptMetalLayer()
        if TranscriptMetalLayer.readableForTests {
            layer.framebufferOnly = false
            layer.keepsLastDrawable = true
        }
        // 三个：屏上一个、合成器手里一个、正在画的一个（上游实测两个时滚动每帧都要等）。
        layer.maximumDrawableCount = 3
        layer.isOpaque = false
        return layer
    }

    override func updateLayer() {}
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 滚动视图的文档视图：和页面一样高的一块空白，给滚动条一个高度、接页面上的鼠标。坐标就是核心的文档坐标。
private final class TranscriptPageArea: NSView {
    weak var owner: AgentTranscriptMetalView?
    private var downPoint: NSPoint?
    private var downLink: String?
    private var downArt: AgentTranscriptArt?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // 读屏：页面是一组，组里是记录的各项（Metal 画的字读屏看不见，由宿主照文档给出）。
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func menu(for event: NSEvent) -> NSMenu? {
        owner?.contextMenu(at: convert(event.locationInWindow, from: nil))
    }

    override func accessibilityChildren() -> [Any]? {
        // 名字别叫 accessibilityRows：那是 NSView 自己的（表格的行），会叫到它那个去。
        let entries: [Any] = owner?.transcriptAccessibilityElements() ?? []
        return entries + (super.accessibilityChildren() ?? [])
    }

    override func mouseMoved(with event: NSEvent) {
        owner?.updatePointerShape(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        owner?.updatePointerShape(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        owner?.pointerLeft()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        downPoint = point
        downLink = owner?.link(at: point)
        downArt = downLink == nil ? owner?.art(at: point).flatMap { $0.isExpandable ? $0 : nil } : nil
        owner?.pointer(at: point, phase: event.clickCount >= 2 ? Int32(min(event.clickCount, 3)) : 0)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let down = downPoint, abs(point.x - down.x) + abs(point.y - down.y) >= 3 {
            downLink = nil
            downArt = nil
        }
        owner?.autoscroll(for: event)
        owner?.pointer(at: convert(event.locationInWindow, from: nil), phase: 1)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        defer {
            downPoint = nil
            downLink = nil
            downArt = nil
        }
        guard let down = downPoint, abs(point.x - down.x) + abs(point.y - down.y) < 3, event.clickCount == 1 else { return }
        if let link = downLink {
            owner?.onLink?(link)
        } else if let art = downArt {
            owner?.onArt?(art)
        }
    }
}

/// 读屏的一项（`AgentTranscriptDocument.AccessibilityEntry`）：一段字、一个按钮、一个展开三角。位置按它在源码里那一段现算。
nonisolated private final class TranscriptAccessibilityElement: NSAccessibilityElement {
    // 读屏只在主线程上问（AppKit 的辅助功能接口），元素也只在主线程上建、改。
    nonisolated(unsafe) private weak var owner: AgentTranscriptMetalView?

    nonisolated(unsafe) var entry: AgentTranscriptDocument.AccessibilityEntry? {
        didSet {
            guard let entry, entry != oldValue else { return }
            switch entry.role {
            case .text, .note:
                setAccessibilityRole(.staticText)
                setAccessibilityLabel(entry.label.isEmpty ? nil : entry.label)
                setAccessibilityValue(entry.text)
            case .button:
                setAccessibilityRole(.button)
                setAccessibilityLabel(entry.text)
                setAccessibilityValue(nil)
            case .disclosure(let isOpen):
                setAccessibilityRole(.disclosureTriangle)
                setAccessibilityLabel(entry.text)
                setAccessibilityValue(NSNumber(value: isOpen ? 1 : 0))
                setAccessibilityExpanded(isOpen)
            }
        }
    }

    init(owner: AgentTranscriptMetalView) {
        self.owner = owner
        super.init()
    }

    override func accessibilityFrame() -> NSRect {
        guard let range = entry?.range, let owner else { return .zero }
        return MainActor.assumeIsolated { owner.accessibilityScreenFrame(of: range) }
    }

    override func accessibilityPerformPress() -> Bool {
        guard let key = entry?.key, let owner else { return false }
        MainActor.assumeIsolated { owner.onKey?(key) }
        return true
    }
}

/// 画布的层。测试要读回画出来的像素时打开 `keepsLastDrawable`（再把 `framebufferOnly` 关掉），记下核心最后取的那个画面。
nonisolated final class TranscriptMetalLayer: CAMetalLayer {
    /// 之后新建的画布一开始就可读回（测试经 SwiftUI 挂视图、拿不到建好之前的层时用）。
    nonisolated(unsafe) static var readableForTests = false
    nonisolated(unsafe) var keepsLastDrawable = false
    nonisolated(unsafe) private(set) var lastDrawable: (any CAMetalDrawable)?

    override func nextDrawable() -> (any CAMetalDrawable)? {
        let drawable = super.nextDrawable()
        if keepsLastDrawable, let drawable { lastDrawable = drawable }
        return drawable
    }
}
