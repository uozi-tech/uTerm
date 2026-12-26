import SwiftUI

/// 列表一行右边的「几项等你处理」：实心胶囊，两端共用。字用深色：橙底上的白字对比只有 2.4，深浅色下都看不清。
struct AttentionBadge: View {
    let count: Int
    var fill: Color
    var fontSize: CGFloat = 10.5

    static let ink = Color(red: 0.13, green: 0.09, blue: 0)

    var body: some View {
        Text(verbatim: "\(count)")
            .font(.system(size: fontSize, weight: .semibold).monospacedDigit())
            .foregroundStyle(Self.ink)
            .padding(.horizontal, fontSize * 0.55)
            .frame(minWidth: fontSize * 1.7, minHeight: fontSize * 1.7)
            .background(fill, in: Capsule())
            .fixedSize()
    }
}
