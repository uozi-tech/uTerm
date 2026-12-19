import MarkdownCore
import QuartzCore
import SwiftUI
import UDesignKit
import UIKit

/// iOS 的 Metal 文档宿主视图（markdown-core）：会话记录（`AgentTranscriptMetalView`）和文件预览（`MarkdownDocument`）都用它。
/// Mac 的同名视图在 `uTerm/Features/Markdown/MarkdownDocumentView.swift`，接口相同、各自管的事也相同。
///
/// `UIScrollView` 的内容坐标就是核心的文档坐标：页面顶（`mdcore_page_area` 的 top）不一定是 0，用负的顶部内边距
/// 让最顶上的位置就是页面顶。和视口一样大的 `CAMetalLayer`（`DocumentCanvas`）盖在滚动视图上面、不跟着挪，
/// 核心往里画当前那一屏。（放在内容里跟着挪的话，画布的位置当拍就变、画面晚一拍才到，滚动时字来回抖；滚到的位置
/// 不在整像素上时整块画面还被重采样、发糊。2026-12-14 用户在 Duo 上报。）视图伸到底部安全区里（Home 条下面），
/// 能读的高是去掉那一截的，滚到底时最后一行停在 Home 条上面。点按：链接交给 `onLink`、点得动的行内图交给 `inlineArt`、
/// 代码块右上角露出「拷贝」；长按选字（拖着改选区），松手弹出拷贝 / 全选。比一栏宽的表格、长代码行横着拖就横着滚那一块。
/// 读屏照用处给的各项挂成元素，没给的整篇一个元素。
///
/// 嵌入槽（`slotSource`，见 `MarkdownDocumentSlots`）：槽的 SwiftUI 视图放在滚动视图里、画布下面（画布在那里是透明的），
/// 跟着 UIKit 的滚动走；点按、长按选字让开槽里的触摸，拖动照常滚动。
class MarkdownDocumentView: UIView {
    nonisolated static let defaultGlyphWeight = MarkdownDocumentStyle.defaultGlyphWeight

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
    private let scrollView = UIScrollView()
    private let canvas = DocumentCanvas()
    private let mark = UIView()
    private let codeCopy = DocumentCodeCopyButton()
    private(set) var hasDocument = false
    private var laidOutSize = CGSize.zero
    private var laidOutScale = 0.0
    private var pendingEnd = false
    private var pendingTop = false
    private var pendingReveal: Range<Int>?
    private var pendingHeading: Int?
    private var centeredRange: Range<Int>?
    private var styleIsStale = false
    private var userScrolled = false
    private var isScrollingItself = false
    private var fonts: [UIFont] = []
    private var pageTop: CGFloat = 0
    private var pageHeight: CGFloat = 0
    private var sideways: [mdcore_scrolling_code] = []
    private var sidewaysWindow: ClosedRange<CGFloat>?
    private var sidewaysPan: (id: Int, start: CGFloat)?
    private let sidewaysCoast = DocumentCoast()
    private var documentGeneration = 0
    private var accessibilityCache: (generation: Int, elements: [DocumentAccessibilityElement])?
    private var accessibilityElementsByID: [String: DocumentAccessibilityElement] = [:]
    private let editMenuItems = DocumentEditMenuItems()
    private lazy var editMenu = UIEditMenuInteraction(delegate: editMenuItems)
    /// 这一次长按落在框里、只出了用处的菜单（没开始选字）。
    private var pressShowsMenuOnly = false
    private let slots = MarkdownDocumentSlots()
    /// 槽里放什么；nil = 文档里的槽都答 0 高、不摆视图。
    var slotSource: (any MarkdownDocumentSlotSource)? {
        get { slots.source }
        set { slots.source = newValue }
    }
    /// 在 `rowBoxes` 的某个框里点了一下（不是链接、不是点得动的行内图、没选着字）：给那一段的开头字节。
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
    /// 长按菜单里用处追加的项，按长按落下的那一处字节问（同 Mac 的右键菜单）。落在 `rowBoxes` 的框里（聊天：你说的话那个气泡）
    /// 时只出这几项、不选字（同之前气泡上的长按菜单）；落在框外照常选字，松手时的菜单在「拷贝」「全选」后面追加这几项。
    var menuItems: ((Int) -> [MarkdownMenuItem])?
    /// 可点的框（同 Mac；手机上没有悬停，只接点按）。
    var rowBoxes: (() -> MarkdownRowBoxes?)?

    /// 画成什么样（字号、栏宽、颜色、代码配色）。改了下一次排版时交给核心。
    var style: MarkdownDocumentStyle {
        didSet {
            styleIsStale = true
            setNeedsLayout()
        }
    }

    var glyphWeight: Double {
        get { style.glyphWeight }
        set { if newValue != style.glyphWeight { style.glyphWeight = newValue } }
    }

