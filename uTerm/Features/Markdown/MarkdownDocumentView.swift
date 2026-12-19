import AppKit
import MarkdownCore
import QuartzCore
import SwiftUI
import UDesignKit

/// Mac 的 Metal 文档宿主视图（markdown-core）：会话记录（`AgentTranscriptMetalView` 在它上面加行内图、读屏分项）
/// 和文件预览（SwiftUI 那一层 `MarkdownDocument`）都用它。iOS 的同名视图在 `uTermMobile/Screens/Markdown/MarkdownDocumentView+iOS.swift`，
/// 接口相同。
///
/// `NSScrollView` 里一块和页面一样高的空视图（`DocumentPageArea`）接鼠标、给滚动条一个高度，上面盖一块和视口一样大的
/// `CAMetalLayer`（`DocumentCanvas`）跟着滚动挪，核心往里画当前那一屏。做法照上游 markdown-preview 的
/// `NativeRendererView`（MIT），抄了排版、画帧、滚动、选字、⌘C、点链接、图片这几样，没有编辑（光标、输入法）、图表。
///
/// 宿主管：滚动、画帧、选中与拷贝、链接（悬停手形、点了交给 `onLink`）、代码块的「拷贝」按钮、表格与代码块横着滚、
/// 外观切换、滚到某处 / 末尾 / 某个标题、文档里的图（`imageSource`）。用处各自的东西从外面接进来：行内图（`inlineArt`）、
/// 读屏的分项（`accessibilityEntries`）、右键「拷贝文字」（`rowText`）、命中那一段垫的底（`markedRange`）、跟着末尾
/// （`keepsEndOnGrowth`）、滚到顶上附近 / 用户自己滚了（`onNearTop` / `onUserScroll`）。
///
/// 嵌入槽（`slotSource`，见 `MarkdownDocumentSlots`）：文档里一段 `![](uterm-slot:<编号>)` 的位置上摆一个 SwiftUI 视图，
/// 放在页面里、画布上面，跟着原生滚动；视口上下各一屏外的拆掉。点击、悬停、键盘照 SwiftUI 的来；拖选经过它时跳过。
/// 另有几个通用口子：可点的框（`rowBoxes`：悬停露小图标、框里单击交 `onBoxClick`）、右键菜单追加项（`menuItems`）。
///
/// `setMarkdown` / `replace` 是增量的（核心只重排变了的块，选区、读者的位置都留着），可以高频地喂（聊天的流式）。
/// 按内容定高、不自己滚动（`fitsContent`：嵌在别的视图里的一段字，滚轮交给外面）。
@MainActor
class MarkdownDocumentView: NSView {
    /// 核心的渲染器。`deinit` 里要读，所以是 unsafe。
    nonisolated(unsafe) private var ctx: UnsafeMutableRawPointer?
    nonisolated(unsafe) private var renderLoop: MarkdownDocumentRenderLoop!
    nonisolated(unsafe) private var images: MarkdownDocumentImages!
    private var core: MarkdownCoreHandle { MarkdownCoreHandle(ctx: ctx, endTrim: endTrim) }
    /// 页面在最后一块的顶上收尾（聊天：最后一块是垫底的那一点，`AgentTranscriptDocument` 的 `.spacer`）：它占的那一行和
    /// 核心在页面最后留的空（一个 `style.pagePadding` 高）都不要，最后一条下面紧挨着输入区。默认不裁。
    var trimsLastBlock = false {
        didSet { if !trimsLastBlock { endTrim = 0 } }
    }
    /// 页面的高按少这么多算（`trimsLastBlock` 时排版变了量一次：页面底到最后一块的顶）。
    private var endTrim: Double = 0

    /// 量一次要裁多少（主线程上、排版变了之后；核心正在画帧时问不到，留着上一次的）。
    private func measureEndTrim() {
        guard trimsLastBlock, hasDocument else { return }
        let length = sourceText.utf8.count
        guard length > 0, let last = MarkdownCoreHandle(ctx: ctx).place(of: length - 1 ..< length) else { return }
        let raw = MarkdownCoreHandle(ctx: ctx).pageArea
        endTrim = max(raw.top + raw.height - last.top, 0)
    }
    private let scrollView = DocumentScrollView()
    fileprivate let page = DocumentPageArea()
    private let canvas = DocumentCanvas()
    private(set) var hasDocument = false
    private var laidOutSize = NSSize.zero
    private var laidOutScale = 0.0
    /// 下一次排版完停到末尾 / 顶上。
    private var pendingEnd = false
    private var pendingTop = false
    private var styleIsStale = false
    /// 用户自己滚过（滚轮、拖滚动条）：之后滚到顶上附近才往前读。打开时程序滚到底不算。
    private var userScrolled = false
    /// 字体要活到核心拿走为止（核心自己留一份引用）；留着也方便下一次给样式。
    private var fonts: [NSFont] = []

    /// 正文现在多大。
    var bodySize: CGFloat { style.bodySize(in: effectiveAppearance) }

    /// 画成什么样（字号、栏宽、颜色、代码配色）。改了下一次排版时交给核心。
    var style: MarkdownDocumentStyle {
        didSet {
            styleIsStale = true
            needsLayout = true
        }
    }

    /// 字画得重多少（`style.glyphWeight`）。
    var glyphWeight: Double {
        get { style.glyphWeight }
        set { if newValue != style.glyphWeight { style.glyphWeight = newValue } }
    }

