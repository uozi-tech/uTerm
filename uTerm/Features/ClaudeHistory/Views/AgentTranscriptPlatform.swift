import CoreGraphics
import SwiftUI
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

// 会话记录 Metal 文档两端共用的部分（画行内图 `AgentTranscriptArtDrawing`、给核心的样式）用到的平台类型和几样小事：
// 字体、颜色、SF Symbols、往一块 CGContext 上按「y 向下」画字。两端的差别只在这里。

#if canImport(AppKit)
typealias TranscriptFont = NSFont
typealias TranscriptColor = NSColor
typealias TranscriptImage = NSImage
/// 画的时候按哪种外观取颜色（浅色、深色）。
typealias TranscriptAppearance = NSAppearance
#else
typealias TranscriptFont = UIFont
typealias TranscriptColor = UIColor
typealias TranscriptImage = UIImage
typealias TranscriptAppearance = UITraitCollection
#endif

nonisolated enum TranscriptPlatform {
    /// 一到六级标题是正文的几倍（核心补丁 #5，`mdcore_style.heading_scale`）。核心自己的 2 / 1.69 / 1.31 是写文档的比例，
    /// 对话里 `##`、`###` 一节一个，太大（2026-12-15 用户报，iOS 上一级标题到了 34）。先收到 1.4 / 1.25 / 1.1，
    /// 用户还是嫌大（2026-12-16，Mac 上的 `##` 是 17.5，正文 14，加上半粗一眼看去像一级）；再收一档到对话界面的比例：
    /// 一级 1.25、二级 1.15、三级 1.05，四到六级同正文、只加粗。层次主要靠加粗和段前的空。
    static let headingScale: (Double, Double, Double, Double, Double, Double) = (1.25, 1.15, 1.05, 1, 1, 1)

    /// 记录的正文字号：Mac 14（同 `MarkdownStyle.transcript`）；iOS 跟着系统的「文字大小」（正文档，默认 17，同现在的记录）。
    static var bodySize: CGFloat {
        #if canImport(AppKit)
        MarkdownStyle.transcriptBodySize
        #else
        UIFont.preferredFont(forTextStyle: .body).pointSize
        #endif
    }

    /// 工具行、思考这些常规字重的字：Mac 是 `ReadingFont`（拉丁字母细一档）；iOS 是系统字，跟着「文字大小」缩放。
    static func readingFont(size: CGFloat) -> TranscriptFont {
        #if canImport(AppKit)
        ReadingFont.nsFont(size: size)
        #else
        UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: size))
        #endif
    }

    /// 系统字（iOS 上跟着「文字大小」缩放）。
    static func systemFont(size: CGFloat, weight: TranscriptFont.Weight = .regular) -> TranscriptFont {
        #if canImport(AppKit)
        NSFont.systemFont(ofSize: size, weight: weight)
        #else
        UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: size, weight: weight))
        #endif
    }

    static func monospacedFont(size: CGFloat, weight: TranscriptFont.Weight = .regular) -> TranscriptFont {
        #if canImport(AppKit)
        NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        #else
        UIFontMetrics.default.scaledFont(for: .monospacedSystemFont(ofSize: size, weight: weight))
        #endif
    }

    /// 一个 SF Symbol，单色。
    static func symbol(_ name: String, size: CGFloat, weight: TranscriptFont.Weight, color: TranscriptColor) -> TranscriptImage? {
        #if canImport(AppKit)
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        #else
        let configuration = UIImage.SymbolConfiguration(pointSize: UIFontMetrics.default.scaledValue(for: size),
                                                        weight: symbolWeight(weight))
            .applying(UIImage.SymbolConfiguration(paletteColors: [color]))
        return UIImage(systemName: name, withConfiguration: configuration)
        #endif
    }

    #if !canImport(AppKit)
    private static func symbolWeight(_ weight: UIFont.Weight) -> UIImage.SymbolWeight {
        switch weight {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        default: .regular
        }
    }
    #endif

    /// 界面是从右到左的语言（有方向的图标要镜像）。
    static var isRightToLeft: Bool {
        let language = Locale.preferredLanguages.first ?? "en"
        return Locale.Language(identifier: language).characterDirection == .rightToLeft
    }

    /// 在 `context`（已经变换成点、y 向下）上按 `appearance` 的颜色画：AppKit / UIKit 的画字、画图都画到它上面。
    static func draw(in context: CGContext, appearance: TranscriptAppearance, _ body: () -> Void) {
        #if canImport(AppKit)
        let graphics = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        appearance.performAsCurrentDrawingAppearance(body)
        NSGraphicsContext.restoreGraphicsState()
        #else
        UIGraphicsPushContext(context)
        appearance.performAsCurrent(body)
        UIGraphicsPopContext()
        #endif
    }

    /// 正在画的那块 CGContext（`draw(in:appearance:_:)` 里面）。
    static var currentContext: CGContext? {
        #if canImport(AppKit)
        NSGraphicsContext.current?.cgContext
        #else
        UIGraphicsGetCurrentContext()
        #endif
    }

    /// SwiftUI 的颜色按正在画的外观取成平台颜色（`draw(in:appearance:_:)` 里面调）。
    static func color(_ color: Color) -> TranscriptColor {
        #if canImport(AppKit)
        NSColor(color)
        #else
        UIColor(color).resolvedColor(with: .current)
        #endif
    }
}
