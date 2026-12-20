import SwiftUI

/// 小折线：样本值域 0…1，至少两个才画。
struct Sparkline: View {
    let samples: [Double]
    let color: Color
    /// 横轴总共容得下几个样本：没攒满时靠右画、往左长。nil = 有几个就铺满几个。
    var capacity: Int?

    var body: some View {
        GeometryReader { geo in
            let points = points(in: geo.size)
            if let first = points.first, let last = points.last {
                Path { path in
                    path.move(to: CGPoint(x: first.x, y: geo.size.height))
                    for point in points { path.addLine(to: point) }
                    path.addLine(to: CGPoint(x: last.x, y: geo.size.height))
                    path.closeSubpath()
                }
                .fill(LinearGradient(colors: [color.opacity(0.35), color.opacity(0)], startPoint: .top, endPoint: .bottom))
                Path { $0.addLines(points) }
                    .stroke(color, style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
            }
        }
    }

    private func points(in size: CGSize) -> [CGPoint] {
        guard samples.count >= 2 else { return [] }
        let step = size.width / CGFloat(max(capacity ?? 0, samples.count) - 1)
        return samples.enumerated().map { index, value in
            CGPoint(x: size.width - CGFloat(samples.count - 1 - index) * step,
                    y: size.height * CGFloat(1 - min(1, max(0, value))))
        }
    }
}
