import Foundation

/// 整份会话记录拼成的一篇 Markdown（两端共用，纯值）：Metal 渲染（markdown-core，`AgentTranscriptMetalView`）整份画成一个文档，
/// 拿的就是这一篇。同时记下每一行（`AgentTranscriptLayout.Row`）在源码里占哪一段（UTF-8 字节，`mdcore.h` 的偏移都按字节），
/// 展开、收起一行时只把那一段换掉（`mdcore_replace_text`），核心只重排改了的块。
///
/// 现在是原型（阶段 3），各种行先都用 Markdown 表达，样子不求和现在的记录一样：
/// - 回答：原文照放。
/// - 你说的话、命令：放进引用块（核心把引用里的字画成次要色；气泡等补丁，阶段 4）。
/// - 工具调用、思考、命令输出、压缩摘要：一行字，开头的「▸ 标题」是链接 `uterm://expand/<键>`，点了展开；
///   展开的内容是代码块（思考是引用块）。工具组展开成一个列表，每次调用一项，各自还能展开。
/// - 通知、图片、太大没读的：一行普通字。
///
/// 行与行之间空一行。每一段（这一行的 Markdown 加后面的空行）首尾相接、铺满整篇，区间按顺序排着。
nonisolated struct AgentTranscriptDocument: Sendable {
    /// 界面上的几句字（都是已有的文案）。`AgentHistoryText` 在主线程上，由调用方取好交进来。
    nonisolated struct Labels: Sendable {
        var thinking: String
        var output: String
        var result: String
        var image: String
        var contextCompacted: String
        var compactSummary: String
        var failed: String
        var toolGroup: @Sendable (Int) -> String
        var oversized: @Sendable (Int) -> String

        /// 测试与没有界面语言要求的地方：中文原文。
        static let plain = Labels(
            thinking: "思考", output: "输出", result: "结果", image: "图片（不显示）",
            contextCompacted: "上下文已压缩", compactSummary: "压缩摘要", failed: "出错",
            toolGroup: { "\($0) 次工具调用" }, oversized: { "这条记录太大（\($0) 字节），没有显示" })
    }

    /// 换掉一段：`start..<end` 是换之前那篇里的字节，`text` 是换上去的。
    nonisolated struct Edit: Equatable, Sendable {
        let start: Int
        let end: Int
        let text: String
    }

    private(set) var rowIDs: [String]
    /// 每一行的 Markdown（含后面的空行）。
    private(set) var parts: [String]
    /// 每一段从第几个字节起（`parts` 的前缀和），多一个元素 = 全篇的长度。
    private var starts: [Int]
    /// 展开了哪些（键见 `AgentTranscriptDocument.openKey` / `AgentToolGroup.expansionKey`）。
    private(set) var expanded: Set<String>
    /// 键 → 用到它的那一行（第几行）。
    private var keyRows: [String: Int]
    private let rows: [AgentTranscriptLayout.Row]
    private let labels: Labels

    init(rows: [AgentTranscriptLayout.Row], expanded: Set<String> = [], labels: Labels = .plain) {
        self.rows = rows
        self.labels = labels
        self.expanded = expanded
        rowIDs = rows.map(\.id)
        parts = []
        parts.reserveCapacity(rows.count)
        keyRows = [:]
        for (index, row) in rows.enumerated() {
            var writer = Writer(labels: labels, expanded: expanded)
            writer.write(row)
            parts.append(writer.text + "\n\n")
            for key in writer.keys { keyRows[key] = index }
        }
        starts = Self.prefixSums(parts)
    }

    /// 整篇。
    var markdown: String { parts.joined() }
    var byteCount: Int { starts.last ?? 0 }

    /// 这一行在整篇里占的字节。
    func range(ofRow id: String) -> Range<Int>? {
        guard let index = rowIDs.firstIndex(of: id) else { return nil }
        return starts[index]..<starts[index + 1]
    }

    /// 这个字节落在哪一行。
    func rowID(atByte offset: Int) -> String? {
        guard offset >= 0, offset < byteCount else { return nil }
        // 最后一个不大于 offset 的起点。
        var low = 0, high = rowIDs.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return rowIDs[low]
    }

    /// 展开或收起一块：只重写它所在的那一行，返回要换掉的那一段。不认识的键返回 nil。
    mutating func toggle(_ key: String) -> Edit? {
        guard let index = keyRows[key] else { return nil }
        if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
        var writer = Writer(labels: labels, expanded: expanded)
        writer.write(rows[index])
        let text = writer.text + "\n\n"
        let edit = Edit(start: starts[index], end: starts[index + 1], text: text)
        parts[index] = text
        for key in writer.keys { keyRows[key] = index }
        let delta = text.utf8.count - (edit.end - edit.start)
        if delta != 0 {
            for later in (index + 1)..<starts.count { starts[later] += delta }
        }
        return edit
    }

    private static func prefixSums(_ parts: [String]) -> [Int] {
        var starts = [0]
        starts.reserveCapacity(parts.count + 1)
        var total = 0
        for part in parts {
            total += part.utf8.count
            starts.append(total)
        }
        return starts
    }

    // MARK: 链接

    static let expandScheme = "uterm"
    static let expandHost = "expand"

    /// 一块展开内容的键：单条消息（工具调用、思考、输出、压缩摘要）用它，同现在的记录（`AgentTranscriptKey.open`）。
    static func openKey(_ itemID: String) -> String { "\(itemID).open" }

    static func link(forKey key: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let escaped = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
        return "\(expandScheme)://\(expandHost)/\(escaped)"
    }

    /// 链接是展开链接就给出它的键。
    static func expansionKey(fromLink link: String) -> String? {
        let prefix = "\(expandScheme)://\(expandHost)/"
        guard link.hasPrefix(prefix) else { return nil }
        return String(link.dropFirst(prefix.count)).removingPercentEncoding
    }
}