    var onLink: ((String) -> Void)?
    var onKey: ((String) -> Void)?
    var accessibilityEntries: (() -> [MarkdownAccessibilityEntry])?
    var rowText: ((Int) -> String?)?
    weak var inlineArt: (any MarkdownDocumentInlineArt)? {
        didSet { images.inlineArt = inlineArt }
    }
    final var imageSource: MarkdownImageSource? {
        get { images.source }
        set { images.source = newValue }
    }
    var onNearTop: (() -> Void)?
    var onUserScroll: ((Bool) -> Void)?
    var markedRange: Range<Int>? {
        didSet { placeMark() }
    }
    var markCornerRadius: CGFloat {
        get { mark.layer.cornerRadius }
        set { mark.layer.cornerRadius = newValue }
    }
    /// 拖着滚时键盘怎么收（聊天：跟着手指收下去）。
    var keyboardDismissMode: UIScrollView.KeyboardDismissMode {
        get { scrollView.keyboardDismissMode }
        set { scrollView.keyboardDismissMode = newValue }
    }
    var keepsEndOnGrowth = true
    /// 用户自己滚、停下来时离底边多近还算「在底上」（接着跟、视口变了留在底上）。默认 4（会话记录、Agent）。
    var followTolerance: CGFloat = 4
    /// 用处此刻跟着末尾（没被用户往上翻走）：视口变了、内容变高了也留在底上，哪怕程序、系统的滚动刚把它带离了底边
    /// （键盘收起时系统带着滚上去一截）。
    var isFollowingEnd: () -> Bool = { false }
    /// 手指正拖着：用户接手了，这期间重排不按「跟着末尾」拉回底边（停下时再报 `onUserScroll`）。
    private var isDragging = false
    /// 视图变矮、变高时停在底上的留在底上（聊天开；会话记录照旧）。
    var keepsEndOnResize = false
    var pasteboard: UIPasteboard = .general
    var updateDurations: [Double] = []
    private(set) var firstFrameTime: CFTimeInterval?
    var canvasLayer: MarkdownDocumentMetalLayer { canvas.metalLayer }
    var frameIsCurrent: Bool { renderLoop.hasDrawn(at: scrollY) }
    /// 测试用：开始记每一帧画的位置与上屏时刻。
    func logFrames() -> MarkdownDocumentFrameLog {
        let log = MarkdownDocumentFrameLog()
        canvas.metalLayer.frameLog = log
        renderLoop.frameLog = log
        return log
    }
    var scrollViewForTesting: UIScrollView { scrollView }
    /// 测试用：取走记下的每帧耗时（毫秒）。
    var drawDurationsForTesting: [Double] { renderLoop.takeDrawDurations() }
    /// 核心手里的 Markdown 原文。
    var sourceText: String { core.sourceText }

