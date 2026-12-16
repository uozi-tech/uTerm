import MarkdownCore
import QuartzCore
import SwiftUI
import UDesignKit
import UIKit

/// iOS 的会话记录宿主视图（SwiftUI 那一层、协调器在 `uTerm/…/AgentTranscriptMetalMessages.swift`，两端共用；
/// Mac 的同名视图在 `AgentTranscriptMetalView.swift`，接口相同）。
///
/// `UIScrollView` 的内容坐标就是核心的文档坐标：页面顶（`mdcore_page_area` 的 top）不一定是 0，用负的顶部内边距
/// 让最顶上的位置就是页面顶。和视口一样大的 `CAMetalLayer`（`TranscriptPageCanvas`）盖在滚动视图上面、不跟着挪，
/// 核心往里画当前那一屏。（放在内容里跟着挪的话，画布的位置当拍就变、画面晚一拍才到，滚动时字来回抖；滚到的位置
/// 不在整像素上时整块画面还被重采样、发糊。2026-12-14 用户在 Duo 上报。）视图伸到底部安全区里（Home 条下面），
/// 能读的高是去掉那一截的，滚到底时最后一行停在 Home 条上面。点按：链接打开、可展开的行展开、代码块右上角露出「拷贝」；长按选字（拖着改选区），
/// 松手弹出拷贝 / 全选。比一栏宽的表格、长代码行横着拖就横着滚那一块。读屏照文档给的各项挂成元素。
final class AgentTranscriptMetalView: UIView {
    nonisolated static let defaultGlyphWeight = 0.25

    nonisolated(unsafe) private var ctx: UnsafeMutableRawPointer?
    private var renderLoop: AgentTranscriptRenderLoop!
    private let scrollView = UIScrollView()
    private let canvas = TranscriptPageCanvas()
    private let mark = UIView()
    private let codeCopy = TranscriptCodeCopyButton()
    private var hasDocument = false
    private var laidOutSize = CGSize.zero
    private var laidOutScale = 0.0
    private var pendingEnd = false
    private var pendingReveal: Range<Int>?
    private var centeredRange: Range<Int>?
    private var styleIsStale = false
    private var userScrolled = false
    private var isScrollingItself = false
    private var fonts: [UIFont] = []
    private var pageTop: CGFloat = 0
    private var pageHeight: CGFloat = 0
    private var artColumnWidth: CGFloat = 0
    private var sideways: [mdcore_scrolling_code] = []
    private var sidewaysWindow: ClosedRange<CGFloat>?
    private var sidewaysPan: (id: Int, start: CGFloat)?
    private let sidewaysCoast = TranscriptCoast()
    private var documentGeneration = 0
    private var accessibilityCache: (generation: Int, elements: [TranscriptAccessibilityElement])?
    private var accessibilityElementsByID: [String: TranscriptAccessibilityElement] = [:]
    private lazy var editMenu = UIEditMenuInteraction(delegate: nil)

    var onLink: ((String) -> Void)?
    var onArt: ((AgentTranscriptArt) -> Void)?
    var onKey: ((String) -> Void)?
    var accessibilityEntries: (() -> [AgentTranscriptDocument.AccessibilityEntry])?
    var rowText: ((Int) -> String?)?
    var artLookup: ((String) -> AgentTranscriptArt?)?
    var onNearTop: (() -> Void)?
    var onUserScroll: ((Bool) -> Void)?
    var markedRange: Range<Int>? {
        didSet { placeMark() }
    }
    var keepsEndOnGrowth = true
    var glyphWeight = AgentTranscriptMetalView.defaultGlyphWeight {
        didSet {
            guard glyphWeight != oldValue else { return }
            styleIsStale = true
            setNeedsLayout()
        }
    }
    var pasteboard: UIPasteboard = .general
    var updateDurations: [Double] = []
    private(set) var firstFrameTime: CFTimeInterval?
    var canvasLayer: TranscriptMetalLayer { canvas.metalLayer }
    var frameIsCurrent: Bool { renderLoop.hasDrawn(at: scrollY) }
    /// 测试用：开始记每一帧画的位置与上屏时刻。
    func logFrames() -> TranscriptFrameLog {
        let log = TranscriptFrameLog()
        canvas.metalLayer.frameLog = log
        renderLoop.frameLog = log
        return log
    }
    var scrollViewForTesting: UIScrollView { scrollView }
    /// 测试用：取走记下的每帧耗时（毫秒）。
    var drawDurationsForTesting: [Double] { renderLoop.takeDrawDurations() }

