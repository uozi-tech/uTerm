import SwiftUI
import UIKit

/// 底部标签栏的图标：首页、命令、设置是实心的，Code 是线条的 `>_`（2026-12-26 用户定），选没选中只靠颜色和底色区分。
/// 画成定了大小的模板图。
///
/// 不直接给系统符号图：系统会按标签栏自己的字号重画（写在符号上的字号不管用），放在底部显得太大
///（2026-12-22 用户报），竖在 Duo 状态栏那一列里更挤（2026-12-20）。命令、设置用系统符号的实心款；首页（里面的横线镂空）
/// 和 Code 自己画。
@MainActor
enum MTabGlyph {
    /// 系统符号那两个的字号，和状态栏里的时间差不多。
    static let symbolPointSize: CGFloat = 17
    /// 画布：四个一样大，图标在里面居中，标签栏里上下对得齐。
    static let canvas = CGSize(width: 24, height: 22)

    static func image(for tab: MTab) -> UIImage {
        if let cached = cache[tab] { return cached }
        let image = render { context in
            switch tab {
            case .home: drawHome(in: context)
            case .code: drawPrompt(in: context)
            case .commands: draw(symbol: "bolt.fill")
            case .settings: draw(symbol: "gearshape.fill")
            }
        }
        cache[tab] = image
        return image
    }

    private static var cache: [MTab: UIImage] = [:]

    /// 在画布上画一张模板图。
    fileprivate static func render(_ draw: (CGContext) -> Void) -> UIImage {
        UIGraphicsImageRenderer(size: canvas).image { context in
            UIColor.black.set()
            draw(context.cgContext)
        }.withRenderingMode(.alwaysTemplate)
    }

    private static func drawHome(in context: CGContext) {
        inGrid(side: 20, context) {
            context.setLineWidth(1.9)
            context.addPath(home)
            context.drawPath(using: .fillStroke)
            context.setBlendMode(.clear)
            context.addPath(homeLine)
            context.strokePath()
        }
    }

    private static func drawPrompt(in context: CGContext) {
        inGrid(side: 20.5, context) {
            context.setLineWidth(2.6)
            context.addPath(prompt)
            context.strokePath()
        }
    }

    /// 系统符号居中画在画布上。`solid`：符号里半透明的那几层（笔记本、显示器的屏幕）也涂实。
    fileprivate static func draw(symbol name: String, pointSize: CGFloat = symbolPointSize, solid: Bool = false) {
        var configuration = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        if solid { configuration = configuration.applying(UIImage.SymbolConfiguration(paletteColors: [.black, .black, .black])) }
        guard let symbol = UIImage(systemName: name, withConfiguration: configuration) else { return }
        let origin = CGPoint(x: (canvas.width - symbol.size.width) / 2, y: (canvas.height - symbol.size.height) / 2)
        // 屏幕和边框是两层，边缘都带抗锯齿，拼起来留一圈淡缝：叠画几遍盖住。
        for _ in 0..<(solid ? 4 : 1) { symbol.draw(at: origin) }
    }

    /// 在 24×24 的格子里画，缩成 `side` 见方放到画布正中；线头、拐角都是圆的。
    fileprivate static func inGrid(side: CGFloat, _ context: CGContext, draw: () -> Void) {
        context.saveGState()
        context.translateBy(x: (canvas.width - side) / 2, y: (canvas.height - side) / 2)
        context.scaleBy(x: side / 24, y: side / 24)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        draw()
        context.restoreGState()
    }

    /// 圆角小房子的轮廓。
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
        return path
    }()

    /// 房子里面那道横线。
    private static let homeLine: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 9.4, y: 15.9))
        path.addLine(to: CGPoint(x: 14.6, y: 15.9))
        return path
    }()

    /// `>_`。
    fileprivate static let prompt: CGPath = {
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: 4, y: 6), CGPoint(x: 10, y: 12), CGPoint(x: 4, y: 18)])
        path.addLines(between: [CGPoint(x: 12.6, y: 18), CGPoint(x: 20.4, y: 18)])
        return path
    }()
}

/// iPad 侧栏的图标：全部实心（2026-12-24 用户定），画布同 `MTabGlyph`，也是模板图。页面那几行除了 Code 都和底部标签栏同一张。
///
/// 系统没有实心款的：笔记本、显示器把屏幕那一层涂实，Code、服务器自己画，里面的 `>_`、指示灯镂空。
@MainActor
enum MSidebarGlyph {
    /// 设备那几行比页面那几行小一号。
    private static let devicePointSize: CGFloat = 15

    static func image(for tab: MTab) -> UIImage {
        guard tab == .code else { return MTabGlyph.image(for: tab) }
        return image("code") { context in
            MTabGlyph.inGrid(side: 20, context) {
                context.addPath(CGPath(roundedRect: CGRect(x: 2, y: 3.4, width: 20, height: 17.2), cornerWidth: 4.6, cornerHeight: 4.6, transform: nil))
                context.fillPath()
                context.setBlendMode(.clear)
                context.translateBy(x: 12, y: 12)
                context.scaleBy(x: 0.6, y: 0.6)
                context.translateBy(x: -12.2, y: -12)
                context.setLineWidth(3.2)
                context.addPath(MTabGlyph.prompt)
                context.strokePath()
            }
        }
    }

    /// 「设备」下面的一行；nil 是没有图标的（「全部」就是首页那一行，分组是一个色点）。
    static func image(for filter: HomeFilter) -> UIImage? {
        switch filter {
        case .all, .group: nil
        case .pinned: symbol("star.fill", pointSize: devicePointSize)
        case .recent: symbol("clock.fill", pointSize: devicePointSize)
        case .macs: symbol("laptopcomputer", pointSize: devicePointSize, solid: true)
        case .provider: symbol("display", pointSize: devicePointSize, solid: true)
        case .hosts: image("hosts") { context in
            MTabGlyph.inGrid(side: 18, context) {
                for y in [3.6, 12.8] {
                    context.addPath(CGPath(roundedRect: CGRect(x: 2, y: y, width: 20, height: 7.6), cornerWidth: 2.6, cornerHeight: 2.6, transform: nil))
                }
                context.fillPath()
                context.setBlendMode(.clear)
                for y in [7.4, 16.6] {
                    context.fillEllipse(in: CGRect(x: 16.2, y: y - 1.3, width: 2.6, height: 2.6))
                }
            }
        }
        }
    }

    private static func symbol(_ name: String, pointSize: CGFloat, solid: Bool = false) -> UIImage {
        image(name) { _ in MTabGlyph.draw(symbol: name, pointSize: pointSize, solid: solid) }
    }

    private static func image(_ key: String, draw: (CGContext) -> Void) -> UIImage {
        if let cached = cache[key] { return cached }
        let image = MTabGlyph.render(draw)
        cache[key] = image
        return image
    }

    private static var cache: [String: UIImage] = [:]
}
