#if canImport(AppKit)
import AppKit
import os
import SwiftUI

/// 会话记录的正文和工具行用的字：拉丁字母是 SF 的可变字重 380（比常规细一档），中日韩字用常规体。
///
/// 2026-12-12 用户报「字体偏粗」。Claude 桌面版的正文是字重 380：浏览器按 CSS 的规则给 380 找字重，苹方没有 380，
/// 落到细体（300）。照着配了一版，用户同日又报「300 的字重实在太轻」，中文退回常规体（Codex、Antigravity 的中文也是
/// 苹方常规），只留拉丁字母的 380。苹方不是可变字体，常规和细体之间没有别的档。
/// 不是平滑的问题：macOS 屏幕上的字本来就不做平滑（单色文字的图层是 A8 遮罩，读过真实图层的位图，关不关平滑像素一样），
/// 粗细只能靠字重。行高和常规体相同，正文仍是 14 配 21。
nonisolated enum ReadingFont {
    static let weight: CGFloat = 380

    /// 可变字重轴 'wght'。
    private static let weightAxis = 0x7767_6874

    static func nsFont(size: CGFloat, languages: [String] = Locale.preferredLanguages) -> NSFont {
        let base = NSFont.systemFont(ofSize: size)
        var attributes: [NSFontDescriptor.AttributeName: Any] = [
            NSFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [weightAxis: weight],
        ]
        let cascade = cjkFaces(for: languages).map { NSFontDescriptor(name: $0, size: size) }
        if !cascade.isEmpty {
            attributes[NSFontDescriptor.AttributeName(rawValue: kCTFontCascadeListAttribute as String)] = cascade
        }
        return NSFont(descriptor: base.fontDescriptor.addingAttributes(attributes), size: size) ?? base
    }

    /// 工具行每次重画都要，按字号存一份（界面语言改了要重启 App，不用跟着变）。
    static func font(size: CGFloat) -> Font {
        cache.withLock { fonts in
            if let font = fonts[size] { return font }
            let font = Font(nsFont(size: size) as CTFont)
            fonts[size] = font
            return font
        }
    }

    private static let cache = OSAllocatedUnfairLock(initialState: [CGFloat: Font]())

    /// 加粗、倾斜时用：去掉字重和后备字体，回到系统字体再加特征，不然粗体还是 380。
    static func plain(_ font: NSFont) -> NSFont {
        let descriptor = font.fontDescriptor
        let names = [kCTFontVariationAttribute, kCTFontCascadeListAttribute].map { NSFontDescriptor.AttributeName(rawValue: $0 as String) }
        guard names.contains(where: { descriptor.object(forKey: $0) != nil }) else { return font }
        return NSFont.systemFont(ofSize: font.pointSize)
    }

    /// 后备字体的顺序：界面语言在前（繁体中文用繁体字形），其余的跟在后面，韩文排最后（苹方没有谚文）。
    private static func cjkFaces(for languages: [String]) -> [String] {
        let chinese = languages.first { $0.hasPrefix("zh") }
        let traditional = chinese.map { $0.contains("Hant") || $0.hasSuffix("TW") || $0.hasSuffix("HK") || $0.hasSuffix("MO") } ?? false
        var faces = traditional ? ["PingFangTC-Regular", "PingFangSC-Regular"] : ["PingFangSC-Regular", "PingFangTC-Regular"]
        if languages.first?.hasPrefix("ja") == true { faces.insert("HiraginoSans-W3", at: 0) }
        faces.append("AppleSDGothicNeo-Regular")
        return faces.filter { NSFont(name: $0, size: 12) != nil }
    }
}
#endif
