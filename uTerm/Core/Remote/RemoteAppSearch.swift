import Foundation

/// 「打开 App」的搜索：像聚焦一样，打几个字母就把想要的排到第一个。
///
/// 一个 App 有好几个名字（访达里的「微信」、文件名「WeChat」），中文名另按拼音能搜到：`wx`、`weixin`、`微` 都行。
nonisolated struct RemoteAppSearch: Sendable {
    private struct Entry: Sendable {
        var app: RemoteDesktopApp
        var names: [Name]
    }

    /// 一个名字拆成能比的几样。
    private struct Name: Sendable {
        /// 原样（折叠大小写、音标、全半角），去掉空白和标点：「visualstudiocode」「微信」。
        var plain: String
        /// 逐词：「visual」「studio」「code」；汉字一个字一个拼音：「wei」「xin」。
        var words: [String]
        var joined: String { words.joined() }
        var initials: String { String(words.compactMap(\.first)) }
    }

    private let entries: [Entry]

    init(_ apps: [RemoteDesktopApp]) {
        entries = apps.map { app in
            Entry(app: app, names: ([app.name] + (app.aliases ?? [])).map { name in
                Name(plain: Self.compact(name), words: Self.words(name))
            })
        }
    }

    /// 匹配的 App，最像的在前；一样像的保持原来的顺序。空白查询返回全部。
    func results(_ query: String) -> [RemoteDesktopApp] {
        let needle = Self.compact(query)
        guard !needle.isEmpty else { return entries.map(\.app) }
        return entries.enumerated()
            .compactMap { index, entry -> (rank: Int, index: Int, app: RemoteDesktopApp)? in
                entry.names.compactMap { Self.rank($0, needle) }.min().map { ($0, index, entry.app) }
            }
            .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
            .map(\.app)
    }

    /// 越小越像：整个名字 → 名字开头 → 后面某个词开头 → 各词首字母 → 名字中间。nil = 不匹配。
    private static func rank(_ name: Name, _ needle: String) -> Int? {
        let joined = name.joined
        if name.plain == needle || joined == needle { return 0 }
        if name.plain.hasPrefix(needle) || joined.hasPrefix(needle) { return 1 }
        if name.words.indices.dropFirst().contains(where: { name.words[$0...].joined().hasPrefix(needle) }) { return 2 }
        if name.initials.hasPrefix(needle) { return 3 }
        if name.plain.contains(needle) { return 4 }
        return nil
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    private static func compact(_ text: String) -> String {
        fold(text).filter { $0.isLetter || $0.isNumber }
    }

    /// 按空白、标点、驼峰切词（「DingTalk」→ ding、talk；「VLC」不切），汉字每个字换成拼音单独成词。
    private static func words(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        func flush() {
            if !current.isEmpty { words.append(fold(current)) }
            current = ""
        }
        for character in text {
            if isHan(character) {
                flush()
                let latin = String(character).applyingTransform(.toLatin, reverse: false) ?? String(character)
                words.append(fold(latin))
            } else if character.isLetter || character.isNumber {
                if character.isUppercase, current.last?.isLowercase == true { flush() }
                current.append(character)
            } else {
                flush()
            }
        }
        flush()
        return words
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.first.map { $0.properties.isIdeographic } ?? false
    }
}
