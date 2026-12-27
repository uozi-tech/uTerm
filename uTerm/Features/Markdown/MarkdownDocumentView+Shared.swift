import MarkdownCore
import SwiftUI

/// 排版之前记下的：下一次排版完滚到哪。只记一处，命中那一段比标题要紧，标题比末尾要紧。
nonisolated enum MarkdownPendingScroll: Equatable {
    case top
    case end
    /// 回到上次离开时的地方（同一份文档、宽没变过的才准）。
    case offset(CGFloat)
    /// 第几个标题，滚到顶上。
    case heading(Int)
    /// 源码里这一段，滚到视口中间。
    case reveal(Range<Int>)

    fileprivate var isReveal: Bool {
        if case .reveal = self { return true }
        return false
    }

    fileprivate var rank: Int {
        switch self {
        case .top: 0
        case .end, .offset: 1
        case .heading: 2
        case .reveal: 3
        }
    }
}

// 两端的宿主（Mac 是 `NSView`、iOS 是 `UIView`，各一个同名的 `MarkdownDocumentView`）一样的那些：换文档、排版、滚到某处、
// 摆槽、可点的框、量高。存的属性和平台自己的（滚动视图、鼠标与触摸、滚动时跟不跟末尾）在各自的类里；这里用到的几样
// 因此不是 private，别处不要碰。

// MARK: 文档

extension MarkdownDocumentView {
    /// 换上一篇 Markdown。同一份文档的新文字（接上了新消息、往前加了一页、编辑那一面改了字）核心只重排变了的块、
    /// 留住读者的位置和选区；`isNewDocument` 是另一份：清掉选区、丢掉读过的图，不停到末尾时回到顶上。
    /// `scrollsToEnd`：排完停到末尾。
    /// `keeping`：前面接了内容，原来的这个字节（接之前的第一行）起都没变。正停在页面最顶上时核心的约定是「顶还是顶」，
    /// 会跳到接上来的那一页的开头；给了它就按这一行把画面留在原处。
    func setMarkdown(_ markdown: String, isNewDocument: Bool, scrollsToEnd: Bool, keeping: Int? = nil) {
        if !isNewDocument, centeredRange != nil || pendingScroll?.isReveal == true {
            // 同一篇换了内容（前面接了一页）：放在中间的那一段、要滚到的那一段按字节记的，跟着挪过去。
            let old = sourceText
            centeredRange = centeredRange.flatMap { MarkdownCoreHandle.remap($0, from: old, to: markdown) }
            if case .reveal(let range) = pendingScroll {
                pendingScroll = MarkdownCoreHandle.remap(range, from: old, to: markdown).map { .reveal($0) }
            }
        }
        core.retakePlace(at: scrollY)
        if let keeping, !isNewDocument, !scrollsToEnd, laidOutSize != .zero,
           let first = core.place(of: keeping..<keeping + 1), first.top >= scrollY, first.top < scrollY + visibleHeight {
            mdcore_note_scroll(ctx, first.top + 1)
        }
        core.setMarkdown(markdown)
        sourceLength = markdown.utf8.count
        fittedHeights = [:]
        slots.reset(source: markdown)
        if isNewDocument {
            mdcore_select_none(ctx)
            images.forgetPictures()
            firstFrameTime = nil
            userScrolled = false
            centeredRange = nil
            pendingScroll = .top
            hideCodeCopy()
        }
        hasDocument = true
        documentGeneration += 1
        if scrollsToEnd { scrollWhenLaidOut(.end) }
        relayout(force: true)
        placeSlots()
        reportFittingHeight()
    }

    /// 换掉源码里的一段（`start..<end` 字节换成 `text`）。`announces`：告诉读屏元素表变了（展开一行多出来几项）；
    /// 流式时每 50 ms 换一次末尾，不必每次都叫读屏重读。
    func replace(start: Int, end: Int, with text: String, announces: Bool = true) {
        images.prepareArt(in: text, scale: pixelScale, appearance: styleAppearance, hovered: isArtHovered)
        core.retakePlace(at: scrollY)
        core.replace(start: start, end: end, with: text)
        sourceLength += text.utf8.count - (end - start)
        fittedHeights = [:]
        slots.replace(start: start, end: end, with: text)
        documentGeneration += 1
        if announces { announceLayoutChange() }
        setNeedsDraw()
    }

