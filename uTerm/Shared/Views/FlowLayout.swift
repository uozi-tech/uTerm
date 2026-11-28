import SwiftUI

/// 极简流式布局：子视图按理想尺寸从左到右排，排不下就换行（标签 chip、色块）。两端共用。
///
/// - `spacing`：同一行内相邻子视图的间距；
/// - `lineSpacing`：行与行之间的间距，默认与 `spacing` 相同。
struct FlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    init(spacing: CGFloat = 6, lineSpacing: CGFloat? = nil) {
        self.spacing = spacing
        self.lineSpacing = lineSpacing ?? spacing
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for sub in subviews {
            let size = Self.measure(sub, maxWidth: maxWidth)
            if x + size.width > maxWidth, x > 0 { x = 0; y += rowHeight + lineSpacing; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for sub in subviews {
            let size = Self.measure(sub, maxWidth: bounds.width)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }

    /// 按理想尺寸量；比容器还宽的（长标签）改按容器宽再量一次，让它在自己那一行里折行，
    /// 而不是按理想宽度摆出去溢出容器。
    nonisolated private static func measure(_ sub: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let ideal = sub.sizeThatFits(.unspecified)
        guard maxWidth.isFinite, ideal.width > maxWidth else { return ideal }
        return sub.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
    }
}