    init(frame: CGRect, style: MarkdownDocumentStyle) {
        self.style = style
        super.init(frame: frame)
        ctx = mdcore_create(Unmanaged.passUnretained(canvas.metalLayer).toOpaque())
        // 只读：问某一点是哪个字要借光标（`sourceOffset(at:)`），没有焦点核心就不为它展开那里的标记、重排。
        mdcore_set_focused(ctx, false)
        renderLoop = MarkdownDocumentRenderLoop(ctx: ctx)
        images = MarkdownDocumentImages(ctx: ctx)
        renderLoop.didChangeLayout = { [weak self] in self?.layoutChanged() }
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

        scrollView.frame = bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.alwaysBounceVertical = true
        scrollView.delegate = self
        addSubview(scrollView)
        mark.backgroundColor = UIColor(UD.accentSoft)
        mark.layer.cornerRadius = 10
        mark.isHidden = true
        let bar = UIView(frame: CGRect(x: 0, y: 0, width: 3, height: 0))
        bar.backgroundColor = UIColor(UD.accent)
        bar.autoresizingMask = [.flexibleHeight]
        bar.tag = 1
        mark.addSubview(bar)
        mark.clipsToBounds = true
        scrollView.addSubview(mark)
        slots.container = scrollView
        canvas.frame = bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(canvas)
        addSubview(codeCopy)
        codeCopy.onCopy = { [weak self] id in self?.copyCode(id) }

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        scrollView.addGestureRecognizer(tap)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.4
        press.delegate = self
        scrollView.addGestureRecognizer(press)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(pannedSideways(_:)))
        pan.delegate = self
        scrollView.addGestureRecognizer(pan)
        scrollView.panGestureRecognizer.require(toFail: pan)
        addInteraction(editMenu)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) {
            (view: MarkdownDocumentView, _: UITraitCollection) in
            view.appearanceChanged()
        }
        giveStyleToCore()
        isAccessibilityElement = false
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
        let scale = Double(window?.screen.scale ?? traitCollection.displayScale)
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
        return CGSize(width: UIView.noIntrinsicMetric, height: height)
    }

    private func applyFitsContent() {
        scrollView.isScrollEnabled = !fitsContent
        scrollView.alwaysBounceVertical = !fitsContent
        scrollView.showsVerticalScrollIndicator = !fitsContent
        if fitsContent {
            keepsEndOnGrowth = false
            keepsEndOnResize = false
        }
        invalidateIntrinsicContentSize()
    }

    // MARK: 文档

    /// 换上一篇 Markdown，同 Mac（`isNewDocument`：另一份，清掉选区、丢掉读过的图，不停到末尾时回到顶上；
    /// `scrollsToEnd`：排完停到末尾）。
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
            codeCopy.hide()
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

    /// 换掉源码里的一段（`start..<end` 字节换成 `text`）。`announces`：告诉读屏元素表变了（同 Mac）。
    func replace(start: Int, end: Int, with text: String, announces: Bool = true) {
        core.retakePlace(at: scrollY)
        core.replace(start: start, end: end, with: text)
        slots.replace(start: start, end: end, with: text)
        documentGeneration += 1
        if announces { UIAccessibility.post(notification: .layoutChanged, argument: nil) }
        setNeedsDraw()
    }

    /// 读过的图都丢掉、核心重要一遍。
    func forgetImages() {
        images.forgetPictures()
        slots.forgetSizes()
        mdcore_forget_images(ctx)
        setNeedsDraw()
    }

    /// 这几个槽的内容变了：换上新内容，高度变了交给核心重排。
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
        setPage(top: area.top, height: area.height)
        // 用 `contentOffset`：`setContentOffset(_:animated:)` 会掐掉正在走的惯性（往前接一页多半发生在甩上去的途中）。
        isScrollingItself = true
        scrollView.contentOffset = CGPoint(x: 0, y: clamped(wasAtEnd ? pageTop + pageHeight - visibleHeight : top + distance))
        isScrollingItself = false
        setNeedsDraw()
        return distance
    }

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
    /// 测试用：页面高（核心给的）。
    var pageHeightForTesting: CGFloat { pageHeight }
    func liveSlotViewForTesting(_ id: String) -> UIView? { slots.liveViews.first { $0.id == id }?.view }
    func slotSizeForTesting(_ id: String) -> CGSize? { slots.givenSize(id) }
    /// 测试用：这一下触摸（落在这个视图上）点按、长按收不收。
    func documentGesturesReceive(touchOn view: UIView?) -> Bool { !slots.contains(view) }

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

    /// 把第 `index` 个标题滚到视口顶上。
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

    nonisolated private static func headingTarget(_ ctx: UnsafeMutableRawPointer?, index: Int, viewHeight: CGFloat,
                                                         endTrim: Double) -> Double? {
        let core = MarkdownCoreHandle(ctx: ctx, endTrim: endTrim)
        guard let top = core.headingTop(index) else { return nil }
        let page = core.pageArea
        return MarkdownCoreHandle.clamped(top - 8, top: page.top, height: page.height, viewHeight: viewHeight)
    }

    private func recenter() {
        guard let range = centeredRange, hasPageToDraw, laidOutSize != .zero,
              let target = core.revealTarget(range, viewHeight: visibleHeight) else { return }
        updatePageArea()
        guard abs(target - scrollY) > 0.5 else { return }
        scroll(to: target)
        setNeedsDraw()
    }

    private func placeMark() {
        var found: (top: Double, bottom: Double)?
        if let range = markedRange, hasDocument { keepingReader { found = core.place(of: range, shift: &$0) } }
        guard let place = found else {
            mark.isHidden = true
            return
        }
        let width = columnWidth
        let frame = CGRect(x: (bounds.width - width) / 2 - 6, y: place.top - 4, width: width + 12,
                           height: place.bottom - place.top + 8)
        if mark.frame != frame { mark.frame = frame }
        mark.viewWithTag(1)?.frame = CGRect(x: 0, y: 0, width: 3, height: frame.height)
        mark.isHidden = false
    }

    var isAtEnd: Bool {
        guard hasDocument else { return true }
        return scrollY >= pageTop + max(pageHeight, visibleHeight) - visibleHeight - 4
    }

    /// 停在底上：离底不超过 `followTolerance`，或用处正跟着末尾（手指拖着时不算）。
    private var keepsEnd: Bool { isNearEnd || (!isDragging && isFollowingEnd()) }

    /// 离底边不超过 `followTolerance`：用户停在这里算「在底上」，接着跟（控制台带了一下、甩回底部还没停稳）。
    var isNearEnd: Bool {
        guard hasDocument else { return true }
        return scrollY >= pageTop + max(pageHeight, visibleHeight) - visibleHeight - max(followTolerance, 4)
    }

    // MARK: 排版与画帧

    private var scrollY: CGFloat { scrollView.contentOffset.y }
    /// 能读的高：视口去掉底部安全区（Home 条）那一截。画布照整个视口画。
    private var visibleHeight: CGFloat { max(scrollView.bounds.height - bottomInset, 1) }
    private var bottomInset: CGFloat { safeAreaInsets.bottom }
    private var laidOutBottomInset: CGFloat = -1
    private var hasPageToDraw: Bool { hasDocument && window != nil && bounds.width > 0 && bounds.height > 0 }
    private var columnWidth: CGFloat { style.columnWidth(in: bounds.width) }

    private func clamped(_ y: CGFloat) -> CGFloat {
        MarkdownCoreHandle.clamped(y, top: pageTop, height: max(pageHeight, visibleHeight), viewHeight: visibleHeight)
    }

    private func scroll(to y: CGFloat) {
        isScrollingItself = true
        scrollView.setContentOffset(CGPoint(x: 0, y: clamped(y)), animated: false)
        isScrollingItself = false
    }

    private func placeCanvas() {
        if canvas.frame != bounds { canvas.frame = bounds }
    }

    private func setNeedsDraw() {
        guard hasPageToDraw else { return }
        renderLoop.requestFrame(at: scrollY)
    }

    /// 滚动的这一拍当场画、跟着这一轮的事务和滚动一起上屏。交给显示链接的线程画的话，上屏和 UIKit 提交滚动不同拍：
    /// 120Hz 下真机量到掉三分之一的帧、画面时而落后一拍时而两拍（抖）。画一帧不到 1ms，放主线程上不碍事。
    private func drawInStep() {
        guard hasPageToDraw, laidOutSize != .zero else { return setNeedsDraw() }
        let revision = mdcore_layout_revision(ctx)
        renderLoop.frameNow(at: scrollY)
        if mdcore_layout_revision(ctx) != revision { layoutChanged() }
    }

    /// 核心排了没排过的部分（页面高度、位置可能都变了）。
    private func layoutChanged() {
        updatePageArea()
        recenter()
        placeMark()
        refreshSideways(force: true)
        placeSlots()
    }

    /// 页面在核心里的范围给滚动视图：内容坐标就是文档坐标，顶用负的内边距抵掉。
    private func updatePageArea() {
        measureEndTrim()
        let area = core.pageArea
        reportFittingHeight()
        let top = area.top, height = area.height
        guard top != pageTop || height != pageHeight || scrollView.contentSize.width != bounds.width
            || laidOutBottomInset != bottomInset else { return }
        let wasAtEnd = keepsEndOnGrowth && hasDocument && laidOutSize != .zero && keepsEnd
        setPage(top: top, height: height)
        placeMark()
        // 停在底上（或用处正跟着末尾）的留在底上：差一点（2pt）也补，原来只在超出 `isAtEnd` 的 4pt 时才补。
        if wasAtEnd, abs(scrollY - (top + max(height, visibleHeight) - visibleHeight)) > 0.5 {
            scroll(to: top + height - visibleHeight)
            setNeedsDraw()
        }
    }

    private func setPage(top: Double, height: Double) {
        pageTop = top
        pageHeight = height
        laidOutBottomInset = bottomInset
        isScrollingItself = true
        scrollView.contentInset = UIEdgeInsets(top: -top, left: 0, bottom: 0, right: 0)
        scrollView.verticalScrollIndicatorInsets.bottom = bottomInset
        scrollView.contentSize = CGSize(width: bounds.width,
                                        height: top + max(height + bottomInset, scrollView.bounds.height, 1))
        isScrollingItself = false
        placeCanvas()
    }

    private func relayout(force: Bool = false) {
        if force { laidOutSize = .zero }
        if styleIsStale {
            styleIsStale = false
            giveStyleToCore()
            laidOutSize = .zero
        }
        guard hasPageToDraw else { return }
        let scale = Double(window?.screen.scale ?? traitCollection.displayScale)
        guard bounds.size != laidOutSize || scale != laidOutScale else { return }
        // 视口变矮、变高时停在底上的留在底上（同 Mac）。按变之前的视口高判。
        let keepsEnd = keepsEndOnResize && keepsEndOnGrowth && laidOutSize != .zero
            && (scrollY >= pageTop + max(pageHeight, laidOutSize.height) - laidOutSize.height - max(followTolerance, 4)
                || (!isDragging && isFollowingEnd()))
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
            if let reveal, let target = core.revealTarget(reveal, viewHeight: viewHeight) { return target }
            if let heading, let target = Self.headingTarget(ctx, index: heading, viewHeight: viewHeight, endTrim: endTrim) { return target }
            if toEnd { mdcore_layout_end(ctx) }
            let page = core.pageArea
            let target = toEnd ? page.top + page.height : toTop ? page.top : offset
            return MarkdownCoreHandle.clamped(target, top: page.top, height: page.height, viewHeight: viewHeight)
        }
        placeMark()
        refreshSideways(force: true)
        placeSlots()
    }

    private func drawNow(before: (() -> Double?)? = nil) {
        guard hasPageToDraw else { return }
        mdcore_note_scroll(ctx, scrollY)
        let drawn = renderLoop.frameNow(at: scrollY, before: before)
        if firstFrameTime == nil { firstFrameTime = CACurrentMediaTime() }
        updatePageArea()
        if abs(drawn - scrollY) > 0.01 {
            scroll(to: drawn)
            if abs(drawn - scrollY) > 0.5 { setNeedsDraw() }
        }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updatePageArea()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeCanvas()
        relayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            relayout()
        } else {
            renderLoop.releaseDrawables()
        }
    }

    private func appearanceChanged() {
        styleIsStale = true
        images.forgetArt()
        mdcore_forget_images(ctx)
        laidOutSize = .zero
        setNeedsLayout()
    }

    // MARK: 横着滚

    private func refreshSideways(force: Bool = false) {
        guard hasDocument, laidOutSize != .zero else {
            sideways = []
            sidewaysWindow = nil
            return
        }
        let viewHeight = visibleHeight
        if !force, let window = sidewaysWindow, window.contains(scrollY), window.contains(scrollY + viewHeight) { return }
        let top = scrollY - viewHeight, bottom = scrollY + viewHeight * 2
        sideways = core.scrollingCodes(top: top, bottom: bottom)
        sidewaysWindow = top...bottom
    }

    private func sidewaysBlock(at point: CGPoint) -> mdcore_scrolling_code? {
        sideways.first { block in
            block.most_x > 0.5 && point.y >= block.y && point.y < block.y + block.height
                && point.x >= block.x && point.x < block.x + block.width
        }
    }

    private func scrollSideways(id: Int, to: CGFloat) {
        guard let index = sideways.firstIndex(where: { $0.id == id }) else { return }
        let target = min(max(to, 0), CGFloat(sideways[index].most_x))
        guard abs(target - CGFloat(sideways[index].scroll_x)) > 0.01 else { return }
        guard mdcore_code_scroll_to(ctx, id, Double(target)) else { return }
        sideways[index].scroll_x = Double(target)
        drawInStep()
    }

    @objc private func pannedSideways(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            sidewaysCoast.stop()
            let point = gesture.location(in: scrollView)
            sidewaysPan = sidewaysBlock(at: point).map { ($0.id, CGFloat($0.scroll_x)) }
        case .changed:
            guard let pan = sidewaysPan else { return }
            scrollSideways(id: pan.id, to: pan.start - gesture.translation(in: scrollView).x)
        case .ended:
            // 松手照速度滑一段，减速同 `UIScrollView` 的默认值（之前松手就停，用户嫌卡）。
            if let pan = sidewaysPan {
                let id = pan.id
                sidewaysCoast.start(velocity: -gesture.velocity(in: scrollView).x) { [weak self] step in
                    guard let self, let block = sideways.first(where: { $0.id == id }) else { return false }
                    let from = CGFloat(block.scroll_x)
                    scrollSideways(id: id, to: from + step)
                    let now = sideways.first(where: { $0.id == id }).map { CGFloat($0.scroll_x) } ?? from
                    return abs(now - from) > 0.01
                }
            }
            sidewaysPan = nil
        default:
            sidewaysPan = nil
        }
    }

    // MARK: 图

    /// 答核心要的图（行内图当场画；没有悬停，可展开的行收着时箭头一直画着，点按的样子）。
    private func answerImageRequests() {
        guard hasDocument else { return }
        if images.answer(columnWidth: columnWidth, appearance: traitCollection, hovered: { _ in true }) {
            updatePageArea()
        }
        setNeedsDraw()
    }

    /// 这一点上点得动的行内图的地址。
    private func pressableArt(at point: CGPoint) -> String? {
        guard hasDocument, let inlineArt, let address = core.imageAddress(at: point),
              inlineArt.owns(address), inlineArt.isPressable(address) else { return nil }
        return address
    }

    private func link(at point: CGPoint) -> String? {
        guard hasDocument else { return nil }
        return core.link(at: point)
    }

    // MARK: 点按、长按选字

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        tapped(at: gesture.location(in: scrollView))
    }

    private func tapped(at point: CGPoint) {
        if mdcore_has_selection(ctx) {
            mdcore_select_none(ctx)
            editMenu.dismissMenu()
            setNeedsDraw()
            return
        }
        if let link = link(at: point) {
            onLink?(link)
        } else if let art = pressableArt(at: point) {
            inlineArt?.press(art)
        } else {
            showCodeCopy(at: point)
            if let onBoxClick, let range = boxRange(at: point) { onBoxClick(range.lowerBound) }
        }
    }

    /// 框变了（同 Mac 的接口；这边每次点按现要，不用记）。
    func refreshRowBoxes() {}

    /// 这一点落在 `rowBoxes` 的哪个框里（框按那一段在一栏里的上下算；前后两段也看一眼，框可以比那一段高）。
    /// 二分时排到了上面没排过的部分：画面留在原处，按挪过的位置再找（同 Mac）。
    private func boxRange(at point: CGPoint) -> Range<Int>? {
        var point = point
        for _ in 0..<4 {
            var found: Range<Int>?
            let distance = keepingReader { found = boxRange(at: point, shift: &$0) }
            if distance == 0 { return found }
            point.y += distance
        }
        return nil
    }

    private func boxRange(at point: CGPoint, shift: inout MarkdownReaderShift) -> Range<Int>? {
        guard hasDocument, !mdcore_has_selection(ctx), let boxes = rowBoxes?(), !boxes.boxes.isEmpty else { return nil }
        let width = style.columnWidth(in: bounds.width)
        let left = (bounds.width - width) / 2
        func band(_ index: Int) -> (top: Double, bottom: Double)? { core.place(of: boxes.boxes[index].range, shift: &shift) }
        var low = 0, high = boxes.boxes.count - 1, near = 0
        while low <= high {
            let mid = (low + high) / 2
            guard let place = band(mid) else { return nil }
            near = mid
            if point.y < place.top { high = mid - 1 } else if point.y > place.bottom { low = mid + 1 } else { break }
        }
        for index in max(near - 1, 0)...min(near + 1, boxes.boxes.count - 1) {
            guard let place = band(index) else { continue }
            let band = CGRect(x: left, y: place.top, width: width, height: place.bottom - place.top)
            if boxes.boxes[index].frame(band).contains(point) { return boxes.boxes[index].range }
        }
        return nil
    }

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: scrollView)
        switch gesture.state {
        case .began:
            becomeFirstResponder()
            editMenu.dismissMenu()
            let menu = pressMenu(at: point)
            editMenuItems.extras = menu.extras
            editMenuItems.replacesSuggested = menu.only
            pressShowsMenuOnly = menu.only
            UISelectionFeedbackGenerator().selectionChanged()
            if menu.only {
                editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil,
                                                                       sourcePoint: gesture.location(in: self)))
                return
            }
            mdcore_mouse(ctx, point.x, point.y, 2)
            setNeedsDraw()
        case .changed:
            guard !pressShowsMenuOnly else { return }
            mdcore_mouse(ctx, point.x, point.y, 1)
            setNeedsDraw()
        case .ended:
            guard !pressShowsMenuOnly, mdcore_has_selection(ctx) else { return }
            var x = 0.0, y = 0.0, width = 0.0, height = 0.0
            let anchor = mdcore_selection_bounds(ctx, &x, &y, &width, &height)
                ? scrollView.convert(CGPoint(x: x + width / 2, y: y), to: self) : gesture.location(in: self)
            editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: anchor))
        default:
            break
        }
    }

    /// 长按落在 `point`（页面坐标）时用处追加的菜单项，和是不是只出这几项（落在框里）。
    private func pressMenu(at point: CGPoint) -> (extras: [MarkdownMenuItem], only: Bool) {
        guard let menuItems else { return ([], false) }
        if let range = boxRange(at: point) {
            let extras = menuItems(range.lowerBound)
            if !extras.isEmpty { return (extras, true) }
        }
        guard let offset = sourceOffset(at: point) else { return ([], false) }
        // 框外落在有框的那一段上（气泡左边的空白）：那一段的菜单在框上，这里不追加。
        if let boxes = rowBoxes?(), boxes.boxes.contains(where: { $0.range.contains(offset) }) { return ([], false) }
        return (menuItems(offset), false)
    }

    /// 离 `point` 最近的字在源码里的字节（有选区时问不了）。
    private func sourceOffset(at point: CGPoint) -> Int? {
        guard hasDocument, !mdcore_has_selection(ctx), mdcore_caret_set(ctx, point.x, point.y) else { return nil }
        let offset = mdcore_caret_offset(ctx)
        mdcore_caret_clear(ctx)
        return offset >= 0 ? offset : nil
    }

    /// 测试用：在 `point`（页面坐标）点一下（同点按手势）。
    func tapForTesting(at point: CGPoint) { tapped(at: point) }

    /// 测试用：从 `start` 按住拖到 `end`（页面坐标）选字，同长按后拖动。
    func dragSelectForTesting(from start: CGPoint, to end: CGPoint) {
        mdcore_mouse(ctx, start.x, start.y, 2)
        mdcore_mouse(ctx, end.x, end.y, 1)
        setNeedsDraw()
    }

    /// 测试用：一段字所在那几块在页面上的那一条（一栏宽）。
    func pageRectForTesting(ofText text: String) -> CGRect? {
        let source = sourceText
        guard let found = source.range(of: text) else { return nil }
        let start = source.utf8.distance(from: source.startIndex, to: found.lowerBound)
        guard let place = core.place(of: start..<start + text.utf8.count) else { return nil }
        let width = style.columnWidth(in: bounds.width)
        return CGRect(x: (bounds.width - width) / 2, y: place.top, width: width, height: place.bottom - place.top)
    }

    /// 测试用：在 `point`（页面坐标）长按会出的用处的菜单项，和是不是只出这几项。手势合成不了，走同一段判断。
    func pressMenuForTesting(at point: CGPoint) -> (titles: [String], only: Bool, run: (String) -> Void) {
        let menu = pressMenu(at: point)
        return (menu.extras.map(\.title), menu.only, { title in menu.extras.first { $0.title == title }?.action() })
    }

    override var canBecomeFirstResponder: Bool { true }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)): selectedText != nil
        case #selector(selectAll(_:)): hasDocument
        default: false
        }
    }

    var selectedText: String? {
        guard hasDocument else { return nil }
        return core.selectedText
    }

    override func copy(_ sender: Any?) {
        guard let text = selectedText else { return }
        pasteboard.string = text
    }

    override func selectAll(_ sender: Any?) {
        guard hasDocument else { return }
        mdcore_select_all(ctx)
        setNeedsDraw()
        editMenuItems.extras = []
        editMenuItems.replacesSuggested = false
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil,
                                                               sourcePoint: CGPoint(x: bounds.midX, y: bounds.minY + 40)))
    }

    // MARK: 代码块的拷贝按钮

    /// 点在代码块上：卡片右上角露出「拷贝」（手机上没有悬停）；点在别处收起来。
    private func showCodeCopy(at point: CGPoint) {
        var block = mdcore_code_block()
        guard hasDocument, mdcore_code_block_at(ctx, point.x, point.y, &block) == 1 else {
            codeCopy.hide()
            return
        }
        // 按钮盖在画布上面（自己的坐标），滚动时收起，所以按当时的位置摆一次就行。
        let size = codeCopy.intrinsicContentSize
        codeCopy.show(id: block.id, frame: CGRect(x: block.x + block.width - size.width - 8, y: block.y + 6 - scrollY,
                                                  width: size.width, height: size.height))
    }

    private func copyCode(_ id: Int) {
        guard let text = core.codeText(id) else { return }
        pasteboard.string = text.trimmingCharacters(in: .newlines)
        UIAccessibility.post(notification: .announcement, argument: String(localized: "已拷贝代码"))
    }

    // MARK: 样式

    private func giveStyleToCore() {
        fonts = style.apply(to: ctx, appearance: traitCollection)
    }

    // MARK: 读屏

    override var accessibilityElements: [Any]? {
        get { mergedAccessibilityElements() }
        set {}
    }

    /// 读屏的元素：文档的各项，建好的槽按它在文档里的位置插在中间。
    private func mergedAccessibilityElements() -> [Any] {
        let elements = documentAccessibilityElements()
        let slotViews = slots.liveViews
        guard !slotViews.isEmpty else { return elements }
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
        return merged + pending.map(\.view)
    }

    private func documentAccessibilityElements() -> [DocumentAccessibilityElement] {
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
            next[entry.id] = element
            return element
        }
        accessibilityElementsByID = next
        accessibilityCache = (documentGeneration, elements)
        return elements
    }

    /// 源码里这一段在屏幕上的位置；空的范围是整篇，框是视口。
    fileprivate func accessibilityScreenFrame(of range: Range<Int>) -> CGRect {
        guard hasDocument else { return .zero }
        if range.isEmpty { return UIAccessibility.convertToScreenCoordinates(bounds, in: self) }
        var found: (top: Double, bottom: Double)?
        keepingReader { found = core.place(of: range, shift: &$0) }
        guard let place = found else { return .zero }
        updatePageArea()
        let width = columnWidth
        let rect = CGRect(x: (bounds.width - width) / 2, y: place.top, width: width, height: max(place.bottom - place.top, 1))
        // 先换到自己的坐标再换到屏幕：`convertToScreenCoordinates` 不减滚动视图的 bounds 原点（滚到的位置）。
        return UIAccessibility.convertToScreenCoordinates(scrollView.convert(rect, to: self), in: self)
    }

    /// 读屏移到了这一项：不在视口里就滚过去。
    fileprivate func accessibilityFocused(_ range: Range<Int>) {
        guard hasDocument, !range.isEmpty, let place = core.place(of: range) else { return }
        if place.top < scrollY || place.bottom > scrollY + visibleHeight { reveal(range) }
    }

    /// 测试用：给读屏的子元素。
    var accessibilityChildrenForTesting: [Any] { mergedAccessibilityElements() }
}

