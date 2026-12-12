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

    /// 别的字号（记录里的代码块按正文推导，见 `MarkdownStyle.codeBlock`）。
    static func font(size: CGFloat) -> NSFont {
        size == font.pointSize ? font : NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    private static let results: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 128
        return cache
    }()

    static func attributed(code: String, language: String?, size: CGFloat? = nil) -> AttributedString {
        let font = size.map(font(size:)) ?? font
        let key = "\(language ?? "")\u{0}\(font.pointSize)\u{0}\(code)" as NSString
        if let cached = results.object(forKey: key) { return AttributedString(cached) }
        let highlighted = highlight(code: code, language: language, font: font)
        results.setObject(highlighted, forKey: key)
        return AttributedString(highlighted)
    }

    /// 没上色的样子：字体、底色同上了色的，大小不变。
    static func plain(_ code: String, size: CGFloat? = nil) -> AttributedString {
        AttributedString(NSAttributedString(string: code, attributes: [.font: size.map(font(size:)) ?? font,
                                                                       .foregroundColor: EditorTheme.foreground]))
    }

    /// 现在高亮这门语言不用等（见 `GrammarRegistry.isWarm`）。认不得的语言不上色，也不用等。
    static func isReady(language: String?) -> Bool {
        guard let id = LanguageDetector.language(forFenceTag: language) else { return true }
        return GrammarRegistry.isWarm(id)
    }

    private static var warmUps: [String: Task<Void, Never>] = [:]

    /// 在后台把这门语言的高亮查询编译好，编译完返回。同一门语言同时只编译一次。
    static func warmUp(language: String?) async {
        guard let id = LanguageDetector.language(forFenceTag: language), !GrammarRegistry.isWarm(id) else { return }
        let task = warmUps[id] ?? Task.detached(priority: .userInitiated) { _ = GrammarRegistry.query(for: id) }
        warmUps[id] = task
        await task.value
        warmUps[id] = nil
    }

    private static func highlight(code: String, language: String?, font: NSFont) -> NSAttributedString {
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