    /// 读过的图都丢掉、核心重要一遍（图片来源换了地方：同一份文档换了所在目录）。
    func forgetImages() {
        images.forgetPictures()
        slots.forgetSizes()
        mdcore_forget_images(ctx)
        setNeedsDraw()
    }

    /// 核心手里的 Markdown 原文。
    var sourceText: String { core.sourceText }

    /// 选中的字（照页面上显示的样子，不是 Markdown 源码）。
    var selectedText: String? { hasDocument ? core.selectedText : nil }

    /// 页面上有选中的字。
    var hasSelection: Bool { hasDocument && mdcore_has_selection(ctx) }

    /// 文档里的全部标题（`MarkdownOutline` 从里面挑大纲）。
    var headings: [MarkdownCoreHandle.Heading] { hasDocument ? core.headings() : [] }

    func link(at point: CGPoint) -> String? { hasDocument ? core.link(at: point) : nil }

    /// 这一点上是一张点得动的行内图的话给出它的地址。
    func pressableArt(at point: CGPoint) -> String? {
        guard hasDocument, let inlineArt, let address = core.imageAddress(at: point),
              inlineArt.owns(address), inlineArt.isPressable(address) else { return nil }
        return address
    }
}

// MARK: 核心与样式

extension MarkdownDocumentView {
    /// 核心的渲染器、画帧循环、图、槽接上宿主（建视图时一次）。
    func connectCore() {
        // 只读：问某一点是哪个字要借光标（`MarkdownCoreHandle.nearestOffset(to:)`），没有焦点核心就不为它展开那里的标记、重排。
        mdcore_set_focused(ctx, false)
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
            self?.scheduleHeldReveal()
        }
        slots.layOut = { [weak self] range in
            guard let self, laidOutSize != .zero else { return }
            keepingReader { _ = self.core.place(of: range, shift: &$0) }
        }
        slots.catchUp = { [weak self] in
            guard let self else { return false }
            return images.redrawNextStaleArt(scale: pixelScale, appearance: styleAppearance, hovered: isArtHovered)
        }
        slots.didSettle = { [weak self] in
            guard let self else { return }
            updatePageArea()
            placeSlots()
            setNeedsDraw()
        }
        giveStyleToCore()
    }

    /// 正文现在多大（iOS 跟着「文字大小」）。
    var bodySize: CGFloat { style.bodySize(in: styleAppearance) }

    /// 一栏的宽（同 `MarkdownDocumentStyle.columnWidth(in:)`）。
    var columnWidth: CGFloat { style.columnWidth(in: bounds.width) }

    /// 按现在的外观把 `style` 交给核心。核心画字不做字体平滑，是有意的（用户嫌平滑太粗）。
    private func giveStyleToCore() {
        styleIsStale = false
        fittedHeights = [:]
        fonts = style.apply(to: ctx, appearance: styleAppearance)
    }

    /// 量一次页面最后要裁多少（`trimsLastBlock`；主线程上、排版变了之后。核心正在画帧时问不到，留着上一次的）。
    func measureEndTrim() {
        let raw = MarkdownCoreHandle(ctx: ctx)
        guard trimsLastBlock, hasDocument, sourceLength > 0,
              let last = raw.place(of: sourceLength - 1 ..< sourceLength) else { return }
        let area = raw.pageArea
        endTrim = max(area.top + area.height - last.top, 0)
    }
}

// MARK: 按内容定高

