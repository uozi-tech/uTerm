import CoreGraphics
import Foundation
import MarkdownCore

/// 核心（markdown-core）的一个渲染器上两端宿主都要的那些调用，包一层 Swift：传字符串、读回字符串、读数组。
/// 只是调用，不持有渲染器（建和放由宿主管：`mdcore_create` / `mdcore_destroy`）。核心自己保证同一时刻只有一个调用在动渲染器。
nonisolated struct MarkdownCoreHandle: @unchecked Sendable {
    let ctx: UnsafeMutableRawPointer?
    /// 页面最后核心留的空（一个 `page_padding` 高）裁掉多少：页面的高按少这么多算（宿主的 `trimsPageEnd`）。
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

    /// 这一点上的图的地址（源码里写的那样）。
    func imageAddress(at point: CGPoint) -> String? {
        var image = mdcore_image()
        guard mdcore_image_at(ctx, point.x, point.y, &image), let address = image.address else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: address, count: image.address_length), as: UTF8.self)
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

    /// 源码里这一段在页面上的上下。
    func place(of range: Range<Int>) -> (top: Double, bottom: Double)? {
        var top = 0.0, bottom = 0.0
        guard mdcore_range_place(ctx, range.lowerBound, range.upperBound, &top, &bottom) else { return nil }
        return (top, bottom)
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
