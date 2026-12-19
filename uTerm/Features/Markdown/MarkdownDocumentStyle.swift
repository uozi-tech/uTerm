import CoreGraphics
import MarkdownCore
import SwiftUI
import UDesignKit
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

// Metal 文档（`MarkdownDocumentView`，markdown-core）两端共用的部分：平台类型、给核心的样式。

#if canImport(AppKit)
typealias MarkdownPlatformFont = NSFont
typealias MarkdownPlatformColor = NSColor
/// 取颜色时按哪种外观（浅色、深色）。
typealias MarkdownPlatformAppearance = NSAppearance
#else
typealias MarkdownPlatformFont = UIFont
typealias MarkdownPlatformColor = UIColor
typealias MarkdownPlatformAppearance = UITraitCollection
#endif

/// 文档画成什么样：字号、行高、栏宽、标题比例、字重、各色、代码配色。宿主把它连同当时的外观交给核心
/// （`apply(to:appearance:)`），换外观、换样式时重给一遍。颜色所有用处一份（`Colors.document(on:)`），各用处只定自己的字号、
/// 行高、栏宽、留空、标题比例和底色：`MarkdownDocumentStyle+Uses.swift`（只有 iOS 用的在 `MarkdownDocumentStyle+Mobile.swift`）。
struct MarkdownDocumentStyle {
    nonisolated enum BodySize: Equatable, Sendable {
        case points(CGFloat)
        /// 跟着系统的「文字大小」（iOS 的正文档，默认 17）；Mac 上没有这一说，同会话记录的 14。
        case dynamicType
        /// 默认「文字大小」时是这么大，跟着系统的「文字大小」按正文档的比例放缩（iOS 的 Agent：15）；
        /// Mac 上就是这么大。
        case scaled(CGFloat)
    }

    var bodySize: BodySize
    /// 行高是正文字号的几倍。
    var lineHeight: Double = 1.5
    /// 一栏最宽多少点（窄了就是视图宽减两边留的空），居中；nil = 占满。
    var columnWidth: CGFloat? = 780
    /// 一栏两边至少留的空。
    var pagePadding: CGFloat
    /// 一到六级标题是正文的几倍（核心补丁 #5）；全 0 = 核心自己的（2 / 1.69 / 1.31 / 1.15 / 1 / 0.85，写文档的比例）。
    var headingScale: [Double] = [0, 0, 0, 0, 0, 0]
    /// 字画得重多少（核心补丁 #4，`mdcore_style.glyph_weight`）。
    var glyphWeight: Double = MarkdownDocumentStyle.defaultGlyphWeight
    var colors: Colors

    /// 核心不做字体平滑、按灰度覆盖率画，同样的字重看着比 AppKit 画的细；2026-12-13 用户报「字体可以稍微加粗一点点」。
    /// 中日韩字（苹方常规与中等之间没有别的档）一起加粗。
    nonisolated static let defaultGlyphWeight = 0.25
    /// 会话记录的正文字号（Mac）：照 Claude Code Desktop 的正文档（2026-12-12 用户定「14 配 21」）。
    nonisolated static let transcriptBodySize: CGFloat = 14

    struct Colors {
        var text: MarkdownPlatformColor
        var secondary: MarkdownPlatformColor
        var link: MarkdownPlatformColor
        /// 行内代码、表头的底（半透明的叠到 `surface` 上变成不透明的：核心画表头是一块圆角加一块方的，两块重叠那一截会深一档）。
        var codeBackground: MarkdownPlatformColor
        var codeBorder: MarkdownPlatformColor
        /// 代码块卡片的底（同上）。和 `surface` 一样就是没有底、只剩描边。
        var codeBlock: MarkdownPlatformColor
        var rule: MarkdownPlatformColor
        var quoteBar: MarkdownPlatformColor
        var selection: MarkdownPlatformColor
        var selectionEdge: MarkdownPlatformColor
        var find: MarkdownPlatformColor
        /// 你说的话的气泡（核心补丁 #2，会话记录与聊天）。半透明的叠到 `surface` 上。
        var bubble: MarkdownPlatformColor
        /// 文档底下垫的颜色（核心画在透明的画面上，底色归宿主）。换一面坐整份重取（`document(on:)`）：代码块的底就是它。
        let surface: MarkdownPlatformColor

