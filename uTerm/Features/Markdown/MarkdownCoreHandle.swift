import CoreGraphics
import Foundation
import MarkdownCore

/// 核心（markdown-core）的一个渲染器上两端宿主都要的那些调用，包一层 Swift：传字符串、读回字符串、读数组。
/// 只是调用，不持有渲染器（建和放由宿主管：`mdcore_create` / `mdcore_destroy`）。核心自己保证同一时刻只有一个调用在动渲染器。
nonisolated struct MarkdownCoreHandle: @unchecked Sendable {
    let ctx: UnsafeMutableRawPointer?
    /// 页面最后核心留的空（一个 `page_padding` 高）裁掉多少：页面的高按少这么多算（宿主的 `trimsLastBlock`，`measureEndTrim` 量）。
    var endTrim: Double = 0

    /// 一个标题（`mdcore_outline`）：第几个（按核心的顺序，滚过去用它，`headingTop`）、几级、源码里从第几行起（从 1 数）、
    /// 页面上显示的字（没有标记）。
    struct Heading: Equatable, Sendable {
        let index: Int
        let level: Int
        let line: Int
        let title: String
    }

    // MARK: 文字

    func setMarkdown(_ markdown: String) {
        withBytes(of: markdown) { base, count in mdcore_set_markdown(ctx, base, count) }
    }

    /// 换掉源码里 `start..<end` 这些字节。
    func replace(start: Int, end: Int, with text: String) {
        withBytes(of: text) { base, count in mdcore_replace_text(ctx, start, end, base, count) }
    }

    private func withBytes(of text: String, _ body: (UnsafePointer<CChar>, Int) -> Void) {
        var text = text
        text.makeContiguousUTF8()
        text.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { chars in
                if let base = chars.baseAddress {
                    body(base, chars.count)
                } else {
                    "".withCString { body($0, 0) }
                }
            }
        }
    }

    /// 核心手里的 Markdown 原文。
    var sourceText: String {
        var length = 0
        guard let source = mdcore_source(ctx, &length) else { return "" }
        return Self.string(source, length)
    }

    /// 选中的字（照页面上显示的样子，不是源码）；没选中为 nil。
    var selectedText: String? {
        guard mdcore_has_selection(ctx) else { return nil }
        var length = 0
        guard let text = mdcore_selection_text(ctx, &length) else { return nil }
        return Self.string(text, length)
    }

    /// 整篇照页面上显示的字（读屏没有分项时念它）：借全选读一遍再放掉。已经选着字的时候不碰选区，给 nil。
    var plainText: String? {
        guard !mdcore_has_selection(ctx) else { return nil }
        mdcore_select_all(ctx)
        defer { mdcore_select_none(ctx) }
        return selectedText
    }

    /// 这一点上的链接，文档里原样的目标（`https://…`、`#标题`、`other.md`）。
    func link(at point: CGPoint) -> String? {
        var length = 0
        guard let target = mdcore_link_at(ctx, point.x, point.y, &length) else { return nil }
        return Self.string(target, length)
    }

    /// 这一点上的图：地址（源码里写的那样）和它的框（x 在视图里，y 是文档坐标）。
    func image(at point: CGPoint) -> (address: String, frame: CGRect)? {
        var image = mdcore_image()
        guard mdcore_image_at(ctx, point.x, point.y, &image), let address = image.address else { return nil }
        let text = String(decoding: UnsafeRawBufferPointer(start: address, count: image.address_length), as: UTF8.self)
        return (text, CGRect(x: image.x, y: image.y, width: image.width, height: image.height))
    }

    /// 这一点上的图的地址（源码里写的那样）。
    func imageAddress(at point: CGPoint) -> String? {
        image(at: point)?.address
    }

    func codeText(_ id: Int) -> String? {
        var length = 0
        guard let bytes = mdcore_code_text(ctx, id, &length) else { return nil }
        return Self.string(bytes, length)
    }

    // MARK: 页面

    /// 页面在核心里的范围（顶和高）。
    var pageArea: (top: Double, height: Double) {
        var top = 0.0, height = 0.0
        _ = mdcore_page_area(ctx, &top, &height)
        return (top, max(height - endTrim, 0))
    }

    /// 视口的顶钳在页面里。
    static func clamped(_ y: CGFloat, top: CGFloat, height: CGFloat, viewHeight: CGFloat) -> CGFloat {
        min(max(top, y), max(top, top + height - viewHeight))
    }

    /// 这一段滚到视口中间时视口的顶在哪（比视口高的，顶上留一截）；不在文档里为 nil。
    func revealTarget(_ range: Range<Int>, viewHeight: CGFloat) -> Double? {
        var top = 0.0, bottom = 0.0
        guard mdcore_range_place(ctx, range.lowerBound, range.upperBound, &top, &bottom) else { return nil }
        let page = pageArea
        let target = bottom - top > viewHeight - 48 ? top - 24 : (top + bottom) / 2 - viewHeight / 2
        return Self.clamped(target, top: page.top, height: page.height, viewHeight: viewHeight)
    }

    /// 同 `revealTarget`，先把那时视口里的都排出来。核心问到哪一块才排到哪一块，命中那一段上下没排过的是估的高，
    /// 里面的图也还没来要尺寸。
    func layOutReveal(_ range: Range<Int>, sourceLength: Int, viewHeight: CGFloat) -> Double? {
        guard let top = revealTarget(range, viewHeight: viewHeight) else { return nil }
        // 一块至少几个字，往外一小步一小步地问；排过的问一次是微秒级。
        let step = 64
        var offset = range.lowerBound - step
        while offset > 0, let place = place(of: offset..<offset + 1), place.bottom > top { offset -= step }
        offset = range.upperBound + step
        while offset < sourceLength, let place = place(of: offset..<offset + 1), place.top < top + viewHeight { offset += step }
        // 上面的排准了，命中那一段会跟着挪。
        return revealTarget(range, viewHeight: viewHeight)
    }

    /// 第 `index` 个标题滚到顶上时视口的顶在哪（标题上面留一点空）。
    func headingTarget(_ index: Int, viewHeight: CGFloat) -> Double? {
        guard let top = headingTop(index) else { return nil }
        let page = pageArea
        return Self.clamped(top - 8, top: page.top, height: page.height, viewHeight: viewHeight)
    }

    /// 停到末尾时视口的顶在哪。先把最后几屏排准（没排过的部分高度是估的），底才是真的底。
    func endTarget(viewHeight: CGFloat) -> Double {
        mdcore_layout_end(ctx)
        let page = pageArea
        return Self.clamped(page.top + page.height, top: page.top, height: page.height, viewHeight: viewHeight)
    }

    /// 这一点离哪个字最近，那个字在源码里的字节：把光标放过去，读它的位置，再拿走光标。选着字时不问（放光标会清掉选区）。
    func nearestOffset(to point: CGPoint) -> Int? {
        guard !mdcore_has_selection(ctx), mdcore_caret_set(ctx, point.x, point.y) else { return nil }
        defer { mdcore_caret_clear(ctx) }
        let offset = mdcore_caret_offset(ctx)
        return offset >= 0 ? offset : nil
    }

    /// 源码里这一段在页面上的上下。
    func place(of range: Range<Int>) -> (top: Double, bottom: Double)? {
        var top = 0.0, bottom = 0.0
        guard mdcore_range_place(ctx, range.lowerBound, range.upperBound, &top, &bottom) else { return nil }
        return (top, bottom)
    }

    /// 让核心下一次动排版之前重新取读者的位置。核心只在滚动位置变了时才重取（`mdcore_note_scroll` 同一个值不算），
    /// 而问位置、画帧也会把字推走：不重取，它会照推走之前的记录「还原」，画面跳一截。
    func retakePlace(at scrollY: Double) {
        mdcore_note_scroll(ctx, scrollY.nextUp)
        mdcore_note_scroll(ctx, scrollY)
    }

    /// 同 `place(of:)`，记下问的时候读者看着的字被推走了多少。
    ///
    /// 核心问到哪一块就排到哪一块，估的高换成真的，页面的顶不动：那一块在视口上面时，视口里的字跟着挪（核心只在自己换内容、
    /// 换尺寸时把读者留在原处，问位置不算）。挪的就是页面高度的变化；排到视口下面的不影响读者。视口附近的早排过了，
    /// 问它们高度不变；没排过的至少在视口下面一屏开外，所以按「离视口顶不到一屏」分得清上下。
    func place(of range: Range<Int>, shift: inout MarkdownReaderShift) -> (top: Double, bottom: Double)? {
        let before = pageArea.height
        guard let place = place(of: range) else { return nil }
        let delta = pageArea.height - before
        if delta != 0, place.top - (shift.viewTop + shift.distance) < max(0, min(delta, shift.viewHeight)) {
            shift.distance += delta
        }
        return place
    }

    /// 页面上 `top...bottom` 这一段里能横着滚的块（宽表格、没折行的长代码行）。
    func scrollingCodes(top: CGFloat, bottom: CGFloat) -> [mdcore_scrolling_code] {
        var buffer = [mdcore_scrolling_code](repeating: mdcore_scrolling_code(), count: 16)
        var count = mdcore_scrolling_codes(ctx, top, bottom, &buffer, buffer.count)
        if count > buffer.count {
            buffer = [mdcore_scrolling_code](repeating: mdcore_scrolling_code(), count: count)
            count = mdcore_scrolling_codes(ctx, top, bottom, &buffer, buffer.count)
        }
        return Array(buffer.prefix(max(0, min(count, buffer.count))))
    }

    // MARK: 大纲

    /// 文档里的全部标题，按顺序（含引用、列表里的，含空标题；挑哪些进大纲是 `MarkdownOutline` 的事）。
    func headings() -> [Heading] {
        var count = 0
        var titles: UnsafePointer<UInt8>?
        guard let records = mdcore_outline(ctx, &count, &titles), count > 0 else { return [] }
        return (0..<count).map { index in
            let record = records[index]
            let title: String
            if let titles, record.title_end > record.title_start {
                title = String(decoding: UnsafeBufferPointer(start: titles + record.title_start,
                                                             count: record.title_end - record.title_start), as: UTF8.self)
            } else {
                title = ""
            }
            return Heading(index: index, level: record.level, line: record.line, title: title)
        }
    }

    /// 第 `index` 个标题在页面上从哪起（核心顺手把那一段排出来，页面可能因此变高）。
    func headingTop(_ index: Int) -> Double? {
        var y = 0.0
        return mdcore_heading_top(ctx, index, &y) ? y : nil
    }

    private static func string(_ bytes: UnsafePointer<CChar>, _ length: Int) -> String {
        String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
    }

    /// 源码换了一份之后，原来的一段（字节）在新的里面在哪：后面的都没变（前面接了内容）就按长度差挪过去，前面的都没变
    /// （后面接了内容、改了末尾）就不动；都不是（那一段本身变了）为 nil。
    nonisolated static func remap(_ range: Range<Int>, from old: String, to new: String) -> Range<Int>? {
        let oldBytes = Array(old.utf8), newBytes = Array(new.utf8)
        guard range.upperBound <= oldBytes.count else { return nil }
        let tail = oldBytes.count - range.lowerBound
        if tail <= newBytes.count, oldBytes[range.lowerBound...].elementsEqual(newBytes[(newBytes.count - tail)...]) {
            let shift = newBytes.count - oldBytes.count
            return range.lowerBound + shift ..< range.upperBound + shift
        }
        if range.upperBound <= newBytes.count, oldBytes[..<range.upperBound].elementsEqual(newBytes[..<range.upperBound]) {
            return range
        }
        return nil
    }
}

/// 问位置的这一遍里，视口里的字被推走了多少（`MarkdownCoreHandle.place(of:shift:)`）。宿主问完把滚动位置挪这么多，画面不动。
nonisolated struct MarkdownReaderShift {
    let viewTop: Double
    let viewHeight: Double
    var distance = 0.0
}