extension MarkdownDocumentView {
    /// 这个宽下整篇的高（排完全部的块，不是估的）。字、样式没变的记着：SwiftUI 一次排版拿几个宽来回问，每问一次
    /// 核心都要按那个宽整篇重排。
    func fittingHeight(width: CGFloat) -> CGFloat {
        guard hasDocument, width > 0 else { return 0 }
        if styleIsStale { giveStyleToCore() }
        let scale = pixelScale
        if fittedScale != scale { fittedHeights = [:] }
        fittedScale = scale
        if let known = fittedHeights[width] {
            reportedFittingHeight = known
            return known
        }
        let viewHeight = Double(max(bounds.height, 1))
        let height = renderLoop.withCore { [ctx, sourceLength] () -> Double in
            mdcore_resize(ctx, Double(width), viewHeight, scale)
            let core = MarkdownCoreHandle(ctx: ctx)
            _ = core.place(of: 0..<sourceLength)
            return core.pageArea.height
        }
        // 核心现在按量的这个宽排着：按真的尺寸再给一遍（SwiftUI 量完宽没变的话，没人会再叫排版）。
        laidOutSize = .zero
        setNeedsLayout()
        let fitted = ceil(height)
        fittedHeights[width] = fitted
        reportedFittingHeight = fitted
        return fitted
    }

    /// 页面高和报出去的不一样了（图读出来了、槽变高了）：记着的不作数，叫外面重量。
    func reportFittingHeight() {
        guard fitsContent, hasDocument, laidOutSize != .zero else { return }
        let height = ceil(core.pageArea.height)
        guard (fittedHeights[laidOutSize.width] ?? reportedFittingHeight).map({ abs($0 - height) > 0.5 }) ?? true else { return }
        fittedHeights = [:]
        reportedFittingHeight = height
        invalidateIntrinsicContentSize()
        onFittingHeightChange?()
    }
}

// MARK: 排版与画帧

extension MarkdownDocumentView {
    var hasPageToDraw: Bool { hasDocument && window != nil && bounds.width > 0 && bounds.height > 0 }

    func setNeedsDraw() {
        guard hasPageToDraw else { return }
        renderLoop.requestFrame(at: scrollY)
    }

    /// 把尺寸给核心、画一帧。同一个尺寸不重复给。
    func relayout(force: Bool = false) {
        if force { laidOutSize = .zero }
        if styleIsStale {
            giveStyleToCore()
            laidOutSize = .zero
        }
        guard hasPageToDraw else { return }
        let scale = pixelScale
        guard bounds.size != laidOutSize || scale != laidOutScale else { return }
        // 视口变矮、变高时停在底上的留在底上（聊天：输入区上面多了一条排队的、输入框长高了）。按变之前的视口高判。
        let keepsEnd = keepsEndOnResize && keepsEndOnGrowth && laidOutSize != .zero && wasAtEnd(viewHeight: laidOutSize.height)
        let isNewLayout = laidOutSize == .zero
        laidOutSize = bounds.size
        laidOutScale = scale
        // 栏宽变了：跟着它走的尺寸先算好，核心按新宽排完马上交给它，字和槽在同一帧里换到新的位置。
        let refitted = images.artColumnWidth != 0 && images.artColumnWidth != columnWidth
            ? images.refit(columnWidth: columnWidth, scale: scale, appearance: styleAppearance, hovered: isArtHovered) : []
        let size = bounds.size, offset = scrollY, viewHeight = visibleHeight, inset = topInset
        let readable = max(viewHeight - inset, 1)
        // 滚到中间的那一段（搜索命中）换了文档还留在中间：往后读了一页，之前底下没几行、放不到中间的这时放得到了。
        let target = pendingScroll ?? (keepsEnd ? .end : isNewLayout ? centeredRange.map { .reveal($0) } : nil)
        pendingScroll = nil
        isRelayingOut = true
        let layOut = { [self] () -> Double? in
            mdcore_resize(ctx, size.width, size.height, scale)
            images.give(refitted)
            let core = core
            // 核心按露出来的那一截（`readableHeight`）算位置，给出的顶再往上让出盖住的那一截。
            switch target {
            case .reveal(let range):
                if let y = core.layOutReveal(range, sourceLength: sourceLength, viewHeight: readable) { return y - inset }
            case .heading(let index):
                if let y = core.headingTarget(index, viewHeight: readable) { return y - inset }
            case .end:
                return core.endTarget(viewHeight: readable) - inset
            case .offset(let y):
                // 先排到底，页面的高才是准的。
                _ = core.endTarget(viewHeight: readable)
                let page = core.pageArea
                return MarkdownCoreHandle.clamped(y, top: page.top - inset, height: page.height + inset, viewHeight: viewHeight)
            case .top, nil:
                break
            }
            let page = core.pageArea
            return MarkdownCoreHandle.clamped(target == .top ? page.top - inset : offset, top: page.top - inset,
                                              height: page.height + inset, viewHeight: viewHeight)
        }
        if isNewLayout { prepareView(layingOut: layOut) }
        drawNow(before: layOut)
        placeMark()
        refreshSideways(force: true)
        isRelayingOut = false
        placeSlots()
        revealHeldArea()
        if !slots.waitingForWidth.isEmpty { measureSlotsAhead(slots.waitingForWidth) }
    }

