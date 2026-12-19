import Foundation

/// 正文里没写成 Markdown 链接的网址、文件路径：认出来，写成可点的链接（`markdown(_:paths:)` 写进文档）。
///
/// - 网址：`http(s)://…`，所有聊天、对话记录都认（模型常直接写网址，不包成 `[文字](网址)`）。
/// - 路径：只有调用方要了才认（`paths`，控制台的聊天）。点了经 `pathURL` 编码的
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
        if !paths, !text.containsBytes("://") { return [(text, nil)] }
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

/// 把一篇 Markdown 里没写成链接的网址、文件路径写成显式的链接（拼文档时的一步，`AgentTranscriptDocument`）。
///
/// 核心（md4c）自己认裸网址，但要求前面是空白或 `(`、`{`、`[`：中文里「见：https://…」「（https://…」认不出来；文件路径它不认。
/// 所以网址也在这里写成链接。围栏代码块、已经是链接的、尖括号自动链接、行内代码里不是链接的，都原样不动。
nonisolated extension MarkdownAutolink {
    /// `paths`：文件路径也写成链接（Mac 的控制台）。
    static func markdown(_ text: String, paths: Bool) -> String {
        // 大多数回复里没有网址：整段原样返回，不逐行切（流式的末尾一条每来一片就要过一遍）。
        guard paths ? text.containsBytes("/") || text.containsBytes("`") : text.containsBytes("://") else { return text }
        var result: [Substring] = []
        var fence: (character: Character, count: Int)?
        var changed = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop { $0 == " " }
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let run = trimmed.prefix { $0 == marker }.count
                if run >= 3 {
                    if let open = fence {
                        if open.character == marker, run >= open.count { fence = nil }
                    } else {
                        fence = (marker, run)
                    }
                    result.append(line)
                    continue
                }
            }
            // 围栏里、缩进代码、链接的定义（`[名字]: https://…`）、没有要认的东西的行：原样。
            if fence != nil || line.hasPrefix("    ") || isLinkDefinition(trimmed) || (!paths && !line.containsBytes("://")) {
                result.append(line)
                continue
            }
            let linked = markdownLine(String(line), paths: paths)
            if linked != line { changed = true }
            result.append(Substring(linked))
        }
        return changed ? result.joined(separator: "\n") : text
    }

    /// 一行（不在围栏里）：行内代码、已有的链接原样；别的地方的网址、路径写成链接；整段行内代码是路径的整段做成链接。
    private static func markdownLine(_ line: String, paths: Bool) -> String {
        var output = ""
        var index = line.startIndex
        var plain = ""
        func flushPlain() {
            guard !plain.isEmpty else { return }
            for segment in segments(in: plain, paths: paths) {
                if let link = segment.link, let url = link.url {
                    output += "[" + escaped(segment.text) + "](<" + destination(url) + ">)"
                } else {
                    output += segment.text
                }
            }
            plain = ""
        }
        while index < line.endIndex {
            let character = line[index]
            if character == "`" {
                // 行内代码：同样长的一串反引号收尾；收不了就当普通字。
                let run = line[index...].prefix { $0 == "`" }
                let after = line.index(index, offsetBy: run.count)
                if let close = line[after...].range(of: String(run)) {
                    flushPlain()
                    let code = String(line[after..<close.lowerBound])
                    let span = String(line[index..<close.upperBound])
                    if let link = inlineCode(code, paths: paths), let url = link.url {
                        output += "[" + span + "](<" + destination(url) + ">)"
                    } else {
                        output += span
                    }
                    index = close.upperBound
                    continue
                }
                plain += String(run)
                index = after
                continue
            }
            if character == "[", let end = existingLinkEnd(in: line, from: index) {
                flushPlain()
                output += line[index..<end]
                index = end
                continue
            }
            if character == "<", let close = line[index...].firstIndex(of: ">"),
               line[line.index(after: index)..<close].contains(":") {
                flushPlain()
                output += line[index...close]
                index = line.index(after: close)
                continue
            }
            // 表格的竖线、加粗的星号是标记，不是网址的一部分（`|https://…|说明|`、`**https://…**`）。
            if character == "|" || character == "*" {
                flushPlain()
                output.append(character)
            } else {
                plain.append(character)
            }
            index = line.index(after: index)
        }
        flushPlain()
        return output
    }

    private static func isLinkDefinition(_ line: Substring) -> Bool {
        guard line.first == "[", let close = line.firstIndex(of: "]") else { return false }
        let next = line.index(after: close)
        return next < line.endIndex && line[next] == ":"
    }

    /// `[文字](地址)` 或 `![文字](地址)` 的末尾（`index` 指着 `[`）；不是链接为 nil。
    private static func existingLinkEnd(in line: String, from index: String.Index) -> String.Index? {
        guard let closeText = line[index...].firstIndex(of: "]") else { return nil }
        let open = line.index(after: closeText)
        guard open < line.endIndex, line[open] == "(", let closeURL = line[open...].firstIndex(of: ")") else { return nil }
        return line.index(after: closeURL)
    }

    /// 链接文字里会被当成标记的字符前面加反斜杠。
    private static func escaped(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\[]*_`<>".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    /// 尖括号地址里不能有的字符编码掉。
    private static func destination(_ url: URL) -> String {
        url.absoluteString.replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E")
            .replacingOccurrences(of: " ", with: "%20")
    }
}