extension MarkdownDocumentView: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        placeCanvas()
        mdcore_note_scroll(ctx, scrollY)
        if isScrollingItself { setNeedsDraw() } else { drawInStep() }
        if userScrolled, hasDocument, scrollY - pageTop < 600 { onNearTop?() }
        refreshSideways()
        updateLiveSlots(scrolled: true)
        codeCopy.hide()
        if hasDocument, !isScrollingItself, scrollView.isTracking || scrollView.isDecelerating {
            onUserScroll?(isNearEnd)
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        userScrolled = true
        isDragging = true
        centeredRange = nil
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        isDragging = false
        guard !decelerate else { return }
        reportVisibleRange()
        if hasDocument { onUserScroll?(isNearEnd) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        reportVisibleRange()
        if hasDocument { onUserScroll?(isNearEnd) }
    }
}

/// 编辑菜单的内容：长按落在框里只放用处的项，选了字时在系统的「拷贝」「全选」后面追加用处的项。
private final class DocumentEditMenuItems: NSObject, UIEditMenuInteractionDelegate {
    var extras: [MarkdownMenuItem] = []
    var replacesSuggested = false

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        let actions = extras.map { item in UIAction(title: item.title) { _ in item.action() } }
        if replacesSuggested { return UIMenu(children: actions) }
        guard !actions.isEmpty else { return UIMenu(children: suggestedActions) }
        return UIMenu(children: suggestedActions + [UIMenu(options: .displayInline, children: actions)])
    }
}