    /// 点了链接（文档里原样的目标）。
    var onLink: ((String) -> Void)?
    /// 读屏按下了一项（它的键）。
    var onKey: ((String) -> Void)?
    /// 读屏的各项，文档变了才重新要；nil = 整篇的字挂成一个元素。
    var accessibilityEntries: (() -> [MarkdownAccessibilityEntry])?
    /// 文档每变一次加一：读屏的元素表按它作废。
    private var documentGeneration = 0
    private var accessibilityCache: (generation: Int, elements: [DocumentAccessibilityElement])?
    /// 编号 → 元素：文档变了同一项还是同一个元素，读屏的焦点不丢。
    private var accessibilityElementsByID: [String: DocumentAccessibilityElement] = [:]
    /// 源码里的一个字节落在哪一行，给那一行的字（右键「拷贝文字」）。nil = 没选中字时右键没有菜单。
    var rowText: ((Int) -> String?)?
    /// 宿主自己画的图（会话记录的行内图）。
    weak var inlineArt: (any MarkdownDocumentInlineArt)? {
        didSet { images.inlineArt = inlineArt }
    }
    /// 文档里的图（`![](…)`）从哪来；nil = 不读图，核心画小方框。
    final var imageSource: MarkdownImageSource? {
        get { images.source }
        set { images.source = newValue }
    }
    /// 指针下面那一张可展开的行内图的地址（露出箭头）。
    private var hoveredArt: String?
    /// 指针下面的代码块的「拷贝」按钮（核心不画）。
    private let codeCopy = DocumentCodeCopyButton()
    /// 嵌入槽（文档里摆的 SwiftUI 视图）。
    private let slots = MarkdownDocumentSlots()
    /// 槽里放什么；nil = 文档里的槽都答 0 高、不摆视图。
    var slotSource: (any MarkdownDocumentSlotSource)? {
        get { slots.source }
        set { slots.source = newValue }
    }
    /// 在 `rowBoxes` 的某个框里单击了（不是链接、不是点得动的行内图、没拖动、按下时没有选区）：给那一段的开头字节。
    var onBoxClick: ((Int) -> Void)?
    /// 视口里看得见的那一段源码（字节）变了（滚动、重排之后；控制台：「待你处理 ↑」看上面还有没有没处理的卡片）。
    var onVisibleRange: ((Range<Int>) -> Void)? {
        didSet {
            // 从不要到要：马上报一次（不等下一次滚动）。
            guard oldValue == nil, onVisibleRange != nil else { return }
            lastVisibleRange = nil
            reportVisibleRange()
        }
    }
    private var lastVisibleRange: Range<Int>?
    /// 上一次问可见范围时的滚动位置。
    private var visibleRangeAsked = CGFloat.infinity
    /// 右键菜单（没选中字时）按点到的地方（源码里的字节）追加的项。
    var menuItems: ((Int) -> [MarkdownMenuItem])?
    /// 可点的框；文档变了才重新要。
    var rowBoxes: (() -> MarkdownRowBoxes?)?
    private let accessoryIcon = DocumentRowAccessoryIcon()
    /// 框的那几段在页面上的上下（按排版版本作废）。
    private var accessoryCache: (generation: Int, revision: Int, boxes: MarkdownRowBoxes?, places: [Int: (Double, Double)])?
    /// 用户滚到了页面顶上附近。
    var onNearTop: (() -> Void)?
    /// 用户自己滚动时报一次停在了哪：到底了没有（程序滚的不报）。
    var onUserScroll: ((Bool) -> Void)?
    /// 搜索命中的那一条在源码里占的字节：画布下面垫一块强调色的淡底、左边一道线，画在一栏外面一点，不挤动排版。nil = 不垫。
    var markedRange: Range<Int>? {
        didSet { if markedRange != oldValue { placeMark() } }
    }
    /// 命中那一条的底的圆角。
    var markCornerRadius: CGFloat {
        get { mark.cornerRadius }
        set { mark.cornerRadius = newValue }
    }
    private let mark = DocumentRowMark()
    /// 下一次排版完滚到这一段（视口中间）。
    private var pendingReveal: Range<Int>?
    /// 滚到了中间的那一段：上面的行要了尺寸、排准了估高的部分，它会被挤开，用户自己滚之前每次排版变了都再放回中间。
    private var centeredRange: Range<Int>?
    /// 下一次排版完滚到第几个标题（顶上）。
    private var pendingHeading: Int?
    /// 最近一次滚轮事件的时刻、是不是正在拖滚动条 / 触控板在滚：这时候的滚动是用户的。
    private var lastWheel: CFTimeInterval = 0
    private var isLiveScrolling = false
    /// 程序自己在滚（停到末尾、滚到命中那一条）：不当成用户滚的。
    private var isScrollingItself = false
    /// 能横着滚的块（比一栏宽的表格、没折行的长代码行）：核心给的位置和滚到哪了，按 `sidewaysWindow` 那一段页面问的。
    private var sideways: [mdcore_scrolling_code] = []
    private var sidewaysWindow: ClosedRange<CGFloat>?
    /// 每个能横着滚的块下面一条滚动条（核心不画），按块的编号。
    private var sidewaysBars: [Int: DocumentSidewaysBar] = [:]
    /// 这一次触控板手势是横着滚哪一块（手势开始时按方向定下，之后连惯性都照它走）；nil = 竖着滚。
    private var sidewaysGesture: Int?

    nonisolated static let defaultGlyphWeight = MarkdownDocumentStyle.defaultGlyphWeight

    /// 页面变高时停在底上的跟着到底（行内图要了尺寸、接上了新消息、排准了估高的部分）。从命中处打开、后面还没读完时关着：
    /// 往后读了一页不把视口拽到底。
    var keepsEndOnGrowth = true
    /// 用户自己滚、停下来时离底边多近还算「在底上」（接着跟、视口变了留在底上）。默认 4（会话记录、Agent）。
    var followTolerance: CGFloat = 4
    /// 用处此刻跟着末尾（没被用户往上翻走）：视口变了、内容变高了也留在底上，哪怕程序、系统的滚动刚把它带离了底边
    /// （键盘收起时系统带着滚上去一截）。
    var isFollowingEnd: () -> Bool = { false }
    /// 视图变矮、变高时停在底上的留在底上（聊天开；会话记录照旧留在原来的滚动位置）。
    var keepsEndOnResize = false
    /// 这份文档的第一帧在主线程上画完的时刻（`CACurrentMediaTime`），探针量打开耗时用。换文档清零。
    private(set) var firstFrameTime: CFTimeInterval?
    /// 主线程上画了几帧（显示链接画的不算），测试用。
    private(set) var mainThreadFrames = 0
    /// ⌘C 写到哪块剪贴板（测试换成自己的，不动用户的剪贴板）。
    var pasteboard: NSPasteboard = .general
    /// 核心画的那一层（测试读回像素用）。
    var canvasLayer: MarkdownDocumentMetalLayer { canvas.metalLayer }

    /// 画面已经画到当前滚动位置（测试读回像素前等它）。
    var frameIsCurrent: Bool { renderLoop.hasDrawn(at: scrollY) }
    /// 每次换上新条目（拼文档 + 交给核心 + 主线程上画的那一帧）在主线程上花了多久（毫秒），测试用。
    var updateDurations: [Double] = []
    /// 取走画帧循环记下的每帧耗时（毫秒），测试用。
    func takeDrawDurations() -> [Double] { renderLoop.takeDrawDurations() }