        /// 所有文档用的颜色，坐在 `surface` 上。气泡哪里都是 `UD.fillSoft`。
        ///
        /// 代码块没有底、只有描边，行内代码和表头只留一层很淡的底（2026-12-11 用户定：渲染内容里不用灰底，用描边）。
        /// 淡到 3%：`UD` 里最淡的 `uw02` 也偏重；气泡里的行内代码还要和气泡分得开。链接用系统的链接色：强调色在深色下
        /// 对底只有 3.2–3.6，正文里的小字不够看。
        static func document(on surface: MarkdownPlatformColor) -> Colors {
            #if canImport(AppKit)
            let link = NSColor.linkColor, quoteBar = NSColor.tertiaryLabelColor, selectionEdge = NSColor.controlAccentColor
            let selection = NSColor.selectedTextBackgroundColor, find = NSColor.findHighlightColor
            #else
            let link = UIColor.link, quoteBar = UIColor.tertiaryLabel, selectionEdge = UIColor.tintColor
            let selection = UIColor.tintColor.withAlphaComponent(0.25), find = UIColor.systemYellow.withAlphaComponent(0.45)
            #endif
            let line = MarkdownPlatformColor(UD.border)
            return Colors(text: MarkdownPlatformColor(UD.text), secondary: MarkdownPlatformColor(UD.text2),
                          link: link, codeBackground: MarkdownPlatformColor(UD.dyn(.white(0.03), .black(0.03))),
                          codeBorder: line, codeBlock: surface, rule: line, quoteBar: quoteBar, selection: selection,
                          selectionEdge: selectionEdge, find: find,
                          bubble: MarkdownPlatformColor(UD.fillSoft), surface: surface)
        }
    }

    /// 正文字号；iOS 按 `appearance` 的「文字大小」。
    func bodySize(in appearance: MarkdownPlatformAppearance) -> CGFloat {
        switch bodySize {
        case .points(let size):
            return size
        case .dynamicType:
            #if canImport(AppKit)
            return Self.transcriptBodySize
            #else
            return UIFont.preferredFont(forTextStyle: .body, compatibleWith: appearance).pointSize
            #endif
        case .scaled(let size):
            #if canImport(AppKit)
            return size
            #else
            return UIFontMetrics(forTextStyle: .body).scaledValue(for: size, compatibleWith: appearance)
            #endif
        }
    }

    /// 一栏实际多宽（视图宽 `width`）。
    func columnWidth(in width: CGFloat) -> CGFloat {
        max(min(columnWidth ?? .infinity, width - pagePadding * 2), 1)
    }

    /// 按 `appearance` 取好颜色交给核心。返回的字体要留到下一次给样式（核心自己也留一份引用）。
    @discardableResult
    func apply(to ctx: UnsafeMutableRawPointer?, appearance: MarkdownPlatformAppearance) -> [MarkdownPlatformFont] {
        let size = bodySize(in: appearance)
        let body = MarkdownPlatformFont.systemFont(ofSize: size)
        let bold = MarkdownPlatformFont.systemFont(ofSize: size, weight: .semibold)
        let heading = MarkdownPlatformFont.systemFont(ofSize: size, weight: .semibold)
        let code = MarkdownPlatformFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let fonts = [body, bold, heading, code]
        let resolve = MarkdownColorResolver(appearance: appearance, surface: colors.surface)
        var style = mdcore_style()
        style.body_size = Double(size)
        style.line_height = lineHeight
        // 核心没有「占满」这一说：给一个比任何窗口都宽的数。
        style.column_width = Double(columnWidth ?? 10_000)
        style.page_padding = Double(pagePadding)
        style.text = resolve.color(colors.text)
        style.secondary = resolve.color(colors.secondary)
        style.link = resolve.color(colors.link)
        style.code_background = resolve.solid(colors.codeBackground)
        style.code_border = resolve.color(colors.codeBorder)
        style.code_block = resolve.solid(colors.codeBlock)
        style.rule = resolve.color(colors.rule)
        style.quote_bar = resolve.color(colors.quoteBar)
        style.selection = resolve.color(colors.selection)
        style.selection_edge = resolve.color(colors.selectionEdge)
        style.find = resolve.color(colors.find)
        style.find_active = style.find
        style.token = style.selection
        style.token_hover = style.selection
        // 不透明（描边才画满一圈）：`UD.fillSoft` 是半透明的，先叠到 `surface` 上。
        style.bubble = resolve.solid(colors.bubble)
        style.glyph_weight = glyphWeight
        let scale = (0..<6).map { $0 < headingScale.count ? headingScale[$0] : 0 }
        style.heading_scale = (scale[0], scale[1], scale[2], scale[3], scale[4], scale[5])
        MarkdownSyntaxPalette.fill(&style, dark: resolve.isDark)
        style.body_font = UnsafeRawPointer(Unmanaged.passUnretained(body).toOpaque())
        style.bold_font = UnsafeRawPointer(Unmanaged.passUnretained(bold).toOpaque())
        style.heading_font = UnsafeRawPointer(Unmanaged.passUnretained(heading).toOpaque())
        style.code_font = UnsafeRawPointer(Unmanaged.passUnretained(code).toOpaque())
        withExtendedLifetime(fonts) { mdcore_set_style(ctx, &style) }
        return fonts
    }
}