extension MarkdownDocumentView: UIGestureRecognizerDelegate {
    /// 点按、长按选字不收落在槽里的触摸（槽里的按钮自己处理）；拖动照常交给滚动视图。
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gesture is UITapGestureRecognizer || gesture is UILongPressGestureRecognizer else { return true }
        return !slots.contains(touch.view)
    }

    /// 横着拖、落在比一栏宽的块上才横着滚；竖着拖照旧交给滚动视图。
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer, pan !== scrollView.panGestureRecognizer else {
            return super.gestureRecognizerShouldBegin(gesture)
        }
        let velocity = pan.velocity(in: scrollView)
        return abs(velocity.x) > abs(velocity.y) && sidewaysBlock(at: pan.location(in: scrollView)) != nil
    }
}

/// 松手后的惯性：每一拍按速度挪一段，速度照 `UIScrollView.DecelerationRate.normal`（每毫秒 0.998）衰减；
/// `step` 返回 false（到头了）或速度够小就停。
private final class DocumentCoast: NSObject {
    private var link: CADisplayLink?
    private var velocity: CGFloat = 0
    private var last: CFTimeInterval = 0
    private var step: ((CGFloat) -> Bool)?

    func start(velocity: CGFloat, step: @escaping (CGFloat) -> Bool) {
        stop()
        guard abs(velocity) > 60 else { return }
        self.velocity = velocity
        self.step = step
        last = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        step = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let elapsed = min(max(now - last, 0), 0.05)
        last = now
        let distance = velocity * CGFloat(elapsed)
        velocity *= pow(0.998, CGFloat(elapsed * 1000))
        guard abs(velocity) > 20, step?(distance) == true else {
            stop()
            return
        }
    }
}