    /// 核心手里的 Markdown 原文。
    var sourceText: String { core.sourceText }

    /// 页面在文档坐标里的范围（顶和高）。
    var pageFrame: NSRect { page.frame }
    /// 视口的顶（文档坐标），测试用。
    var scrollOffsetForTesting: CGFloat { scrollY }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    init(frame: NSRect, style: MarkdownDocumentStyle) {
        self.style = style
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        ctx = mdcore_create(Unmanaged.passUnretained(canvas.metalLayer).toOpaque())
        // 只读：问某一点是哪个字要借光标（`sourceOffset(at:)`），没有焦点核心就不为它展开那里的标记、重排。
        mdcore_set_focused(ctx, false)
        renderLoop = MarkdownDocumentRenderLoop(ctx: ctx)
        images = MarkdownDocumentImages(ctx: ctx)
        renderLoop.didChangeLayout = { [weak self] in
            self?.updatePageArea()
            self?.recenter()
            self?.placeMark()
            self?.refreshSideways(force: true)
            self?.placeSlots()
        }
        renderLoop.wantsImages = { [weak self] in self?.answerImageRequests() }
        images.onSizes = { [weak self] in
            self?.updatePageArea()
            self?.setNeedsDraw()
        }
        images.onPixels = { [weak self] in self?.setNeedsDraw() }
        images.slots = slots
        slots.giveSizes = { [weak self] sizes in
            guard let self else { return }
            core.retakePlace(at: scrollY)
            images.giveSlotSizes(sizes)
        }
        slots.didResize = { [weak self] in
            self?.updatePageArea()
            self?.placeSlots()
            self?.setNeedsDraw()
        }
        giveStyleToCore()

        page.owner = self
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        // 滚到头不回弹（2026-12-12 用户要求，会话记录与 Markdown 预览都是）。
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .none
        scrollView.documentView = page
        page.addSubview(mark)
        page.addSubview(canvas)
        page.addSubview(codeCopy)
        page.addSubview(accessoryIcon)
        slots.container = page
        slots.above = canvas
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
        images.close()
        renderLoop.stop()
        mdcore_destroy(ctx)
    }

    // MARK: 按内容定高

    /// 按内容定高、不自己滚动（嵌在别的视图里的一段字：控制台计划卡片的说明、详情）：高度由 `fittingHeight(width:)`
    /// 报给 SwiftUI，页面高变了（字换了、换了样式）`invalidateIntrinsicContentSize`，滚动交给外面。
    var fitsContent = false {
        didSet { if fitsContent != oldValue { applyFitsContent() } }
    }
    /// 上一次报出去的高。
    private var reportedFittingHeight: CGFloat?
    /// 页面高变了（`fitsContent` 时）：外面重量（SwiftUI 那一层 `MarkdownDocument` 接着）。
    var onFittingHeightChange: (() -> Void)?

    /// 这个宽下整篇的高（排完全部的块，不是估的）。
    func fittingHeight(width: CGFloat) -> CGFloat {
        guard hasDocument, width > 0 else { return 0 }
        if styleIsStale {
            styleIsStale = false
            giveStyleToCore()
        }
        let scale = Double(window?.backingScaleFactor ?? 2)
        let length = sourceText.utf8.count
        let viewHeight = Double(max(bounds.height, 1))
        let height = renderLoop.withCore { [ctx] () -> Double in
            mdcore_resize(ctx, Double(width), viewHeight, scale)
            var top = 0.0, bottom = 0.0
            _ = mdcore_range_place(ctx, 0, length, &top, &bottom)
            var pageTop = 0.0, pageHeight = 0.0
            _ = mdcore_page_area(ctx, &pageTop, &pageHeight)
            return pageHeight
        }
        // 下一次排版按真的尺寸再给一遍。
        laidOutSize = .zero
        let fitted = ceil(height)
        reportedFittingHeight = fitted
        return fitted
    }

    /// 页面高和报出去的不一样了：叫外面重量。
    private func reportFittingHeight() {
        guard fitsContent, hasDocument, laidOutSize != .zero else { return }
        let height = ceil(core.pageArea.height)
        guard reportedFittingHeight.map({ abs($0 - height) > 0.5 }) ?? true else { return }
        reportedFittingHeight = height
        invalidateIntrinsicContentSize()
        onFittingHeightChange?()
    }

    override var intrinsicContentSize: CGSize {
        guard fitsContent, let height = reportedFittingHeight else { return super.intrinsicContentSize }
        return CGSize(width: NSView.noIntrinsicMetric, height: height)
    }

    private func applyFitsContent() {
        scrollView.hasVerticalScroller = !fitsContent
        scrollView.passesScrollToParent = fitsContent
        if fitsContent {
            keepsEndOnGrowth = false
            keepsEndOnResize = false
        }
        invalidateIntrinsicContentSize()
    }

    // MARK: 文档

    /// 换上一篇 Markdown。同一份文档的新文字（接上了新消息、往前加了一页、编辑那一面改了字）核心只重排变了的块、
    /// 留住读者的位置和选区；`isNewDocument` 是另一份：清掉选区、丢掉读过的图，不停到末尾时回到顶上。
    /// `scrollsToEnd`：排完停到末尾。
    /// `keeping`：前面接了内容，原来的这个字节（接之前的第一行）起都没变。正停在页面最顶上时核心的约定是「顶还是顶」，
    /// 会跳到接上来的那一页的开头；给了它就按这一行把画面留在原处。
    func setMarkdown(_ markdown: String, isNewDocument: Bool, scrollsToEnd: Bool, keeping: Int? = nil) {
        if !isNewDocument {
            // 同一篇换了内容（前面接了一页）：放在中间的那一段、要滚到的那一段按字节记的，跟着挪过去。
            let old = sourceText
            centeredRange = centeredRange.flatMap { MarkdownCoreHandle.remap($0, from: old, to: markdown) }
            pendingReveal = pendingReveal.flatMap { MarkdownCoreHandle.remap($0, from: old, to: markdown) }
        }
        core.retakePlace(at: scrollY)
        if let keeping, !isNewDocument, !scrollsToEnd, laidOutSize != .zero,
           let first = core.place(of: keeping..<keeping + 1), first.top >= scrollY, first.top < scrollY + visibleHeight {
            mdcore_note_scroll(ctx, first.top + 1)
        }
        core.setMarkdown(markdown)
        slots.reset(source: markdown)
        if isNewDocument {
            mdcore_select_none(ctx)
            images.forgetPictures()
            firstFrameTime = nil
            userScrolled = false
            pendingReveal = nil
            pendingHeading = nil
            centeredRange = nil
            pendingTop = !scrollsToEnd
        }
        hasDocument = true
        documentGeneration += 1
        if scrollsToEnd {
            pendingEnd = true
            pendingTop = false
        }
        relayout(force: true)
        placeSlots()
        reportFittingHeight()
    }