// MARK: - 一行写成 Markdown

private nonisolated struct Writer {
    let labels: AgentTranscriptDocument.Labels
    let expanded: Set<String>
    var text = ""
    /// 这一行用到的展开键。
    var keys: [String] = []

    mutating func write(_ row: AgentTranscriptLayout.Row) {
        switch row.entry {
        case .item(let item):
            write(item)
        case .tools(let group):
            writeGroup(group)
        }
    }

    private mutating func write(_ item: AgentTranscriptItem) {
        switch item.kind {
        case .userText(let value):
            text = Markup.quote(Markup.closingFences(value))
        case .assistantText(let value):
            text = Markup.closingFences(value)
        case .command(let command):
            text = Markup.quote(Markup.fence(command))
        case .commandOutput(let output):
            let key = AgentTranscriptDocument.openKey(item.id)
            text = disclosure(key: key, title: labels.output, subtitle: output.firstLine, subtitleIsCode: true)
            if expanded.contains(key) { text += "\n\n" + Markup.fence(output.text) }
        case .notice(let value):
            text = Markup.escaped(Markup.oneLine(value))
        case .thinking(let thinking):
            let key = AgentTranscriptDocument.openKey(item.id)
            text = disclosure(key: key, title: labels.thinking, subtitle: thinking.firstLine, subtitleIsCode: false)
            if expanded.contains(key) {
                let body = thinking.text.trimmingCharacters(in: .whitespacesAndNewlines) + (thinking.isClipped ? "\n…" : "")
                text += "\n\n" + Markup.quote(Markup.closingFences(body))
            }
        case .toolCall, .toolResult:
            text = toolLine(item)
        case .image:
            text = Markup.escaped(labels.image)
        case .compactSummary(let summary):
            let key = AgentTranscriptDocument.openKey(item.id)
            text = "---\n\n" + Markup.escaped(labels.contextCompacted) + "\n\n"
                + disclosure(key: key, title: labels.compactSummary, subtitle: summary.firstLine, subtitleIsCode: false)
            if expanded.contains(key) { text += "\n\n" + Markup.fence(summary.text) }
        case .oversized(let bytes):
            text = Markup.escaped(labels.oversized(bytes))
        case .usage:
            text = ""
        }
    }

    /// 一次工具调用：一行，展开是参数与结果（代码块）。`indent` 给工具组的列表项用。
    private mutating func toolLine(_ item: AgentTranscriptItem) -> String {
        let key = AgentTranscriptDocument.openKey(item.id)
        switch item.kind {
        case .toolCall(let call):
            let shown = AgentToolPresentation(call)
            let isOpen = expanded.contains(key)
            // 结果值不值得给（`showsResult`）要把整份结果过一遍：有参数可展开、又没展开的，不必看。
            let result = isOpen || shown.detail.isEmpty ? call.result.flatMap { shown.showsResult($0) ? $0 : nil } : nil
            let expandable = !shown.detail.isEmpty || result != nil
            var line = expandable
                ? disclosure(key: key, title: shown.label, subtitle: shown.target, subtitleIsCode: shown.targetIsCode)
                : Markup.escaped(shown.label) + subtitle(shown.target, isCode: shown.targetIsCode)
            if call.result?.isError == true { line += " · **" + Markup.escaped(labels.failed) + "**" }
            if expandable, isOpen {
                let detail = [shown.detail, result?.content.text ?? ""].filter { !$0.isEmpty }
                line += "\n\n" + Markup.fence(detail.joined(separator: "\n\n"))
            }
            return line
        case .toolResult(let result):
            var line = disclosure(key: key, title: labels.result, subtitle: result.content.firstLine, subtitleIsCode: true)
            if result.isError { line += " · **" + Markup.escaped(labels.failed) + "**" }
            if expanded.contains(key) { line += "\n\n" + Markup.fence(result.content.text) }
            return line
        default:
            return ""
        }
    }

    /// 连续几次工具调用：一行，展开是列表，每次调用一项（各自还能展开）。
    private mutating func writeGroup(_ group: AgentToolGroup) {
        let key = group.expansionKey
        text = disclosure(key: key, title: labels.toolGroup(group.items.count), subtitle: group.summary, subtitleIsCode: false)
        if group.hasError { text += " · **" + Markup.escaped(labels.failed) + "**" }
        guard expanded.contains(key) else { return }
        var list: [String] = []
        for item in group.items {
            let line = toolLine(item)
            // 列表项里的后续几行缩进两格，才算在这一项里面（展开的代码块）。
            list.append("- " + line.split(separator: "\n", omittingEmptySubsequences: false)
                .enumerated().map { $0.offset == 0 ? String($0.element) : ($0.element.isEmpty ? "" : "  " + $0.element) }
                .joined(separator: "\n"))
        }
        text += "\n\n" + list.joined(separator: "\n")
    }

    /// 可展开的一行：「▸ 标题」是展开链接，后面跟灰字摘要。
    private mutating func disclosure(key: String, title: String, subtitle: String, subtitleIsCode: Bool) -> String {
        keys.append(key)
        let marker = expanded.contains(key) ? "▾" : "▸"
        return "[\(marker) \(Markup.escaped(title))](\(AgentTranscriptDocument.link(forKey: key)))"
            + self.subtitle(subtitle, isCode: subtitleIsCode)
    }

    private func subtitle(_ value: String, isCode: Bool) -> String {
        let line = Markup.oneLine(value)
        guard !line.isEmpty else { return "" }
        return " · " + (isCode ? Markup.codeSpan(line) : Markup.escaped(line))
    }
}