/// 画布：和视口一样大的 `CAMetalLayer`，核心往里画当前那一屏。不接触摸（交给滚动视图）。
private final class DocumentCanvas: UIView {
    override class var layerClass: AnyClass { MarkdownDocumentMetalLayer.self }

    var metalLayer: MarkdownDocumentMetalLayer {
        // swiftlint:disable:next force_cast
        layer as! MarkdownDocumentMetalLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        if MarkdownDocumentMetalLayer.readableForTests {
            metalLayer.framebufferOnly = false
            metalLayer.keepsLastDrawable = true
        }
        metalLayer.maximumDrawableCount = 3
        metalLayer.isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 代码块右上角的「拷贝」：点一下拷贝这一块，变成「已拷贝」一会儿。
private final class DocumentCodeCopyButton: UIButton {
    var onCopy: ((Int) -> Void)?
    private var id = 0
    private var resetTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        layer.cornerRadius = 6
        addAction(UIAction { [weak self] _ in self?.press() }, for: .touchUpInside)
        refresh(copied: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(id: Int, frame: CGRect) {
        if self.id != id { refresh(copied: false) }
        self.id = id
        self.frame = frame
        isHidden = false
    }

    func hide() { isHidden = true }

    private func press() {
        onCopy?(id)
        refresh(copied: true)
        resetTask?.cancel()
        resetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.refresh(copied: false)
        }
    }

    private func refresh(copied: Bool) {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: copied ? "checkmark" : "doc.on.doc",
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        configuration.imagePadding = 4
        configuration.title = copied ? String(localized: "已拷贝") : String(localized: "拷贝")
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.systemFont(ofSize: 12, weight: .medium)
            return attributes
        }
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
        configuration.baseForegroundColor = copied ? UIColor(UD.success) : UIColor(UD.text2)
        configuration.background.backgroundColor = UIColor(UD.card)
        configuration.background.strokeColor = UIColor(UD.border)
        configuration.background.strokeWidth = 1
        configuration.background.cornerRadius = 6
        self.configuration = configuration
        accessibilityLabel = copied ? String(localized: "已拷贝代码") : String(localized: "拷贝代码")
        invalidateIntrinsicContentSize()
    }
}

/// 读屏的一项：一段字、一个按钮、一个展开三角（按下去展开 / 收起）。位置按它在源码里那一段现算。
private final class DocumentAccessibilityElement: UIAccessibilityElement {
    private weak var owner: MarkdownDocumentView?