    /// 换掉源码里的一段（`start..<end` 字节换成 `text`）。`announces`：告诉读屏元素表变了（展开一行多出来几项）；
    /// 流式时每 50 ms 换一次末尾，不必每次都叫读屏重读。
    func replace(start: Int, end: Int, with text: String, announces: Bool = true) {
        core.retakePlace(at: scrollY)
        core.replace(start: start, end: end, with: text)
        slots.replace(start: start, end: end, with: text)
        documentGeneration += 1
        // 读屏重新读元素表（展开的内容多出来几项）。
        if announces { NSAccessibility.post(element: page, notification: .layoutChanged) }
        setNeedsDraw()
    }

    /// 读过的图都丢掉、核心重要一遍（图片来源换了地方：同一份文档换了所在目录）。
    func forgetImages() {
        images.forgetPictures()
        slots.forgetSizes()
        mdcore_forget_images(ctx)
        setNeedsDraw()
    }

    /// 这几个槽的内容变了（用处的模型状态变了）：换上新内容，高度变了交给核心重排。
    func refreshSlots(_ ids: some Sequence<String>) {
        slots.refresh(ids)
    }

    /// 问核心每个排到过的槽在哪，摆好视口附近的。
    private func placeSlots() {
        guard hasDocument, laidOutSize != .zero else { return }
        let width = columnWidth
        keepingReader { shift in
            slots.place(core: core, columnLeft: (bounds.width - width) / 2, columnWidth: width, shift: &shift)
        }
        updateLiveSlots()
    }

    /// 问一遍位置（`MarkdownCoreHandle.place(of:shift:)`）：排到视口上面没排过的部分、把读者看着的字推走了，就把滚动位置挪同样多。
    /// 返回挪了多少。
    @discardableResult
    private func keepingReader(_ body: (inout MarkdownReaderShift) -> Void) -> Double {
        let top = Double(scrollY)
        let distance = renderLoop.keepingReader(viewTop: top, viewHeight: Double(visibleHeight), body)
        guard abs(distance) > 0.01 else { return 0 }
        let wasAtEnd = keepsEndOnGrowth && keepsEnd
        let area = core.pageArea
        setPageFrame(NSRect(x: 0, y: area.top, width: bounds.width, height: max(area.height, visibleHeight, 1)))
        isScrollingItself = true
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped(wasAtEnd ? page.frame.maxY - visibleHeight : top + distance)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isScrollingItself = false
        setNeedsDraw()
        return distance
    }

    /// 视口上下各一屏里的槽建好视图，外面的拆掉。
    private func updateLiveSlots(scrolled: Bool = false) {
        guard hasDocument else { return }
        let height = max(visibleHeight, 1)
        slots.updateLive(window: scrollY - height...scrollY + height * 2)
        // 问一次要借两次光标，核心的显示列表跟着作废：滚动时滚过一小段才再问。
        if scrolled, abs(scrollY - visibleRangeAsked) < Self.visibleRangeStep { return }
        reportVisibleRange()
    }

    /// 滚动时每滚过这么远问一次可见范围，停下来再补问一次。
    private static let visibleRangeStep: CGFloat = 24

    /// 视口里看得见的那一段源码（上沿、下沿各问一次离它最近的字）变了：交给 `onVisibleRange`。有选区时不问
    /// （问的办法会动光标，选区就没了），留着上一次的。
    private func reportVisibleRange() {
        guard let onVisibleRange, hasDocument, !mdcore_has_selection(ctx) else { return }
        visibleRangeAsked = scrollY
        let x = Double((bounds.width - columnWidth) / 2 + 1)
        func offset(_ y: CGFloat) -> Int? {
            if let slot = slots.sourceOffset(atY: y) { return slot }
            guard mdcore_caret_set(ctx, x, Double(y)) else { return nil }
            let offset = mdcore_caret_offset(ctx)
            mdcore_caret_clear(ctx)
            return offset >= 0 ? offset : nil
        }
        // 上沿、下沿正好压在没有字的地方（说话人那一行是图）时核心答不出：往视口里找最近的字。
        let height = max(visibleHeight, 1)
        let steps = stride(from: CGFloat(1), to: height, by: 12)
        guard let top = steps.lazy.compactMap({ offset(scrollY + $0) }).first,
              let bottom = steps.lazy.compactMap({ offset(scrollY + height - $0) }).first else { return }
        let range = min(top, bottom)..<max(top, bottom) + 1
        guard range != lastVisibleRange else { return }
        lastVisibleRange = range
        onVisibleRange(range)
    }

    /// 测试用：摆好的槽（文档坐标）、建好视图的槽、核心手里的槽尺寸。
    var slotFramesForTesting: [String: CGRect] { slots.frames }
    var liveSlotIDsForTesting: Set<String> { slots.liveIDs }
    func liveSlotViewForTesting(_ id: String) -> NSView? { slots.liveViews.first { $0.id == id }?.view }
    func slotSizeForTesting(_ id: String) -> CGSize? { slots.givenSize(id) }

    /// 滚到页面底上。
    func scrollToEnd() {
        guard hasPageToDraw else {
            pendingEnd = true
            pendingTop = false
            return
        }
        let viewHeight = visibleHeight
        drawNow { [ctx, endTrim] in
            mdcore_layout_end(ctx)
            let page = MarkdownCoreHandle(ctx: ctx, endTrim: endTrim).pageArea
            return MarkdownCoreHandle.clamped(page.top + page.height, top: page.top, height: page.height, viewHeight: viewHeight)
        }
        placeSlots()
    }

    /// 把源码里这一段滚到视口中间（比视口高的，顶上留一截）。还没排过版的等排版时再滚。
    func reveal(_ range: Range<Int>) {
        centeredRange = range
        guard hasPageToDraw, laidOutSize != .zero else {
            pendingReveal = range
            pendingEnd = false
            pendingTop = false
            return
        }
        let viewHeight = visibleHeight
        drawNow { [ctx, endTrim] in MarkdownCoreHandle(ctx: ctx, endTrim: endTrim).revealTarget(range, viewHeight: viewHeight) }
        placeMark()
    }