/// 代码块的语法高亮（核心按语言给代码的字分角色，`mdcore_style.code`）：颜色取 App 现有的那一套（`SyntaxColorRole`，
/// 编辑器与 iOS 的代码预览同一组色值，深 = VS Code Dark+，浅 = Light+）。
nonisolated enum MarkdownSyntaxPalette {
    /// 核心的 13 个角色（`mdcore.h`：keyword、string、comment、doc keyword、number、type、builtin、declaration、
    /// function、variable、preprocessor、attribute、url）各取哪一种颜色。
    static let roles: [SyntaxColorRole] = [
        .keyword, .string, .comment, .storageType, .number, .type, .constant, .function,
        .function, .variable, .keyword, .variable, .string,
    ]

    static func fill(_ style: inout mdcore_style, dark: Bool) {
        withUnsafeMutableBytes(of: &style.code) { raw in
            let colors = raw.bindMemory(to: mdcore_color.self)
            for (index, role) in roles.enumerated() where index < colors.count {
                let hex = dark ? role.hex.dark : role.hex.light
                colors[index] = mdcore_color(r: UInt8((hex >> 16) & 0xFF), g: UInt8((hex >> 8) & 0xFF),
                                             b: UInt8(hex & 0xFF), a: 255)
            }
        }
    }
}

/// 按一种外观把平台颜色取成核心要的 8 位 sRGB。
private struct MarkdownColorResolver {
    let appearance: MarkdownPlatformAppearance
    let surface: MarkdownPlatformColor

    var isDark: Bool {
        #if canImport(AppKit)
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        #else
        appearance.userInterfaceStyle == .dark
        #endif
    }

    nonisolated private static func byte(_ value: CGFloat) -> UInt8 { UInt8((min(max(value, 0), 1) * 255).rounded()) }

    func color(_ color: MarkdownPlatformColor) -> mdcore_color {
        #if canImport(AppKit)
        var result = mdcore_color(r: 0, g: 0, b: 0, a: 255)
        appearance.performAsCurrentDrawingAppearance {
            guard let rgb = color.usingColorSpace(.sRGB) else { return }
            result = mdcore_color(r: Self.byte(rgb.redComponent), g: Self.byte(rgb.greenComponent),
                                  b: Self.byte(rgb.blueComponent), a: Self.byte(rgb.alphaComponent))
        }
        return result
        #else
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.resolvedColor(with: appearance).getRed(&r, green: &g, blue: &b, alpha: &a)
        return mdcore_color(r: Self.byte(r), g: Self.byte(g), b: Self.byte(b), a: Self.byte(a))
        #endif
    }

    /// 半透明的颜色先叠到 `surface` 上变成不透明的。
    func solid(_ color: MarkdownPlatformColor) -> mdcore_color {
        #if canImport(AppKit)
        var result = mdcore_color(r: 0, g: 0, b: 0, a: 255)
        appearance.performAsCurrentDrawingAppearance {
            guard let top = color.usingColorSpace(.sRGB), let under = surface.usingColorSpace(.sRGB) else { return }
            let a = top.alphaComponent
            func byte(_ over: CGFloat, _ base: CGFloat) -> UInt8 { Self.byte(over * a + base * (1 - a)) }
            result = mdcore_color(r: byte(top.redComponent, under.redComponent), g: byte(top.greenComponent, under.greenComponent),
                                  b: byte(top.blueComponent, under.blueComponent), a: 255)
        }
        return result
        #else
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        color.resolvedColor(with: appearance).getRed(&r, green: &g, blue: &b, alpha: &a)
        surface.resolvedColor(with: appearance).getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        return self.color(UIColor(red: r * a + br * (1 - a), green: g * a + bg * (1 - a), blue: b * a + bb * (1 - a), alpha: 1))
        #endif
    }
}