    override init(frame: CGRect) {
        super.init(frame: frame)
        ctx = mdcore_create(Unmanaged.passUnretained(canvas.metalLayer).toOpaque())
        renderLoop = AgentTranscriptRenderLoop(ctx: ctx)
        renderLoop.didChangeLayout = { [weak self] in self?.layoutChanged() }
        renderLoop.wantsImages = { [weak self] in self?.answerImageRequests() }

        scrollView.frame = bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.alwaysBounceVertical = true
        scrollView.delegate = self
        addSubview(scrollView)
        mark.backgroundColor = UIColor(UD.accentSoft)
        mark.layer.cornerRadius = AgentTranscriptStyle.platform.cardRadius
        mark.isHidden = true
        let bar = UIView(frame: CGRect(x: 0, y: 0, width: 3, height: 0))
        bar.backgroundColor = UIColor(UD.accent)
        bar.autoresizingMask = [.flexibleHeight]
        bar.tag = 1
        mark.addSubview(bar)
        mark.clipsToBounds = true
        scrollView.addSubview(mark)
        canvas.frame = bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(canvas)
        addSubview(codeCopy)
        codeCopy.onCopy = { [weak self] id in self?.copyCode(id) }

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        scrollView.addGestureRecognizer(tap)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.4
        scrollView.addGestureRecognizer(press)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(pannedSideways(_:)))
        pan.delegate = self
        scrollView.addGestureRecognizer(pan)
        scrollView.panGestureRecognizer.require(toFail: pan)
        addInteraction(editMenu)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) {
            (view: AgentTranscriptMetalView, _: UITraitCollection) in
            view.appearanceChanged()
        }
        giveStyleToCore()
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        renderLoop.stop()
        mdcore_destroy(ctx)
    }

    // MARK: 文档

    /// 换上一篇 Markdown，同 Mac（`isNewDocument`：另一份记录，清掉选区；`scrollsToEnd`：排完停到末尾）。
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
            codeCopy.hide()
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
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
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

    private func recenter() {
        guard let range = centeredRange, hasPageToDraw, laidOutSize != .zero,
              let target = Self.revealTarget(ctx, range: range, viewHeight: visibleHeight) else { return }
        updatePageArea()
        guard abs(target - scrollY) > 0.5 else { return }
        scroll(to: target)
        setNeedsDraw()
    }

    nonisolated private static func revealTarget(_ ctx: UnsafeMutableRawPointer?, range: Range<Int>,
                                                 viewHeight: CGFloat) -> Double? {
        var top = 0.0, bottom = 0.0
        guard mdcore_range_place(ctx, range.lowerBound, range.upperBound, &top, &bottom) else { return nil }
        var pageTop = 0.0, height = 0.0
        _ = mdcore_page_area(ctx, &pageTop, &height)
        let target = bottom - top > viewHeight - 48 ? top - 24 : (top + bottom) / 2 - viewHeight / 2
        return clamped(target, top: pageTop, height: height, viewHeight: viewHeight)
    }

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
        let frame = CGRect(x: (bounds.width - width) / 2 - 6, y: top - 4, width: width + 12, height: bottom - top + 8)
        if mark.frame != frame { mark.frame = frame }
        mark.viewWithTag(1)?.frame = CGRect(x: 0, y: 0, width: 3, height: frame.height)
        mark.isHidden = false
    }

    var isAtEnd: Bool {
        guard hasDocument else { return true }
        return scrollY >= pageTop + max(pageHeight, visibleHeight) - visibleHeight - 4
    }

    // MARK: 排版与画帧

    private var scrollY: CGFloat { scrollView.contentOffset.y }
    /// 能读的高：视口去掉底部安全区（Home 条）那一截。画布照整个视口画。
    private var visibleHeight: CGFloat { max(scrollView.bounds.height - bottomInset, 1) }
    private var bottomInset: CGFloat { safeAreaInsets.bottom }
    private var laidOutBottomInset: CGFloat = -1
    private var hasPageToDraw: Bool { hasDocument && window != nil && bounds.width > 0 && bounds.height > 0 }
    private var columnPadding: CGFloat { AgentTranscriptStyle.platform.columnPadding }
    private var columnWidth: CGFloat { max(min(780, bounds.width - columnPadding * 2), 1) }

    private func clamped(_ y: CGFloat) -> CGFloat {
        Self.clamped(y, top: pageTop, height: max(pageHeight, visibleHeight), viewHeight: visibleHeight)
    }

    nonisolated private static func clamped(_ y: CGFloat, top: CGFloat, height: CGFloat, viewHeight: CGFloat) -> CGFloat {
        min(max(top, y), max(top, top + height - viewHeight))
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
    }

    /// 页面在核心里的范围给滚动视图：内容坐标就是文档坐标，顶用负的内边距抵掉。
    private func updatePageArea() {
        var top = 0.0, height = 0.0
        _ = mdcore_page_area(ctx, &top, &height)
        guard top != pageTop || height != pageHeight || scrollView.contentSize.width != bounds.width
            || laidOutBottomInset != bottomInset else { return }
        let wasAtEnd = keepsEndOnGrowth && hasDocument && laidOutSize != .zero && isAtEnd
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
        placeMark()
        if wasAtEnd, !isAtEnd {
            scroll(to: top + height - visibleHeight)
            setNeedsDraw()
        }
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
        laidOutSize = bounds.size
        laidOutScale = scale
        if artColumnWidth != 0, artColumnWidth != columnWidth {
            artColumnWidth = 0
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
            if let reveal, let target = Self.revealTarget(ctx, range: reveal, viewHeight: viewHeight) { return target }
            if toEnd { mdcore_layout_end(ctx) }
            var top = 0.0, height = 0.0
            _ = mdcore_page_area(ctx, &top, &height)
            return Self.clamped(toEnd ? top + height : offset, top: top, height: height, viewHeight: viewHeight)
        }
        placeMark()
        refreshSideways(force: true)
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
        var buffer = [mdcore_scrolling_code](repeating: mdcore_scrolling_code(), count: 16)
        var count = mdcore_scrolling_codes(ctx, top, bottom, &buffer, buffer.count)
        if count > buffer.count {
            buffer = [mdcore_scrolling_code](repeating: mdcore_scrolling_code(), count: count)
            count = mdcore_scrolling_codes(ctx, top, bottom, &buffer, buffer.count)
        }
        sideways = Array(buffer.prefix(max(0, min(count, buffer.count))))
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

    // MARK: 行内图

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
            // 没有悬停：可展开的行收着时箭头一直画着（点按的样子）。
            guard let drawn = AgentTranscriptArtDrawing.pixels(of: art, size: size, pixelWidth: pixelWidth,
                                                               pixelHeight: pixelHeight, appearance: traitCollection,
                                                               hovered: true)
            else { continue }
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

    private func art(at point: CGPoint) -> AgentTranscriptArt? {
        guard hasDocument else { return nil }
        var image = mdcore_image()
        guard mdcore_image_at(ctx, point.x, point.y, &image), let address = image.address else { return nil }
        let text = String(decoding: UnsafeRawBufferPointer(start: address, count: image.address_length), as: UTF8.self)
        return artLookup?(text)
    }

    private func link(at point: CGPoint) -> String? {
        var length = 0
        guard hasDocument, let target = mdcore_link_at(ctx, point.x, point.y, &length) else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: target, count: length), as: UTF8.self)
    }

    // MARK: 点按、长按选字

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: scrollView)
        if mdcore_has_selection(ctx) {
            mdcore_select_none(ctx)
            editMenu.dismissMenu()
            setNeedsDraw()
            return
        }
        if let link = link(at: point) {
            onLink?(link)
        } else if let art = art(at: point), art.isExpandable {
            onArt?(art)
        } else {
            showCodeCopy(at: point)
        }
    }

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: scrollView)
        switch gesture.state {
        case .began:
            becomeFirstResponder()
            editMenu.dismissMenu()
            mdcore_mouse(ctx, point.x, point.y, 2)
            UISelectionFeedbackGenerator().selectionChanged()
            setNeedsDraw()
        case .changed:
            mdcore_mouse(ctx, point.x, point.y, 1)
            setNeedsDraw()
        case .ended:
            guard mdcore_has_selection(ctx) else { return }
            var x = 0.0, y = 0.0, width = 0.0, height = 0.0
            let anchor = mdcore_selection_bounds(ctx, &x, &y, &width, &height)
                ? scrollView.convert(CGPoint(x: x + width / 2, y: y), to: self) : gesture.location(in: self)
            editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: anchor))
        default:
            break
        }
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
        guard hasDocument, mdcore_has_selection(ctx) else { return nil }
        var length = 0
        guard let text = mdcore_selection_text(ctx, &length) else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: text, count: length), as: UTF8.self)
    }

    override func copy(_ sender: Any?) {
        guard let text = selectedText else { return }
        pasteboard.string = text
    }

    override func selectAll(_ sender: Any?) {
        guard hasDocument else { return }
        mdcore_select_all(ctx)
        setNeedsDraw()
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
        var length = 0
        guard let bytes = mdcore_code_text(ctx, id, &length) else { return }
        let text = String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
        pasteboard.string = text.trimmingCharacters(in: .newlines)
        UIAccessibility.post(notification: .announcement, argument: String(localized: "已拷贝代码"))
    }

    // MARK: 样式

    /// 和之前的记录同一组数：正文跟着系统的「文字大小」（默认 17）、行高 1.5 倍，一栏最宽 780、两边留 16。
    private func giveStyleToCore() {
        let size = TranscriptPlatform.bodySize
        let body = UIFont.systemFont(ofSize: size)
        let bold = UIFont.systemFont(ofSize: size, weight: .semibold)
        let heading = UIFont.systemFont(ofSize: size, weight: .semibold)
        let code = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        fonts = [body, bold, heading, code]
        let traits = traitCollection
        func resolved(_ color: UIColor) -> mdcore_color {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
            func byte(_ value: CGFloat) -> UInt8 { UInt8((min(max(value, 0), 1) * 255).rounded()) }
            return mdcore_color(r: byte(r), g: byte(g), b: byte(b), a: byte(a))
        }
        // 半透明的灰底先叠到这一栏的底色上变成不透明的：核心画表头是一块圆角加一块方的，两块重叠的那一截会深一档
        // （2026-12-14 用户报表头上下两种灰）。
        func solid(_ color: UIColor) -> mdcore_color {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
            color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
            UIColor(UD.card).resolvedColor(with: traits).getRed(&br, green: &bg, blue: &bb, alpha: &ba)
            return resolved(UIColor(red: r * a + br * (1 - a), green: g * a + bg * (1 - a), blue: b * a + bb * (1 - a), alpha: 1))
        }
        var style = mdcore_style()
        style.body_size = Double(size)
        style.line_height = 1.5
        style.column_width = 780
        style.page_padding = Double(columnPadding)
        style.text = resolved(.label)
        style.secondary = resolved(.secondaryLabel)
        style.link = resolved(.link)
        style.code_background = solid(.tertiarySystemFill)
        style.code_border = resolved(UIColor(UD.border))
        style.code_block = solid(.quaternarySystemFill)
        style.rule = resolved(.separator)
        style.quote_bar = resolved(.tertiaryLabel)
        style.selection = resolved(UIColor.tintColor.withAlphaComponent(0.25))
        style.selection_edge = resolved(.tintColor)
        style.find = resolved(UIColor.systemYellow.withAlphaComponent(0.45))
        style.find_active = style.find
        style.token = style.selection
        style.token_hover = style.selection
        style.bubble = resolved(UIColor(UD.card))
        style.glyph_weight = glyphWeight
        style.heading_scale = TranscriptPlatform.headingScale
        style.body_font = UnsafeRawPointer(Unmanaged.passUnretained(body).toOpaque())
        style.bold_font = UnsafeRawPointer(Unmanaged.passUnretained(bold).toOpaque())
        style.heading_font = UnsafeRawPointer(Unmanaged.passUnretained(heading).toOpaque())
        style.code_font = UnsafeRawPointer(Unmanaged.passUnretained(code).toOpaque())
        withExtendedLifetime(fonts) { mdcore_set_style(ctx, &style) }
    }

    // MARK: 读屏

    override var accessibilityElements: [Any]? {
        get { transcriptAccessibilityElements() }
        set {}
    }

    private func transcriptAccessibilityElements() -> [TranscriptAccessibilityElement] {
        if let cache = accessibilityCache, cache.generation == documentGeneration { return cache.elements }
        let entries = hasDocument ? accessibilityEntries?() ?? [] : []
        var next: [String: TranscriptAccessibilityElement] = [:]
        let elements = entries.map { entry in
            let element = accessibilityElementsByID[entry.id] ?? TranscriptAccessibilityElement(owner: self)
            element.entry = entry
            next[entry.id] = element
            return element
        }
        accessibilityElementsByID = next
        accessibilityCache = (documentGeneration, elements)
        return elements
    }

    /// 源码里这一段在屏幕上的位置。
    fileprivate func accessibilityScreenFrame(of range: Range<Int>) -> CGRect {
        guard hasDocument else { return .zero }
        var top = 0.0, bottom = 0.0
        guard mdcore_range_place(ctx, range.lowerBound, range.upperBound, &top, &bottom) else { return .zero }
        updatePageArea()
        let width = columnWidth
        let rect = CGRect(x: (bounds.width - width) / 2, y: top, width: width, height: max(bottom - top, 1))
        // 先换到自己的坐标再换到屏幕：`convertToScreenCoordinates` 不减滚动视图的 bounds 原点（滚到的位置）。
        return UIAccessibility.convertToScreenCoordinates(scrollView.convert(rect, to: self), in: self)
    }

    /// 读屏移到了这一项：不在视口里就滚过去。
    fileprivate func accessibilityFocused(_ range: Range<Int>) {
        var top = 0.0, bottom = 0.0
        guard hasDocument, mdcore_range_place(ctx, range.lowerBound, range.upperBound, &top, &bottom) else { return }
        if top < scrollY || bottom > scrollY + visibleHeight { reveal(range) }
    }

    /// 测试用：给读屏的子元素。
    var accessibilityChildrenForTesting: [Any] { transcriptAccessibilityElements() }
}