    /// 文档里的全部标题（`MarkdownOutline` 从里面挑大纲）。
    var headings: [MarkdownCoreHandle.Heading] { hasDocument ? core.headings() : [] }

    /// 把第 `index` 个标题（`headings` 里的顺序）滚到视口顶上。还没排过版的等排版时再滚。
    func scrollToHeading(_ index: Int) {
        centeredRange = nil
        guard hasPageToDraw, laidOutSize != .zero else {
            pendingHeading = index
            pendingEnd = false
            pendingTop = false
            return
        }
        let viewHeight = visibleHeight
        drawNow { [ctx, endTrim] in Self.headingTarget(ctx, index: index, viewHeight: viewHeight, endTrim: endTrim) }
        placeMark()
    }

    /// 第 `index` 个标题滚到顶上时视口的顶在哪（标题上面留一点空）。
    nonisolated private static func headingTarget(_ ctx: UnsafeMutableRawPointer?, index: Int, viewHeight: CGFloat,
                                                         endTrim: Double) -> Double? {
        let core = MarkdownCoreHandle(ctx: ctx, endTrim: endTrim)
        guard let top = core.headingTop(index) else { return nil }
        let page = core.pageArea
        return MarkdownCoreHandle.clamped(top - 8, top: page.top, height: page.height, viewHeight: viewHeight)
    }

    /// 排版变了：滚到中间的那一段放回中间（用户还没自己滚的话）。
    private func recenter() {
        guard let range = centeredRange, hasPageToDraw, laidOutSize != .zero,
              let target = core.revealTarget(range, viewHeight: visibleHeight) else { return }
        updatePageArea()
        guard abs(target - scrollY) > 0.5 else { return }
        isScrollingItself = true
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped(target)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isScrollingItself = false
        setNeedsDraw()
    }

    /// 命中那一条的底色挪到它现在的位置（排版变了、栏宽变了之后）。
    private func placeMark() {
        var found: (top: Double, bottom: Double)?
        if let range = markedRange, hasDocument { keepingReader { found = core.place(of: range, shift: &$0) } }
        guard let place = found else {
            mark.isHidden = true
            return
        }
        let width = columnWidth
        let frame = NSRect(x: (bounds.width - width) / 2 - 8, y: place.top - 5, width: width + 16,
                           height: place.bottom - place.top + 10)
        if mark.frame != frame { mark.frame = frame }
        mark.isHidden = false
    }

    /// 视口停在页面底上（差几个点也算）。
    var isAtEnd: Bool {
        guard hasDocument else { return true }
        return scrollY >= page.frame.maxY - visibleHeight - 4
    }

    /// 用户正在滚（滚轮、触控板、拖滚动条）：这时候排版变了不按「跟着末尾」拉回底边，只有正好在底上（4pt）的才留在底上
    /// （停下来时由 `onUserScroll` 报在不在底上）。
    private var isUserScrolling: Bool { isLiveScrolling || CACurrentMediaTime() - lastWheel < 0.3 }

    /// 停在底上：正在滚的时候只认正好在底上，停下了离底不超过 `followTolerance` 也算，用处正跟着末尾也算。
    private var keepsEnd: Bool {
        if isUserScrolling { return isAtEnd }
        return isNearEnd || isFollowingEnd()
    }

    /// 离底边不超过 `followTolerance`：用户停在这里算「在底上」，接着跟。
    var isNearEnd: Bool {
        guard hasDocument else { return true }
        return scrollY >= page.frame.maxY - visibleHeight - max(followTolerance, 4)
    }

    // MARK: 排版与画帧

    private var scrollY: CGFloat { scrollView.contentView.bounds.origin.y }
    private var visibleHeight: CGFloat { scrollView.contentView.bounds.height }
    private var hasPageToDraw: Bool { hasDocument && window != nil && bounds.width > 0 && bounds.height > 0 }

    private func clamped(_ y: CGFloat) -> CGFloat {
        MarkdownCoreHandle.clamped(y, top: page.frame.minY, height: page.frame.height, viewHeight: visibleHeight)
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
        updateLiveSlots(scrolled: true)
        // 用户在滚（滚轮和触控板的惯性都会来滚轮事件，拖滚动条在 live scroll 里）：报一次到没到底。
        if hasDocument, !isScrollingItself, isUserScrolling {
            onUserScroll?(isNearEnd)
        }
    }

    @objc private func userWillScroll() {
        userScrolled = true
        isLiveScrolling = true
        centeredRange = nil
    }

    @objc private func userDidScroll() {
        isLiveScrolling = false
        reportVisibleRange()
        if hasDocument { onUserScroll?(isNearEnd) }
    }

    private func setNeedsDraw() {
        guard hasPageToDraw else { return }
        renderLoop.requestFrame(at: scrollY)
    }

    /// 页面在核心里的范围（顶和高）给滚动视图。核心排了估高的部分后，顶不一定是 0，露着的字的位置不变。
    fileprivate func updatePageArea() {
        measureEndTrim()
        let area = core.pageArea
        reportFittingHeight()
        let frame = NSRect(x: 0, y: area.top, width: bounds.width, height: max(area.height, visibleHeight, 1))
        guard page.frame != frame else { return }
        let wasAtEnd = keepsEndOnGrowth && hasDocument && laidOutSize != .zero && keepsEnd
        setPageFrame(frame)
        placeMark()
        // 停在底上（或用处正跟着末尾）的留在底上：差一点（2pt）也补，原来只在超出 `isAtEnd` 的 4pt 时才补。
        if wasAtEnd, abs(scrollY - clamped(frame.maxY - visibleHeight)) > 0.5 {
            isScrollingItself = true
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped(frame.maxY - visibleHeight)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            isScrollingItself = false
            setNeedsDraw()
        }
    }

