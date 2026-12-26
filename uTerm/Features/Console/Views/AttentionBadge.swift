import SwiftUI

/// 列表一行右边的「几项等你处理」：实心胶囊、白字，两端共用。
struct AttentionBadge: View {
    let count: Int
    var fontSize: CGFloat = 10.5

    /// 比状态用的橙色深：那种橙底上白字对比只有 2.4。这个白字 4.7，和浅色、深色的列表底都在 3 以上，深浅色用同一个。
    static let fill = Color(red: 0.757, green: 0.322, blue: 0)
    /// 系统字体里数字的高和字号的比。
    private static let digitHeight: CGFloat = 0.705

    static func text(_ count: Int) -> String { count > 99 ? "99+" : String(count) }

    var body: some View {
        // 按数字本身居中，不按行高：行高上下留的空不一样多，还会取整，照它居中的字偏上快 1 pt。
        ZStack(alignment: Alignment(horizontal: .center, vertical: .digitCenter)) {
            Color.clear
                .frame(width: width, height: height)
                .alignmentGuide(.digitCenter) { $0[VerticalAlignment.center] }
            Text(verbatim: Self.text(count))
                .font(.system(size: fontSize, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .fixedSize()
                .alignmentGuide(.digitCenter) { [fontSize] in $0[.firstTextBaseline] - fontSize * Self.digitHeight / 2 - 0.12 }
        }
        .frame(width: width, height: height)
        .background(Self.fill, in: Capsule())
    }

    private var height: CGFloat { (fontSize * 1.7).rounded() }
    /// 等宽数字，一个约 0.62 倍字号。取整：宽度带小数时整个胶囊落不到像素上，左右会差一点。
    private var width: CGFloat { height + CGFloat(Self.text(count).count - 1) * (fontSize * 0.65).rounded() }
}

private extension VerticalAlignment {
    nonisolated enum DigitCenter: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[VerticalAlignment.center] }
    }

    static let digitCenter = VerticalAlignment(DigitCenter.self)
}