extension AgentTranscriptMetalView: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        placeCanvas()
        mdcore_note_scroll(ctx, scrollY)
        if isScrollingItself { setNeedsDraw() } else { drawInStep() }
        if userScrolled, hasDocument, scrollY - pageTop < 600 { onNearTop?() }
        refreshSideways()
        codeCopy.hide()
        if hasDocument, !isScrollingItself, scrollView.isTracking || scrollView.isDecelerating {
            onUserScroll?(isAtEnd)
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        userScrolled = true
        centeredRange = nil
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate, hasDocument { onUserScroll?(isAtEnd) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if hasDocument { onUserScroll?(isAtEnd) }
    }
}

extension AgentTranscriptMetalView: UIGestureRecognizerDelegate {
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
private final class TranscriptCoast: NSObject {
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
private final class TranscriptPageCanvas: UIView {
    override class var layerClass: AnyClass { TranscriptMetalLayer.self }

    var metalLayer: TranscriptMetalLayer {
        // swiftlint:disable:next force_cast
        layer as! TranscriptMetalLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        if TranscriptMetalLayer.readableForTests {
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
private final class TranscriptCodeCopyButton: UIButton {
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
private final class TranscriptAccessibilityElement: UIAccessibilityElement {
    private weak var owner: AgentTranscriptMetalView?

    var entry: AgentTranscriptDocument.AccessibilityEntry? {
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
        }
    }

    init(owner: AgentTranscriptMetalView) {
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
