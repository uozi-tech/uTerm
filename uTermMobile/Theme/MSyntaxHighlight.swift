import SwiftUI
import UIKit

/// iOS 的代码高亮：token 由共享的 `SyntaxTokenizer` 切（和 Mac 同一套 tree-sitter / 规则），颜色按共享的
/// `SyntaxColorRole` 色值随深浅色外观取。没上色的文字（以及 `.other`）不带颜色属性，跟视图的前景色走。
nonisolated enum MSyntaxHighlight {
    /// 高亮后的文字。`language` 是 grammar id（`LanguageDetector` 那套名字）；认不得的语言原样返回、不带颜色。
    /// 不在主线程也能调（文件预览在后台线程上高亮）。
    static func attributed(_ code: String, language: String) -> AttributedString {
        let tokens = SyntaxTokenizer.tokens(in: code, language: language)
        let text = code as NSString
        let runs = SyntaxHighlightRuns.runs(tokens, length: text.length)
        guard !runs.isEmpty else { return AttributedString(code) }
        // 一段一段拼：按 NSRange 在整串上逐个设属性，每次都要从头数下标。
        var result = AttributedString()
        var cursor = 0
        for run in runs {
            if run.range.location > cursor {
                result.append(AttributedString(text.substring(with: NSRange(location: cursor,
                                                                             length: run.range.location - cursor))))
            }
            var piece = AttributedString(text.substring(with: run.range))
            if let color = color(for: run.role) { piece.foregroundColor = color }
            result.append(piece)
            cursor = NSMaxRange(run.range)
        }
        if cursor < text.length {
            result.append(AttributedString(text.substring(from: cursor)))
        }
        return result
    }

    /// 给 UIKit 文本视图用的同一份结果。一处都没上色（认不得的语言、纯文本）时返回 nil。
    static func platformAttributed(_ code: String, language: String) -> NSAttributedString? {
        let result = NSMutableAttributedString(string: code)
        var isColored = false
        for run in SyntaxHighlightRuns.runs(SyntaxTokenizer.tokens(in: code, language: language), length: result.length) {
            guard let color = platformColors[run.role] else { continue }
            result.addAttribute(.foregroundColor, value: color, range: run.range)
            isColored = true
        }
        return isColored ? NSAttributedString(attributedString: result) : nil
    }

    static func color(for role: SyntaxColorRole) -> Color? {
        colors[role]
    }

    private static let colors = platformColors.mapValues { Color(uiColor: $0) }

    private static let platformColors: [SyntaxColorRole: UIColor] = {
        var table: [SyntaxColorRole: UIColor] = [:]
        for role in SyntaxColorRole.allCases where role != .other {
            let (dark, light) = role.hex
            table[role] = UIColor { traits in rgb(traits.userInterfaceStyle == .dark ? dark : light) }
        }
        return table
    }()

    private static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1)
    }
}

/// 聊天 / Markdown 代码块的高亮缓存：代码块在 body 里求，列表每次重排都会再问一遍已落定的那几块。
@MainActor
enum MCodeBlockHighlighter {
    private final class Box {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 128
        return cache
    }()

    /// 围栏上的语言认不得时返回 nil（调用方照旧画纯文本）。
    static func attributed(code: String, fenceTag: String?) -> AttributedString? {
        guard let language = LanguageDetector.language(forFenceTag: fenceTag) else { return nil }
        let key = "\(language)\u{0}\(code)" as NSString
        if let cached = cache.object(forKey: key) { return cached.value }
        let highlighted = MSyntaxHighlight.attributed(code, language: language)
        cache.setObject(Box(highlighted), forKey: key)
        return highlighted
    }
}