    /// 马上要换到没排过的一屏（刚换上文档、跳到末尾、跳到某一段）：画之前把那一屏排好，答完核心要的尺寸（行内图、槽），
    /// 露着的行内图画好，上屏的第一帧就是完整的。等画完再答的话，每次打开会话工具行都先是一排占位的灰点，隔一两帧才换成字、
    /// 下面的跟着挪（2026-12-20 用户报）。`layOut`：排好那一屏、给出视口的顶（画那一帧时还会再叫一次）。
    /// 没露出来的行内图照旧等核心来要（画一张要零点几毫秒，排到的有几十张）；文档里要读文件的图不在这里等，读回来再补。
    private func prepareView(layingOut layOut: () -> Double?) {
        renderLoop.dropRequestedFrame()
        // 答了尺寸要重排，重排又可能排到没问过的：一般两遍就齐，封个顶。
        var top: Double?
        for _ in 0..<4 {
            top = layOut()
            measureEndTrim()
            guard images.answer(columnWidth: columnWidth, appearance: styleAppearance, hovered: isArtHovered) else { break }
        }
        guard inlineArt != nil, let top else { return }
        images.drawArt(imageAddresses(from: top, to: top + visibleHeight), scale: pixelScale, appearance: styleAppearance,
                       hovered: isArtHovered)
    }

    /// 页面上 `top...bottom` 这一段里的图的地址：沿着一栏的左边往下，隔几个点问核心那里是不是图（行内图都单独成行、靠左，
    /// 展开的内容里的缩进一点）。
    private func imageAddresses(from top: Double, to bottom: Double) -> [String] {
        let left = (bounds.width - columnWidth) / 2
        var found: [String] = []
        var y = top
        while y < bottom {
            if let image = core.image(at: CGPoint(x: left + 2, y: y)) ?? core.image(at: CGPoint(x: left + 28, y: y)) {
                found.append(image.address)
                y = max(y, image.frame.maxY) + 2
            } else {
                y += 8
            }
        }
        return found
    }

    /// 在主线程上马上画一帧（第一帧、新尺寸：要和窗口一起出现）。`before` 给要画的位置，滚动视图跟着去。
    private func drawNow(before: (() -> Double?)?) {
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

    /// 核心排了没排过的部分（页面高度、位置可能都变了）。
    func layoutChanged() {
        updatePageArea()
        recenter()
        placeMark()
        refreshSideways(force: true)
        placeSlots()
    }

    /// 排版变了：滚到中间的那一段放回中间（用户还没自己滚的话）。
    private func recenter() {
        guard let range = centeredRange, hasPageToDraw, laidOutSize != .zero,
              let readableTop = core.revealTarget(range, viewHeight: readableHeight) else { return }
        let target = readableTop - topInset
        updatePageArea()
        guard abs(target - scrollY) > 0.5 else { return }
        scroll(to: target)
        setNeedsDraw()
    }
}

// MARK: 滚到某处

extension MarkdownDocumentView {
    /// 视口里露出来、读得清的那一截高：去掉顶上被盖住的（`topInset`）。滚到标题、搜索命中、末尾都按它算，
    /// 算出的顶再减去 `topInset`，要看的那一行停在盖住的那一截下面。
    var readableHeight: CGFloat { max(visibleHeight - topInset, 1) }