    private func setPageFrame(_ frame: NSRect) {
        page.frame = frame
        page.setBoundsOrigin(frame.origin)
        placeCanvas()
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
        // 视口变矮、变高时停在底上的留在底上（聊天：输入区上面多了一条排队的、输入框长高了）。按变之前的视口高判。
        let keepsEnd = keepsEndOnResize && keepsEndOnGrowth && laidOutSize != .zero
            && (isUserScrolling ? scrollY >= page.frame.maxY - laidOutSize.height - 4
                : scrollY >= page.frame.maxY - laidOutSize.height - max(followTolerance, 4) || isFollowingEnd())
        laidOutSize = bounds.size
        laidOutScale = scale
        if images.artColumnWidth != 0, images.artColumnWidth != columnWidth {
            images.forgetArt()
            mdcore_forget_images(ctx)
        }
        let size = bounds.size
        let offset = scrollY
        let viewHeight = visibleHeight
        let toEnd = pendingEnd || (keepsEnd && pendingReveal == nil && pendingHeading == nil && !pendingTop)
        let toTop = pendingTop
        let reveal = pendingReveal
        let heading = pendingHeading
        pendingEnd = false
        pendingTop = false
        pendingReveal = nil
        pendingHeading = nil
        drawNow { [ctx, endTrim] in
            mdcore_resize(ctx, size.width, size.height, scale)
            let core = MarkdownCoreHandle(ctx: ctx, endTrim: endTrim)
            // 滚到命中那一条：排它所在的那几块，滚到视口中间。
            if let reveal, let target = core.revealTarget(reveal, viewHeight: viewHeight) { return target }
            if let heading, let target = Self.headingTarget(ctx, index: heading, viewHeight: viewHeight, endTrim: endTrim) { return target }
            // 停到末尾：先把最后几屏排准（没排过的部分高度是估的），底才是真的底。
            if toEnd { mdcore_layout_end(ctx) }
            let page = core.pageArea
            let target = toEnd ? page.top + page.height : toTop ? page.top : offset
            return MarkdownCoreHandle.clamped(target, top: page.top, height: page.height, viewHeight: viewHeight)
        }
        placeMark()
        refreshSideways(force: true)
        placeSlots()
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
        images.forgetArt()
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
        sideways = core.scrollingCodes(top: top, bottom: bottom)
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
                let bar = DocumentSidewaysBar()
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

    // MARK: 图

    /// 一栏的宽（同 `MarkdownDocumentStyle.columnWidth(in:)`）。
    private var columnWidth: CGFloat { style.columnWidth(in: bounds.width) }

    /// 答核心要的图（行内图当场画，文档里的图向 `imageSource` 要）。
    private func answerImageRequests() {
        guard hasDocument else { return }
        if images.answer(columnWidth: columnWidth, appearance: effectiveAppearance, hovered: { [hoveredArt] in $0 == hoveredArt }) {
            updatePageArea()
        }
        setNeedsDraw()
    }

    /// 点下去的地方是一张点得动的行内图的话给出它的地址。
    fileprivate func pressableArt(at point: NSPoint) -> String? {
        guard hasDocument, let inlineArt, let address = core.imageAddress(at: point),
              inlineArt.owns(address), inlineArt.isPressable(address) else { return nil }
        return address
    }

    fileprivate func pressArt(_ address: String) { inlineArt?.press(address) }

    /// 指针移到了这一张可展开的行内图上（nil = 移开了）：旧的那张换回不带箭头的，新的换成露出箭头的。
    fileprivate func hoverArt(_ address: String?) {
        guard address != hoveredArt else { return }
        let old = hoveredArt
        hoveredArt = address
        if let old, images.repaintArt(old, appearance: effectiveAppearance, hovered: false) { setNeedsDraw() }
        if let address, images.repaintArt(address, appearance: effectiveAppearance, hovered: true) { setNeedsDraw() }
    }

    /// 测试用：指针下面那一张露出了箭头的行内图（地址）。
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
        guard let text = core.codeText(id) else { return }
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

    /// 按现在的外观把 `style` 交给核心。核心画字不做字体平滑，是有意的（用户嫌平滑太粗）。
    private func giveStyleToCore() {
        fonts = style.apply(to: ctx, appearance: effectiveAppearance)
    }

    // MARK: 鼠标、选字、拷贝

    fileprivate func link(at point: NSPoint) -> String? {
        guard hasDocument else { return nil }
        return core.link(at: point)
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
        hoverAccessory(at: point)
        let address = inlineArt.flatMap { art in core.imageAddress(at: point).flatMap { art.owns($0) ? $0 : nil } }
        hoverArt(address.flatMap { inlineArt?.revealsOnHover($0) == true ? $0 : nil })
        if let address, inlineArt?.isPressable(address) == true {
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

    /// 指针离开了页面：收起悬停露出的箭头、拷贝按钮和小图标。
    fileprivate func pointerLeft() {
        hoverArt(nil)
        hoverCode(at: nil)
        hoverAccessory(at: nil)
    }

    // MARK: 读屏

    /// 页面上读屏的元素，按文档的顺序；文档没变就用上一次的。没有分项的整篇一个元素。
    fileprivate func documentAccessibilityElements() -> [DocumentAccessibilityElement] {
        if let cache = accessibilityCache, cache.generation == documentGeneration { return cache.elements }
        let entries: [MarkdownAccessibilityEntry]
        if !hasDocument {
            entries = []
        } else if let accessibilityEntries {
            entries = accessibilityEntries()
        } else {
            // 核心没有读屏的结构（标题、列表、表格），不假装有：整篇的字一个元素，框是视口（空的范围）。
            let text = core.plainText ?? sourceText
            entries = text.isEmpty ? [] : [MarkdownAccessibilityEntry(id: "document", range: 0..<0, role: .text,
                                                                       label: "", text: text, key: nil)]
        }
        var next: [String: DocumentAccessibilityElement] = [:]
        let elements = entries.map { entry in
            let element = accessibilityElementsByID[entry.id] ?? DocumentAccessibilityElement(owner: self)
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
    /// 空的范围是整篇：框是视口。
    fileprivate func accessibilityScreenFrame(of range: Range<Int>) -> NSRect {
        guard hasDocument, let window else { return .zero }
        if range.isEmpty { return window.convertToScreen(convert(bounds, to: nil)) }
        var found: (top: Double, bottom: Double)?
        keepingReader { found = core.place(of: range, shift: &$0) }
        guard let place = found else { return .zero }
        updatePageArea()
        let width = columnWidth
        let rect = NSRect(x: (bounds.width - width) / 2, y: place.top, width: width, height: max(place.bottom - place.top, 1))
        return window.convertToScreen(page.convert(rect, to: nil))
    }

    /// 测试用：页面给读屏的子元素。
    var accessibilityChildrenForTesting: [Any] { page.accessibilityChildren() ?? [] }

    /// 页面给读屏的子元素：文档的各项，建好的槽按它在文档里的位置插在中间，其余的子视图（拷贝按钮……）在最后。
    fileprivate func mergedAccessibilityChildren(others: [Any]) -> [Any] {
        let elements = documentAccessibilityElements()
        let slotViews = slots.liveViews
        guard !slotViews.isEmpty else { return elements + others }
        let slotObjects = Set(slotViews.map { ObjectIdentifier($0.view) })
        let rest = others.filter { child in
            guard let view = child as? NSView else { return true }
            return !slotObjects.contains(ObjectIdentifier(view))
        }
        var merged: [Any] = []
        var pending = slotViews[...]
        for element in elements {
            let start = element.entry?.range.lowerBound ?? 0
            while let slot = pending.first, slot.offset < start {
                merged.append(slot.view)
                pending = pending.dropFirst()
            }
            merged.append(element)
        }
        merged += pending.map(\.view)
        return merged + rest
    }

    /// 选中的字（照页面上显示的样子，不是 Markdown 源码）。
    var selectedText: String? {
        guard hasDocument else { return nil }
        return core.selectedText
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

    /// 右键：选中了字就是拷贝选中的字；没选中、给了 `rowText` 就是「拷贝文字」拷这一行（会话记录），再加上用处按这一处
    /// 追加的项（`menuItems`，聊天：拷贝命令、编辑）。
    fileprivate func contextMenu(at point: NSPoint) -> NSMenu? {
        guard hasDocument else { return nil }
        let menu = NSMenu()
        if selectedText != nil {
            menu.addItem(withTitle: String(localized: "拷贝"), action: #selector(copy(_:)), keyEquivalent: "").target = self
            return menu
        }
        guard rowText != nil || menuItems != nil, let offset = sourceOffset(at: point) else { return nil }
        if let text = rowText?(offset), !text.isEmpty {
            let item = NSMenuItem(title: String(localized: "拷贝文字"), action: #selector(copyRowText(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = text
            menu.addItem(item)
        }
        for extra in menuItems?(offset) ?? [] {
            let item = NSMenuItem(title: extra.title, action: #selector(runMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = DocumentMenuAction(extra.action)
            menu.addItem(item)
        }
        return menu.items.isEmpty ? nil : menu
    }

    /// 这一点离哪个字最近，那个字在源码里的字节：把光标放过去，读它的位置，再拿走光标。选着字时不问（放光标会清掉选区）。
    private func sourceOffset(at point: NSPoint) -> Int? {
        guard hasDocument, !mdcore_has_selection(ctx), mdcore_caret_set(ctx, point.x, point.y) else { return nil }
        let offset = mdcore_caret_offset(ctx)
        mdcore_caret_clear(ctx)
        return offset >= 0 ? offset : nil
    }

    @objc private func runMenuItem(_ sender: NSMenuItem) {
        (sender.representedObject as? DocumentMenuAction)?.run()
    }

    /// 单击了页面上一处（链接、行内图另算；拖动了、按下时有选区的不算）：落在哪个框里就交给 `onBoxClick`。
    fileprivate func clicked(at point: NSPoint) {
        guard let onBoxClick, let box = box(at: point) else { return }
        onBoxClick(box.range.lowerBound)
    }

    // MARK: 可点的框

    /// 指针在 `rowBoxes` 的某个框里：框的右上角露出小图标；离开就收起。
    fileprivate func hoverAccessory(at point: NSPoint?) {
        guard let point, let boxes = currentBoxes(), !boxes.symbol.isEmpty, let box = box(at: point) else {
            accessoryIcon.isHidden = true
            if page.toolTip != nil { page.toolTip = nil }
            return
        }
        accessoryIcon.show(symbol: boxes.symbol, help: boxes.help,
                           frame: NSRect(x: box.frame.maxX - 26, y: box.band.minY + 2, width: 24, height: 24))
        // 小图标自己不接鼠标，提示挂在页面上（只在露着图标的时候）。
        let help = boxes.help.isEmpty ? nil : boxes.help
        if page.toolTip != help { page.toolTip = help }
    }

    /// 框变了（用处的状态变了、文档没变）：下次再要。
    func refreshRowBoxes() {
        accessoryCache = nil
    }

    /// 页面上有选中的字。
    var hasSelection: Bool { hasDocument && mdcore_has_selection(ctx) }

    private func currentBoxes() -> MarkdownRowBoxes? {
        guard hasDocument else { return nil }
        let revision = mdcore_layout_revision(ctx)
        if let cache = accessoryCache, cache.generation == documentGeneration {
            if cache.revision != revision { accessoryCache?.revision = revision; accessoryCache?.places = [:] }
            return cache.boxes
        }
        let boxes = rowBoxes?()
        accessoryCache = (documentGeneration, revision, boxes, [:])
        return boxes
    }

    /// 那一段的那一条的上下（核心还没排好时 nil）。
    private func boxPlace(_ index: Int, in boxes: MarkdownRowBoxes, shift: inout MarkdownReaderShift) -> (top: Double, bottom: Double)? {
        if let known = accessoryCache?.places[index] { return known }
        guard let place = core.place(of: boxes.boxes[index].range, shift: &shift) else { return nil }
        accessoryCache?.places[index] = place
        return place
    }

    /// 这一点落在哪个框里：按上下二分找到那一段（框可以比那一段高出一点，前后两段也看一眼），再核对框。
    /// 二分时排到了上面没排过的部分：画面留在原处，按挪过的位置再找（排过的不会再变，第二遍就准）。
    private func box(at point: NSPoint) -> (range: Range<Int>, frame: NSRect, band: NSRect)? {
        var point = point
        for _ in 0..<4 {
            var found: (range: Range<Int>, frame: NSRect, band: NSRect)?
            let distance = keepingReader { found = box(at: point, shift: &$0) }
            if distance == 0 { return found }
            point.y += distance
        }
        return nil
    }

    private func box(at point: NSPoint, shift: inout MarkdownReaderShift) -> (range: Range<Int>, frame: NSRect, band: NSRect)? {
        guard !hasSelection, let boxes = currentBoxes(), !boxes.boxes.isEmpty else { return nil }
        var low = 0, high = boxes.boxes.count - 1, near = 0
        while low <= high {
            let mid = (low + high) / 2
            guard let place = boxPlace(mid, in: boxes, shift: &shift) else { return nil }
            near = mid
            if point.y < place.top { high = mid - 1 } else if point.y > place.bottom { low = mid + 1 } else { break }
        }
        let width = columnWidth
        let left = (bounds.width - width) / 2
        for index in max(near - 1, 0)...min(near + 1, boxes.boxes.count - 1) {
            guard let place = boxPlace(index, in: boxes, shift: &shift) else { continue }
            let band = NSRect(x: left, y: place.top, width: width, height: place.bottom - place.top)
            let frame = boxes.boxes[index].frame(band)
            if frame.contains(point) { return (boxes.boxes[index].range, frame, band) }
        }
        return nil
    }

    /// 测试用：悬停的小图标露着没有、在哪。
    var rowAccessoryFrameForTesting: NSRect? { accessoryIcon.isHidden ? nil : accessoryIcon.frame }
    /// 测试用：单击页面上一处（页面坐标），同真的单击：按下时有选区的只取消选区。
    func clickForTesting(at point: NSPoint) {
        guard !hasSelection else { mdcore_select_none(ctx); return }
        clicked(at: point)
    }
    /// 测试用：这一点落在哪个框里（框的页面坐标）。
    func rowBoxFrameForTesting(at point: NSPoint) -> NSRect? { box(at: point)?.frame }
    /// 测试用：源码里第一处 `text` 在页面上的那一块（一栏宽、那一段的上下）。
    func pageRectForTesting(ofText text: String) -> NSRect? {
        let source = sourceText
        guard let found = source.range(of: text) else { return nil }
        let start = source.utf8.distance(from: source.startIndex, to: found.lowerBound)
        let end = start + text.utf8.count
        guard let place = core.place(of: start..<end) else { return nil }
        let width = columnWidth
        return NSRect(x: (bounds.width - width) / 2, y: place.top, width: width, height: place.bottom - place.top)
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

extension MarkdownDocumentView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:)) { return selectedText != nil }
        if menuItem.action == #selector(selectAll(_:)) { return hasDocument }
        return true
    }
}

/// 记下用户自己滚过：滚轮事件（鼠标滚轮没有 phase，系统不发 `willStartLiveScroll`，只靠那个通知的话鼠标翻到顶不往前读）。
private final class DocumentScrollView: NSScrollView {
    var onUserScroll: (() -> Void)?
    /// 先问宿主要不要横着滚指针下的块（宽表格、长代码行）；横着滚了就不交给竖着的滚动。
    var sidewaysScroll: ((NSEvent) -> Bool)?

    /// 按内容定高（宿主的 `fitsContent`）：竖着的滚动交给外面（嵌着它的那个滚动视图）。
    var passesScrollToParent = false

    override func scrollWheel(with event: NSEvent) {
        if sidewaysScroll?(event) == true { return }
        if passesScrollToParent {
            superview?.enclosingScrollView?.scrollWheel(with: event)
            return
        }
        onUserScroll?()
        super.scrollWheel(with: event)
    }
}

/// 能横着滚的块下面那条滚动条：细的圆角滑块（悬停、拖动时加粗加深），按住拖动横着滚。轨道不画，同系统的浮层滚动条。
private final class DocumentSidewaysBar: NSView {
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

/// 代码块右上角的「拷贝」（同之前聊天里代码块顶栏的按钮）：灰字带图标，按了一下变成绿的「已拷贝」，1.2 秒后复原。
/// 盖在画布上面，跟着页面滚。
private final class DocumentCodeCopyButton: NSView {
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

/// 右键菜单里用处追加的一项要做的事（菜单项的 `representedObject`）。
private final class DocumentMenuAction {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

/// 悬停时某一段右上角露出的小图标（`rowAccessory`）：只是提示，不接鼠标（点击照常落到页面上）。
private final class DocumentRowAccessoryIcon: NSView {
    private let icon = NSImageView()
    private var symbol = ""

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        icon.frame = bounds
        icon.autoresizingMask = [.width, .height]
        icon.imageScaling = .scaleNone
        addSubview(icon)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(symbol: String, help: String, frame: NSRect) {
        if symbol != self.symbol {
            self.symbol = symbol
            let configuration = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor(UD.text3)]))
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        }
        toolTip = help.isEmpty ? nil : help
        if self.frame != frame { self.frame = frame }
        isHidden = false
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 搜索命中那一条垫的底：强调色淡底、左边一道 3 点的强调色线，圆角由用处给（会话记录同卡片）。在画布下面，不接鼠标。
private final class DocumentRowMark: NSView {
    private let bar = CALayer()
    var cornerRadius: CGFloat = 12 {
        didSet { layer?.cornerRadius = cornerRadius }
    }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        layer?.cornerRadius = cornerRadius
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
private final class DocumentCanvas: NSView {
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    var metalLayer: MarkdownDocumentMetalLayer {
        // swiftlint:disable:next force_cast
        layer as! MarkdownDocumentMetalLayer
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeBackingLayer() -> CALayer {
        let layer = MarkdownDocumentMetalLayer()
        if MarkdownDocumentMetalLayer.readableForTests {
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
private final class DocumentPageArea: NSView {
    weak var owner: MarkdownDocumentView?
    private var downPoint: NSPoint?
    private var downLink: String?
    private var downArt: String?
    /// 按下时有选区：这一下只为取消选区，不算单击了框。
    private var downHadSelection = false

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // 读屏：页面是一组，组里是文档的各项（Metal 画的字读屏看不见，由宿主照文档给出）。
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
        guard let owner else { return super.accessibilityChildren() }
        return owner.mergedAccessibilityChildren(others: super.accessibilityChildren() ?? [])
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
        downArt = downLink == nil ? owner?.pressableArt(at: point) : nil
        downHadSelection = owner?.hasSelection ?? false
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
            owner?.pressArt(art)
        } else if !downHadSelection {
            owner?.clicked(at: point)
        }
    }
}

/// 读屏的一项（`MarkdownAccessibilityEntry`）：一段字、一个按钮、一个展开三角。位置按它在源码里那一段现算。
nonisolated private final class DocumentAccessibilityElement: NSAccessibilityElement {
    // 读屏只在主线程上问（AppKit 的辅助功能接口），元素也只在主线程上建、改。
    nonisolated(unsafe) private weak var owner: MarkdownDocumentView?

    nonisolated(unsafe) var entry: MarkdownAccessibilityEntry? {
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
            setAccessibilityHelp(entry.hint.isEmpty ? nil : entry.hint)
            setAccessibilityCustomActions(entry.actions.isEmpty ? nil : entry.actions.map { action in
                NSAccessibilityCustomAction(name: action.name) { [weak self] in
                    guard let owner = self?.owner else { return false }
                    MainActor.assumeIsolated { owner.onKey?(action.key) }
                    return true
                }
            })
        }
    }

    init(owner: MarkdownDocumentView) {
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

