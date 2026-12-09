// uTerm/Editor/Highlighting/CodeHighlighter.swift
import Foundation
import AppKit

/// 把一段代码同步高亮成 AttributedString（聊天代码块用，一次性、不增量）。
/// 切 token 用共享的 `SyntaxTokenizer`（围栏语言先经 `LanguageDetector.language(forFenceTag:)` 认），
/// 颜色取 `EditorTheme`。认不得的语言 / 解析失败 → 返回纯等宽文本（无色）。
///
/// 结果按（语言, 代码）缓存、查询按语言编译一次：`ChatCodeBlock` 在 body 里调用，
/// 聊天列表每次重排都会重求已落定代码块的 body。
@MainActor
enum CodeHighlighter {
    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private static let results: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 128
        return cache
    }()

    static func attributed(code: String, language: String?) -> AttributedString {
        let key = "\(language ?? "")\u{0}\(code)" as NSString
        if let cached = results.object(forKey: key) { return AttributedString(cached) }
        let highlighted = highlight(code: code, language: language)
        results.setObject(highlighted, forKey: key)
        return AttributedString(highlighted)
    }

    private static func highlight(code: String, language: String?) -> NSAttributedString {
        let base = NSMutableAttributedString(
            string: code,
            attributes: [.font: font, .foregroundColor: EditorTheme.foreground])
        guard let id = LanguageDetector.language(forFenceTag: language) else { return base }
        for token in SyntaxTokenizer.tokens(in: code, language: id) {
            base.addAttribute(.foregroundColor, value: EditorTheme.color(for: token.captureName), range: token.range)
        }
        return base
    }
}