    /// 视口停在页面底上（差几个点也算）。
    var isAtEnd: Bool { !hasDocument || scrollY >= endScrollY - 4 }

    /// 离底边不超过 `followTolerance`：用户停在这里算「在底上」，接着跟（控制台带了一下、甩回底部还没停稳）。
    var isNearEnd: Bool { !hasDocument || scrollY >= endScrollY - max(followTolerance, 4) }

    /// 还没排过版：记下来，排版时再滚。
    private func scrollWhenLaidOut(_ next: MarkdownPendingScroll) {
        if let pendingScroll, pendingScroll.rank > next.rank { return }
        pendingScroll = next
    }

    /// 马上滚过去、画一帧；`target` 给出视口的顶。
    private func jump(to target: @escaping (MarkdownDocumentView) -> Double?) {
        let layOut = { [self] in target(self) }
        let revision = mdcore_layout_revision(ctx)
        prepareView(layingOut: layOut)
        drawNow(before: layOut)
        // 主线程上画的，`didChangeLayout` 不会来。
        if mdcore_layout_revision(ctx) != revision { layoutChanged() }
    }

    /// 滚到页面底上。
    func scrollToEnd() {
        centeredRange = nil
        guard hasPageToDraw else { return scrollWhenLaidOut(.end) }
        jump { $0.core.endTarget(viewHeight: $0.readableHeight) - $0.topInset }
        placeSlots()
    }

    /// 换上文档之后回到上次离开时的地方。
    func restoreScroll(_ y: CGFloat) {
        if hasPageToDraw, laidOutSize != .zero { return scroll(to: y) }
        pendingScroll = .offset(y)
    }

    /// 把源码里这一段滚到视口中间（比视口高的，顶上留一截）。
    func reveal(_ range: Range<Int>) {
        centeredRange = range
        guard hasPageToDraw, laidOutSize != .zero else { return scrollWhenLaidOut(.reveal(range)) }
        jump { view in
            view.core.layOutReveal(range, sourceLength: view.sourceLength, viewHeight: view.readableHeight)
                .map { $0 - view.topInset }
        }
        placeMark()
    }

    /// 把第 `index` 个标题（`headings` 里的顺序）滚到视口顶上。
    func scrollToHeading(_ index: Int) {
        centeredRange = nil
        guard hasPageToDraw, laidOutSize != .zero else { return scrollWhenLaidOut(.heading(index)) }
        jump { view in view.core.headingTarget(index, viewHeight: view.readableHeight).map { $0 - view.topInset } }
        placeMark()
    }
}

// MARK: 槽与可见范围

extension MarkdownDocumentView {
    /// 槽里正在打字的那一块露在视口里：已经全露着就不动，不然挪最少的一段。开始打字、那一槽变高、视口变了（弹键盘）时叫；
    /// 来了新消息、用户自己滚走了不叫，不把人拽回来。
    func revealHeldArea() {
        guard hasPageToDraw, laidOutSize != .zero, let held = heldArea(), let slot = slots.frames[held.slot] else { return }
        centeredRange = nil
        let margin: CGFloat = 12
        let top = slot.minY + held.rect.minY - margin, bottom = slot.minY + held.rect.maxY + margin
        let target = min(max(scrollY, bottom - visibleHeight), top - topInset)
        guard abs(target - scrollY) > 0.5 else { return }
        scroll(to: target)
        setNeedsDraw()
        updateLiveSlots()
    }

    /// 这一轮排版过去再露：槽报高度时，那一块在槽里的新位置可能还没报上来。
    func scheduleHeldReveal() {
        guard heldArea() != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.revealHeldArea() }
    }

    /// 马上要接进来的几个槽：趁现在一个个量好。
    func measureSlotsAhead(_ ids: [String]) { slots.measureAhead(ids, columnWidth: columnWidth) }

    /// 这几个槽的内容变了（用处的模型状态变了）：换上新内容，高度变了交给核心重排。
    func refreshSlots(_ ids: some Sequence<String>) {
        slots.refresh(ids)
    }