    var entry: MarkdownAccessibilityEntry? {
        didSet {
            guard let entry, entry != oldValue else { return }
            switch entry.role {
            case .text, .note:
                // 谁说的（「你」）放在标签里、话放在值里，读屏先念谁说的。
                accessibilityLabel = entry.label.isEmpty ? entry.text : entry.label
                accessibilityTraits = .staticText
                accessibilityValue = entry.label.isEmpty ? nil : entry.text
            case .button:
                accessibilityLabel = entry.text
                accessibilityTraits = .button
                accessibilityValue = nil
            case .disclosure(let isOpen):
                accessibilityLabel = entry.text
                accessibilityTraits = .button
                accessibilityValue = isOpen ? String(localized: "已展开") : nil
            }
            accessibilityHint = entry.hint.isEmpty ? nil : entry.hint
            accessibilityCustomActions = entry.actions.isEmpty ? nil : entry.actions.map { action in
                UIAccessibilityCustomAction(name: action.name) { [weak self] _ in
                    guard let owner = self?.owner else { return false }
                    owner.onKey?(action.key)
                    return true
                }
            }
        }
    }

    init(owner: MarkdownDocumentView) {
        self.owner = owner
        super.init(accessibilityContainer: owner)
    }

    override var accessibilityFrame: CGRect {
        get {
            guard let range = entry?.range, let owner else { return .zero }
            return owner.accessibilityScreenFrame(of: range)
        }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        guard let key = entry?.key, let owner else { return false }
        owner.onKey?(key)
        return true
    }

    override func accessibilityElementDidBecomeFocused() {
        guard let range = entry?.range else { return }
        owner?.accessibilityFocused(range)
    }
}

extension MarkdownDocumentStyle {
    /// 文件预览（文件标签、控制台的附件）：正文跟着「文字大小」（默认 17），两边留 16，标题照写文档的比例（核心自己的）；
    /// 底色、正文颜色取 `M` 的（同之前的预览与文件标签的底）。
    static var preview: MarkdownDocumentStyle {
        MarkdownDocumentStyle(
            bodySize: .dynamicType, pagePadding: 16,
            colors: Colors(text: UIColor(M.text), secondary: UIColor(M.text2), link: UIColor(M.accent),
                           codeBackground: UIColor(M.panelHi), codeBorder: UIColor(M.border), codeBlock: UIColor(M.inputBg),
                           rule: UIColor(M.divider), quoteBar: .tertiaryLabel,
                           selection: UIColor.tintColor.withAlphaComponent(0.25), selectionEdge: .tintColor,
                           find: UIColor.systemYellow.withAlphaComponent(0.45), bubble: UIColor(M.surface),
                           surface: UIColor(M.surface)))
    }
}