/// 拼 Markdown 的几样小工具。
nonisolated enum AgentTranscriptMarkup {
    /// 普通文字：ASCII 标点都转义（CommonMark 允许任何 ASCII 标点前加反斜杠），不会被当成标记。按字节做：一份记录几百行，
    /// 逐个字符建 `Character` 要好几毫秒。
    static func escaped(_ text: String) -> String {
        let text = native(text)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count + 16)
        for byte in text.utf8 {
            if isPunctuation(byte) { bytes.append(UInt8(ascii: "\\")) }
            bytes.append(byte)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isPunctuation(_ byte: UInt8) -> Bool {
        (33...47).contains(byte) || (58...64).contains(byte) || (91...96).contains(byte) || (123...126).contains(byte)
    }

    /// 摘要只占一行：换行、制表换成空格。
    static func oneLine(_ text: String) -> String {
        let text = native(text)
        guard text.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) else {
            return text.trimmingCharacters(in: .whitespaces)
        }
        let bytes = text.utf8.map { $0 == 0x0A || $0 == 0x0D || $0 == 0x09 ? UInt8(ascii: " ") : $0 }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// 行内代码：反引号比内容里最长的一串多一个；内容挨着反引号时两边各垫一个空格。
    static func codeSpan(_ text: String) -> String {
        let ticks = String(repeating: "`", count: longestRun(of: "`", in: text) + 1)
        let pad = text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
        return ticks + pad + text + pad + ticks
    }

    /// 代码块：围栏比内容里任何一行开头的反引号都长（至少三个）。
    static func fence(_ text: String, language: String = "") -> String {
        let ticks = String(repeating: "`", count: max(3, longestRun(of: "`", in: text) + 1))
        let body = text.hasSuffix("\n") ? String(text.dropLast()) : text
        return ticks + language + "\n" + body + "\n" + ticks
    }

    /// 引用块：每一行前面加「> 」。用 Foundation 整段替换，不逐字节拼（一条六七万字的消息逐字节拼要几毫秒）。
    static func quote(_ text: String) -> String {
        "> " + text.replacingOccurrences(of: "\n", with: "\n> ")
    }

    /// 一段 Markdown 末尾还开着的代码块补上收尾，否则后面几行全被吞进这个代码块里。按字节扫，只看行首。
    static func closingFences(_ text: String) -> String {
        // 大多数消息里没有围栏，不用逐行扫。
        guard text.contains("```") || text.contains("~~~") else { return text }
        var source = text
        source.makeContiguousUTF8()
        guard let open = source.withUTF8(openFence) else { return text }
        return text + "\n" + String(repeating: Character(Unicode.Scalar(open.char)), count: open.count)
    }

    /// 扫到末尾还开着的围栏：哪种字符、几个。
    private static func openFence(_ bytes: UnsafeBufferPointer<UInt8>) -> (char: UInt8, count: Int)? {
        let backtick = UInt8(ascii: "`"), tilde = UInt8(ascii: "~"), space = UInt8(ascii: " "), tab = UInt8(ascii: "\t")
        var open: (char: UInt8, count: Int)?
        var index = 0
        while index < bytes.count {
            var lineEnd = index
            while lineEnd < bytes.count, bytes[lineEnd] != 0x0A { lineEnd += 1 }
            var cursor = index
            while cursor < lineEnd, cursor - index < 4, bytes[cursor] == space { cursor += 1 }
            if cursor - index <= 3, cursor < lineEnd, bytes[cursor] == backtick || bytes[cursor] == tilde {
                let char = bytes[cursor]
                var run = 0
                while cursor + run < lineEnd, bytes[cursor + run] == char { run += 1 }
                if run >= 3 {
                    let rest = bytes[(cursor + run)..<lineEnd]
                    if let current = open {
                        // 收尾：同一种字符、不短于开头、后面只有空白。
                        if char == current.char, run >= current.count, rest.allSatisfy({ $0 == space || $0 == tab }) {
                            open = nil
                        }
                    } else if char == tilde || !rest.contains(backtick) {
                        // 反引号围栏的信息串里不能有反引号（那是行内代码）。
                        open = (char, run)
                    }
                }
            }
            index = lineEnd + 1
        }
        return open
    }

    /// 记录里的字多半是从 JSON 解出来的、桥接的 `NSString`：逐字节读它每个字节都要经过 Objective-C，一条六七万字的消息要几毫秒。
    /// 先换成 Swift 自己的连续 UTF-8（本来就是的不拷贝）。
    static func native(_ text: String) -> String {
        var copy = text
        copy.makeContiguousUTF8()
        return copy
    }

    private static func longestRun(of character: Character, in text: String) -> Int {
        let text = native(text)
        let target = character.asciiValue ?? 0
        var longest = 0, current = 0
        for byte in text.utf8 {
            if byte == target {
                current += 1
                longest = max(longest, current)
            } else {
                current = 0
            }
        }
        return longest
    }
}

private typealias Markup = AgentTranscriptMarkup

extension AgentTranscriptDocument.Labels {
    /// 界面语言下的文案：和现在的记录（`AgentTranscriptMessages`、`AgentHistoryText`）是同一批键。
    @MainActor static var current: Self {
        Self(
            thinking: String(localized: "思考"), output: String(localized: "输出"), result: String(localized: "结果"),
            image: String(localized: "图片（不显示）"), contextCompacted: String(localized: "上下文已压缩"),
            compactSummary: String(localized: "压缩摘要"), failed: AgentHistoryText.toolFailed,
            toolGroup: { count in
                String(localized: "\(count) 次工具调用", comment: "对话记录：连续几次工具调用折成一行时的标题")
            },
            oversized: { bytes in
                String(localized: "这条记录太大（\(Int64(bytes).formatted(.byteCount(style: .file)))），没有显示")
            })
    }
}
