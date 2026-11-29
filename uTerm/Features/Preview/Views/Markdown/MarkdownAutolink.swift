import Foundation

/// 正文里没写成 Markdown 链接的网址、文件路径：认出来，交给渲染器做成可点的链接（`MDInlineView`）。
///
/// - 网址：`http(s)://…`，所有聊天、对话记录都认（模型常直接写网址，不包成 `[文字](网址)`）。
/// - 路径：只有调用方打开了才认（`EnvironmentValues.markdownPathLinks`，控制台的聊天）。点了经 `pathURL` 编码的
///   `uterm-path:` 交给调用方的 `openURL` 去解析、打开。规则尽量保守，宁可漏认、不要把普通文字认成路径：
///   - 绝对路径（`/a/b`、带扩展名的 `/a.txt`；`/compact` 这种只有一段、没有扩展名的是斜杠命令，不认）、`~/…`；
///   - 相对路径要带 `/`、最后一段有扩展名（`internal/cert/issue.go:120`），第一段带点的当域名不认（`github.com/x`），
///     分支名这种没有扩展名的（`fix/2150-seed`）不认；
///   - 只有文件名（`go.mod`）只在行内代码里认（正文里 `v3.0.8`、`e.g.` 一类太多）。
///   末尾的 `:行号` / `:行号:列号` 留在路径里，打开时去掉（`TerminalLinkPath`）。
nonisolated enum MarkdownAutolink: Equatable {
    case web(URL)
    case path(String)

    static let pathScheme = "uterm-path"

    /// 一段正文切成「文字 / 链接」交替的几段。`paths` = 也认路径。
    static func segments(in text: String, paths: Bool) -> [(text: String, link: MarkdownAutolink?)] {
        // 不认路径时只认 `http(s)://`：没有 `://` 的整段直接是文字，不逐字切词（长回复里绝大多数段落走这里）。
        if !paths, !text.contains("://") { return [(text, nil)] }
        var result: [(String, MarkdownAutolink?)] = []
        var plain = ""
        var token = ""
        func flushToken() {
            guard !token.isEmpty else { return }
            let core = TerminalLinkDetector.trimmingDelimiters(token)
            if !core.isEmpty, let link = classify(core, paths: paths, allowsBareFileName: false),
               let range = token.range(of: core) {
                plain += token[..<range.lowerBound]
                if !plain.isEmpty { result.append((plain, nil)); plain = "" }
                result.append((core, link))
                plain += token[range.upperBound...]
            } else {
                plain += token
            }
            token = ""
        }
        for character in text {
            if character.isWhitespace || separators.contains(character) {
                flushToken()
                plain.append(character)
            } else {
                token.append(character)
            }
        }
        flushToken()
        if !plain.isEmpty { result.append((plain, nil)) }
        return result
    }

    /// 一整段行内代码是不是链接（只看整段：代码里一部分是路径的不拆）。
    static func inlineCode(_ code: String, paths: Bool) -> MarkdownAutolink? {
        let text = code.trimmingCharacters(in: .whitespaces)
        guard !text.contains(where: \.isWhitespace) else { return nil }
        return classify(text, paths: paths, allowsBareFileName: true)
    }

    /// 点链接时交给 `openURL` 的地址。
    var url: URL? {
        switch self {
        case .web(let url): return url
        case .path(let raw):
            var components = URLComponents()
            components.scheme = Self.pathScheme
            components.path = raw
            return components.url
        }
    }

    /// `uterm-path:` 地址里的路径（原样，可能带 `:行号`）；不是这种地址为 nil。
    static func path(from url: URL) -> String? {
        guard url.scheme == pathScheme else { return nil }
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? ""
        return path.isEmpty ? nil : path
    }

    static func classify(_ text: String, paths: Bool, allowsBareFileName: Bool) -> MarkdownAutolink? {
        switch TerminalLink.classify(text) {
        case .web(let url):
            let lower = text.lowercased()
            return lower.hasPrefix("http://") || lower.hasPrefix("https://") ? .web(url) : nil
        case .unsupported:
            return nil
        case .path(let raw):
            guard paths, isPathLike(raw, allowsBareFileName: allowsBareFileName) else { return nil }
            return .path(raw)
        }
    }

    static func isPathLike(_ raw: String, allowsBareFileName: Bool) -> Bool {
        let path = TerminalLinkPath.strippingLineSuffix(raw)
        guard !path.isEmpty, path.count <= 1024, !path.contains("://") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let last = components.last else { return false }
        let hasExtension = Self.hasExtension(String(last))
        if path.hasPrefix("~/") { return components.count >= 2 }
        if path.hasPrefix("/") { return components.count >= 2 || hasExtension }
        guard TerminalLinkPath.need(path) == .workingDirectory else { return false }
        if !path.contains("/") { return allowsBareFileName && hasExtension }
        let first = String(components.first ?? "")
        if first != ".", first != "..", first.contains(".") { return false }   // github.com/…
        return hasExtension
    }

    private static func hasExtension(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        return !stem.isEmpty && (1 ... 8).contains(ext.count)
            && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } && !ext.allSatisfy(\.isNumber)
    }

    /// 词与词之间除了空白还有这些（中文句子里网址、路径前后常常不空格）。
    private static let separators: Set<Character> = ["，", "。", "；", "：", "！", "？", "、", "（", "）", "「", "」",
                                                     "『", "』", "“", "”", "‘", "’", "《", "》", "【", "】"]
}
