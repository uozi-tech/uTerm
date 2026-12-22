import AppKit

/// 把 AppKit 属性写入限制在可视区附近、而且只写颜色变了的那几段，避免每次高亮都清除、重铺并重新布局全文。
///
/// 一段颜色写进 `NSTextStorage` 约 1 µs，一份 200 KB 的源码有三万多段：全文都写的话打开、每次停下打字主线程都要卡几十毫秒。
/// 超过 `fullDocumentThreshold` 的只写可视区上下各 `prefetchLength`，滚出去了再补。
nonisolated enum EditorHighlightWindow {
    static let fullDocumentThreshold = 48 * 1024
    static let prefetchLength = 16 * 1024

    static func applicationRange(textLength: Int, visibleRange: NSRange?) -> NSRange {
        guard textLength > 0 else { return NSRange(location: 0, length: 0) }
        guard textLength > fullDocumentThreshold else {
            return NSRange(location: 0, length: textLength)
        }

        let visible = visibleRange ?? NSRange(
            location: 0,
            length: min(textLength, prefetchLength)
        )
        let safeLocation = min(max(0, visible.location), textLength)
        let safeEnd = min(textLength, max(safeLocation, NSMaxRange(visible)))
        let start = max(0, safeLocation - prefetchLength)
        let end = min(textLength, safeEnd + prefetchLength)
        return NSRange(location: start, length: end - start)
    }

    /// `target` 这一段里颜色和该有的不一样的几段，按位置排。`runs` 是互不重叠、按位置排好的着色段，没给到的文字该是 `base`。
    /// 和 `storage` 里现在的颜色比，不和上一次给的比：打了字之后后面的文字连同颜色一起挪了位置，本来就是对的。
    static func changes(in storage: NSAttributedString, target: NSRange, runs: [(NSRange, NSColor)],
                        base: NSColor) -> [(NSRange, NSColor)] {
        let end = min(NSMaxRange(target), storage.length)
        var cursor = target.location
        guard cursor < end else { return [] }
        // 第一个还没结束在 `cursor` 之前的段。
        var low = 0, high = runs.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(runs[middle].0) <= cursor { low = middle + 1 } else { high = middle }
        }
        var next = low
        var changes: [(NSRange, NSColor)] = []
        while cursor < end {
            let color: NSColor, stop: Int
            if next < runs.count, runs[next].0.location <= cursor {
                color = runs[next].1
                stop = min(NSMaxRange(runs[next].0), end)
                next += 1
            } else {
                color = base
                stop = next < runs.count ? min(runs[next].0.location, end) : end
            }
            while cursor < stop {
                var same = NSRange()
                let current = storage.attribute(.foregroundColor, at: cursor, effectiveRange: &same) as? NSColor
                let until = min(max(NSMaxRange(same), cursor + 1), stop)
                if current !== color, current != color {
                    if let last = changes.last, NSMaxRange(last.0) == cursor, last.1 === color {
                        changes[changes.count - 1].0.length += until - cursor
                    } else {
                        changes.append((NSRange(location: cursor, length: until - cursor), color))
                    }
                }
                cursor = until
            }
        }
        return changes
    }

    static func contains(_ inner: NSRange, in outer: NSRange) -> Bool {
        inner.location >= outer.location && NSMaxRange(inner) <= NSMaxRange(outer)
    }
}