    /// 问核心每个排到过的槽在哪，摆好视口附近的。
    func placeSlots() {
        guard hasDocument, laidOutSize != .zero else { return }
        let width = columnWidth
        let (window, visible) = slotWindow
        keepingReader { shift in
            slots.place(core: core, columnLeft: (bounds.width - width) / 2, columnWidth: width, window: window,
                        visible: visible, shift: &shift)
        }
        updateLiveSlots()
    }

    /// 槽的视图建在哪一段里（视口上下各一屏）、视口（文档坐标）。
    private var slotWindow: (window: ClosedRange<CGFloat>, visible: ClosedRange<CGFloat>) {
        let height = max(visibleHeight, 1)
        return (scrollY - height...scrollY + height * 2, scrollY...scrollY + height)
    }

    /// 视口上下各一屏里的槽建好视图，外面的拆掉。
    func updateLiveSlots(scrolled: Bool = false) {
        // 正按新宽排：滚动位置是新的、槽摆的位置还是旧的，这时候拆建全是错的（`relayout` 摆完会再来）。
        guard hasDocument, !isRelayingOut else { return }
        let (window, visible) = slotWindow
        slots.updateLive(window: window, visible: visible)
        // 问一次要借两次光标，核心的显示列表跟着作废：滚动时滚过一小段才再问。
        if scrolled, abs(scrollY - visibleRangeAsked) < Self.visibleRangeStep { return }
        reportVisibleRange()
    }

    /// 滚动时每滚过这么远问一次可见范围，停下来再补问一次。
    private static var visibleRangeStep: CGFloat { 24 }

    /// 视口里看得见的那一段源码（上沿、下沿各问一次离它最近的字）变了：交给 `onVisibleRange`。有选区时不问
    /// （问的办法会动光标，选区就没了），留着上一次的。
    func reportVisibleRange() {
        guard let onVisibleRange, hasDocument, !hasSelection else { return }
        visibleRangeAsked = scrollY
        let x = (bounds.width - columnWidth) / 2 + 1
        func offset(_ y: CGFloat) -> Int? {
            slots.sourceOffset(atY: y) ?? core.nearestOffset(to: CGPoint(x: x, y: y))
        }
        // 上沿、下沿正好压在没有字的地方（说话人那一行是图）时核心答不出：往视口里找最近的字。
        let height = max(visibleHeight, 1)
        // （每问一次都要借一次光标：写成循环，`lazy.compactMap(…).first` 会把找到的那一点再问一遍。）
        func nearest(_ y: (CGFloat) -> CGFloat) -> Int? {
            for step in stride(from: CGFloat(1), to: height, by: 12) {
                if let found = offset(y(step)) { return found }
            }
            return nil
        }
        guard let top = nearest({ scrollY + $0 }), let bottom = nearest({ scrollY + height - $0 }) else { return }
        let range = min(top, bottom)..<max(top, bottom) + 1
        guard range != lastVisibleRange else { return }
        lastVisibleRange = range
        onVisibleRange(range)
    }
}

// MARK: 可点的框

extension MarkdownDocumentView {
    /// 框变了（用处的状态变了、文档没变）：下次再要。
    func refreshRowBoxes() {
        boxCache = nil
    }

    func currentBoxes() -> MarkdownRowBoxes? {
        guard hasDocument else { return nil }
        let revision = mdcore_layout_revision(ctx)
        if let cache = boxCache, cache.generation == documentGeneration {
            if cache.revision != revision { boxCache?.revision = revision; boxCache?.places = [:] }
            return cache.boxes
        }
        let boxes = rowBoxes?()
        boxCache = MarkdownRowBoxCache(generation: documentGeneration, revision: revision, boxes: boxes)
        return boxes
    }

    /// 那一段的那一条的上下（核心还没排好时 nil）。
    private func boxPlace(_ index: Int, in boxes: MarkdownRowBoxes, shift: inout MarkdownReaderShift) -> (top: Double, bottom: Double)? {
        if let known = boxCache?.places[index] { return known }
        guard let place = core.place(of: boxes.boxes[index].range, shift: &shift) else { return nil }
        boxCache?.places[index] = place
        return place
    }

