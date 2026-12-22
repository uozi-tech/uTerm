import SwiftUI
import UIKit

/// 底部标签栏、iPad 侧栏的图标：整排同样粗细的线条，画成定了大小的模板图。
///
/// 不直接给系统符号图：系统会按标签栏自己的字号重画（写在符号上的字号不管用）、再换成实心的那一款，放在底部显得太大
///（2026-12-22 用户报），竖在 Duo 状态栏那一列里更挤（2026-12-20）。首页和 Code 是自己画的；命令、设置用系统符号的线条款。
@MainActor
enum MTabGlyph {
    /// 系统符号那两个的字号，和状态栏里的时间差不多。
    static let symbolPointSize: CGFloat = 17
    /// 画布：四个一样大，图标在里面居中，标签栏里上下对得齐。
    static let canvas = CGSize(width: 24, height: 22)

    static func image(for tab: MTab) -> UIImage {
        if let cached = cache[tab] { return cached }
        let image = UIGraphicsImageRenderer(size: canvas).image { context in
            UIColor.black.set()
            switch tab {
            case .home: stroke(home, width: 1.9, side: 20, in: context.cgContext)
            case .code: stroke(prompt, width: 2.6, side: 20.5, in: context.cgContext)
            case .commands: draw(symbol: "bolt")
            case .settings: draw(symbol: "gearshape")
            }
        }.withRenderingMode(.alwaysTemplate)
        cache[tab] = image
        return image
    }

    private static var cache: [MTab: UIImage] = [:]

    private static func draw(symbol name: String) {
        let configuration = UIImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .medium)
        guard let symbol = UIImage(systemName: name, withConfiguration: configuration) else { return }
        symbol.draw(at: CGPoint(x: (canvas.width - symbol.size.width) / 2, y: (canvas.height - symbol.size.height) / 2))
    }

    /// `path` 画在 24×24 的格子里，缩成 `side` 见方放到画布正中；`width` 是格子里的线宽。
    private static func stroke(_ path: CGPath, width: CGFloat, side: CGFloat, in context: CGContext) {
        context.saveGState()
        context.translateBy(x: (canvas.width - side) / 2, y: (canvas.height - side) / 2)
        context.scaleBy(x: side / 24, y: side / 24)
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    /// 圆角小房子，里面一道横线。
    private static let home: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 4, y: 11))
        path.addQuadCurve(to: CGPoint(x: 5.1, y: 8.9), control: CGPoint(x: 4, y: 9.8))
        path.addLine(to: CGPoint(x: 10.4, y: 4.5))
        path.addQuadCurve(to: CGPoint(x: 13.6, y: 4.5), control: CGPoint(x: 12, y: 3.1))
        path.addLine(to: CGPoint(x: 18.9, y: 8.9))
        path.addQuadCurve(to: CGPoint(x: 20, y: 11), control: CGPoint(x: 20, y: 9.8))
        path.addLine(to: CGPoint(x: 20, y: 17.2))
        path.addQuadCurve(to: CGPoint(x: 16.8, y: 20.4), control: CGPoint(x: 20, y: 20.4))
        path.addLine(to: CGPoint(x: 7.2, y: 20.4))
        path.addQuadCurve(to: CGPoint(x: 4, y: 17.2), control: CGPoint(x: 4, y: 20.4))
        path.closeSubpath()
        path.move(to: CGPoint(x: 9.4, y: 15.9))
        path.addLine(to: CGPoint(x: 14.6, y: 15.9))
        return path
    }()

    /// `>_`。
    private static let prompt: CGPath = {
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: 4, y: 6), CGPoint(x: 10, y: 12), CGPoint(x: 4, y: 18)])
        path.addLines(between: [CGPoint(x: 12.6, y: 18), CGPoint(x: 20.4, y: 18)])
        return path
    }()
}