    /// 这一点落在哪个框里：按上下二分找到那一段（框可以比那一段高出一点，前后两段也看一眼），再核对框。
    /// 二分时排到了上面没排过的部分：画面留在原处，按挪过的位置再找（排过的不会再变，第二遍就准）。
    func box(at point: CGPoint) -> (range: Range<Int>, frame: CGRect, band: CGRect)? {
        var point = point
        for _ in 0..<4 {
            var found: (range: Range<Int>, frame: CGRect, band: CGRect)?
            let distance = keepingReader { found = box(at: point, shift: &$0) }
            if distance == 0 { return found }
            point.y += distance
        }
        return nil
    }

    private func box(at point: CGPoint, shift: inout MarkdownReaderShift) -> (range: Range<Int>, frame: CGRect, band: CGRect)? {
        guard !hasSelection, let boxes = currentBoxes(), !boxes.boxes.isEmpty else { return nil }
        var low = 0, high = boxes.boxes.count - 1, near = 0
        while low <= high {
            let mid = (low + high) / 2
            guard let place = boxPlace(mid, in: boxes, shift: &shift) else { return nil }
            near = mid
            if point.y < place.top { high = mid - 1 } else if point.y > place.bottom { low = mid + 1 } else { break }
        }
        for index in max(near - 1, 0)...min(near + 1, boxes.boxes.count - 1) {
            guard let place = boxPlace(index, in: boxes, shift: &shift) else { continue }
            let band = columnBand(place)
            let frame = boxes.boxes[index].frame(band)
            if frame.contains(point) { return (boxes.boxes[index].range, frame, band) }
        }
        return nil
    }

    /// 一栏宽、上下是 `place` 的那一条（页面坐标）。
    func columnBand(_ place: (top: Double, bottom: Double)) -> CGRect {
        let width = columnWidth
        return CGRect(x: (bounds.width - width) / 2, y: place.top, width: width, height: place.bottom - place.top)
    }

    /// 页面上这一点落在哪个能横着滚的块里。
    func sidewaysBlock(at point: CGPoint) -> mdcore_scrolling_code? {
        sideways.first { block in
            block.most_x > 0.5 && point.y >= block.y && point.y < block.y + block.height
                && point.x >= block.x && point.x < block.x + block.width
        }
    }
}

// MARK: 读屏、测试

extension MarkdownDocumentView {
    /// 读屏的各项：用处分好的；没有分项的整篇一个。
    func currentAccessibilityEntries() -> [MarkdownAccessibilityEntry] {
        guard hasDocument else { return [] }
        if let accessibilityEntries { return accessibilityEntries() }
        // 核心没有读屏的结构（标题、列表、表格），不假装有：整篇的字一个元素，框是视口（空的范围）。
        let text = core.plainText ?? sourceText
        return text.isEmpty ? [] : [MarkdownAccessibilityEntry(id: "document", range: 0..<0, role: .text, label: "", text: text, key: nil)]
    }

    /// 测试用：摆好的槽（文档坐标）、建好视图的槽、核心手里的槽尺寸。
    var slotFramesForTesting: [String: CGRect] { slots.frames }
    var liveSlotIDsForTesting: Set<String> { slots.liveIDs }
    func liveSlotViewForTesting(_ id: String) -> MarkdownSlotPlatformView? { slots.liveViews.first { $0.id == id }?.view }
    var spareSlotViewsForTesting: [MarkdownSlotPlatformView] { slots.spareViews }
    func slotSizeForTesting(_ id: String) -> CGSize? { slots.givenSize(id) }

    /// 测试用：源码里第一处 `text` 在页面上的那一块（一栏宽、那一段的上下）。
    func pageRectForTesting(ofText text: String) -> CGRect? {
        let source = sourceText
        guard let found = source.range(of: text) else { return nil }
        let start = source.utf8.distance(from: source.startIndex, to: found.lowerBound)
        return core.place(of: start..<start + text.utf8.count).map(columnBand)
    }
}
