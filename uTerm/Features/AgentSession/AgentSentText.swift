import Foundation

/// 在卡片上点一下、改一句发过的话，交给会话的是一段给模型看的话（`BotPrompt`、`ConsoleWire.planAnswerText`）。
/// 界面上换成人看得懂的一句，原文一个字不改：发给它的、存下来的都是原来那段。
///
/// 只认和我们写的格式完全一样的；差一点都按用户自己打的字显示。
nonisolated struct AgentSentNote: Equatable, Sendable {
    nonisolated enum Verb: String, Equatable, Sendable {
        case approve, skip, edit, choose
        /// 没按按钮，自己写了怎么处理。
        case answer
        /// 改了、撤回了之前的一句。
        case messageEdited, messageRecalled
        /// 随话带的附件，`key` 是文件名。
        case file
        /// 换了工具，把之前的聊天带给它。
        case carried
    }

    nonisolated struct Row: Equatable, Sendable {
        var verb: Verb
        var key = ""
        var option: String?
        var plan = ""
        var card: Card?
    }

    /// 卡片上原来怎么写的。
    nonisolated struct Card: Equatable, Sendable {
        var summary: String
        /// 按的那个选项上的字。
        var label: String?
        /// 聊天里的哪一条；不在了为 nil。
        var itemID: String?
    }

    var rows: [Row]
    var original: String

    var text: String { rows.map(\.text).joined(separator: "\n") }
}

nonisolated enum AgentSentText {
    nonisolated enum Piece: Equatable, Sendable {
        case note([AgentSentNote.Row])
        /// 用户自己写的，完整显示。
        case user(String)
    }

    static let cardKeyPrefix = "card:"

    /// 记录、实时会话里用户的一句话换成什么；是用户自己打的为 nil。
    static func items(for item: AgentTranscriptItem, text: String) -> [AgentTranscriptItem]? {
        guard let pieces = parse(text) else { return nil }
        return pieces.enumerated().map { index, piece in
            var item = item
            if index > 0 { item = AgentTranscriptItem(id: item.id + ".sent\(index)", kind: item.kind, timestamp: item.timestamp) }
            switch piece {
            // 原文只挂在第一句上：续接时按它对上是哪一轮。
            case .note(let rows): item.kind = .sent(AgentSentNote(rows: rows, original: text))
            case .user(let said): item.kind = .userText(said)
            }
            return item
        }
    }

    /// 标题、预览用的一行。`last-prompt` 里换行都成了空格，所以单独认。
    static func headline(_ text: String) -> String {
        guard text.hasPrefix("[") else { return text }
        if let pieces = parse(text) {
            // 有用户自己写的字就用它。
            for case .user(let said) in pieces { return said }
            if case .note(let rows)? = pieces.first { return rows.map(\.text).joined(separator: String(localized: "，", comment: "对话：做完的几步并成一句，几件事之间")) }
        }
        if let rows = presses(in: text, separator: " ") { return rows.map(\.text).joined(separator: String(localized: "，", comment: "对话：做完的几步并成一句，几件事之间")) }
        if let match = text.prefixMatch(of: #/\[plan-answer\] ([A-Za-z0-9#:\-_./@]+) plan=(\S+) For this item the maintainer /#) {
            return AgentSentNote.Row(verb: .answer, key: String(match.1), plan: String(match.2)).text
        }
        return text
    }

    static func parse(_ text: String) -> [Piece]? {
        guard text.hasPrefix("[") || text.contains(filesHeader) else { return nil }
        if text.hasPrefix(carriedPrefix) {
            guard let end = text.range(of: carriedEnd) else { return nil }
            let rest = String(text[end.upperBound...])
            return [.note([.init(verb: .carried)])] + (parse(rest) ?? [.user(rest)])
        }
        let body = withoutCardContext(text)
        if body.hasPrefix("[plan-action] ") { return planActions(body) }
        if body.hasPrefix("[plan-answer] ") { return planAnswer(body) }
        if body.hasPrefix("[message-") { return revision(body) }
        return attachments(text)
    }

    // MARK: 各种格式

    private static func planActions(_ text: String) -> [Piece]? {
        let parts = text.components(separatedBy: "\n\nNew wording for ")
        guard let rows = presses(in: parts[0], separator: "\n") else { return nil }
        var said: [Piece] = []
        for part in parts.dropFirst() {
            guard let line = part.range(of: ":\n"), rows.contains(where: { $0.verb == .edit && $0.key == part[..<line.lowerBound] }),
                  let wording = unfenced(String(part[line.upperBound...])) else { return nil }
            said.append(.user(wording))
        }
        return [.note(rows)] + said
    }

    private static func presses(in text: String, separator: Character) -> [AgentSentNote.Row]? {
        let pattern = #/\[plan-action\] (?:(approve|skip|edit) ([A-Za-z0-9#:\-_./@]+)|choose ([A-Za-z0-9#:\-_./@]+) option=(\S+)) plan=(\S+)/#
        var rows: [AgentSentNote.Row] = [], rest = text[...]
        while !rest.isEmpty {
            guard let match = rest.prefixMatch(of: pattern) else { return nil }
            if let verb = match.1.flatMap({ AgentSentNote.Verb(rawValue: String($0)) }), let key = match.2 {
                rows.append(.init(verb: verb, key: String(key), plan: String(match.5)))
            } else if let key = match.3, let option = match.4 {
                rows.append(.init(verb: .choose, key: String(key), option: String(option), plan: String(match.5)))
            }
            rest = rest[match.range.upperBound...]
            guard !rest.isEmpty else { break }
            guard rest.first == separator else { return nil }
            rest = rest.dropFirst()
            if rest.isEmpty { return nil }
        }
        return rows.isEmpty ? nil : rows
    }

    private static func planAnswer(_ text: String) -> [Piece]? {
        guard let match = text.prefixMatch(of: #/\[plan-answer\] ([A-Za-z0-9#:\-_./@]+) plan=(\S+)\nFor this item the maintainer did not press /#),
              let fence = text.range(of: "\n\n```\n"), let answer = unfenced(String(text[fence.lowerBound...].dropFirst(2))) else { return nil }
        return [.note([.init(verb: .answer, key: String(match.1), plan: String(match.2))]), .user(answer)]
    }

    private static func revision(_ text: String) -> [Piece]? {
        if let rest = text.dropping("[message-recalled] The user withdrew this earlier message. Disregard it:\n") {
            return unfenced(rest) == nil ? nil : [.note([.init(verb: .messageRecalled)])]
        }
        let middle = "\n```\nThis is what they meant:\n"
        guard let rest = text.dropping("[message-edited] The user changed this earlier message:\n```\n"), let split = rest.range(of: middle, options: .backwards),
              let now = unfenced(String(rest[split.upperBound...])) else { return nil }
        return [.note([.init(verb: .messageEdited)]), .user(now)]
    }

    private static let filesHeader = "[Attached files, saved on this Mac]\n- "
    private static func attachments(_ text: String) -> [Piece]? {
        guard let header = text.range(of: filesHeader, options: .backwards),
              header.lowerBound == text.startIndex || text[..<header.lowerBound].hasSuffix("\n\n") else { return nil }
        let paths = text[header.upperBound...].components(separatedBy: "\n- ")
        guard paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\n") }) else { return nil }
        let said = text[..<header.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        // 存的文件名前面有一段编号（`BotDriver.copyAttachments`）。
        let rows = paths.map { path in
            let name = (path as NSString).lastPathComponent
            return AgentSentNote.Row(verb: .file, key: name.firstMatch(of: #/^[0-9A-Za-z]{8,}-(.+)$/#).map { String($0.1) } ?? name)
        }
        return (said.isEmpty ? [] : parse(said) ?? [.user(said)]) + [.note(rows)]
    }

    private static let carriedPrefix = "[Earlier in this chat, before you took over from "
    private static let carriedEnd = "\n[End of the earlier chat]\n\n"
    private static let contextStart = "\n\nThat card was sent before you took over. What it says:\n"

    private static func withoutCardContext(_ text: String) -> String {
        text.range(of: contextStart).map { String(text[..<$0.lowerBound]) } ?? text
    }

    /// 整段正好是一个代码块。
    private static func unfenced(_ text: String) -> String? {
        guard let rest = text.dropping("```\n"), rest.hasSuffix("\n```") else { return nil }
        let inner = String(rest.dropLast(4))
        return inner.contains("```") ? nil : inner
    }
}

private nonisolated extension String {
    func dropping(_ prefix: String) -> String? { hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil }
}

// MARK: - 怎么说

nonisolated extension AgentSentNote.Row {
    var text: String {
        let target = card?.summary ?? generic
        return switch verb {
        case .approve: String(localized: "已批准：\(target)", comment: "对话：用户在卡片上按了「批准」；参数是那一项的标题")
        case .skip: String(localized: "已跳过：\(target)", comment: "对话：用户在卡片上按了「跳过」；参数是那一项的标题")
        case .edit: String(localized: "改了措辞：\(target)", comment: "对话：用户改了卡片上的草稿；参数是那一项的标题")
        case .choose:
            if let label = card?.label { String(localized: "选了「\(label)」：\(target)", comment: "对话：用户按了卡片上的一个选项；参数是选项、那一项的标题") } else {
                String(localized: "已选择：\(target)", comment: "对话：用户按了卡片上的一个选项，不知道是哪个；参数是那一项的标题")
            }
        case .answer: String(localized: "写了答复：\(target)", comment: "对话：用户没按卡片上的按钮，自己写了怎么处理；参数是那一项的标题")
        case .messageEdited: String(localized: "改了之前的一条消息", comment: "对话：用户改了发过的话")
        case .messageRecalled: String(localized: "撤回了之前的一条消息", comment: "对话：用户撤回了发过的话")
        case .file: String(localized: "附件：\(key)", comment: "对话：随话带的文件；参数是文件名")
        case .carried: String(localized: "已带上之前的聊天", comment: "对话：bot 换了工具，把之前的聊天交给新的")
        }
    }

    /// 卡片找不到了：从编号里认得出的写出来，认不出的只说一项。
    private var generic: String {
        if let match = key.wholeMatch(of: #/(?:[a-z]+:)?(pr|issue)[#\-](\d+)/#) {
            return (match.1 == "pr" ? "PR #" : "Issue #") + match.2
        }
        if key.hasPrefix("fix:") { return String(localized: "1 项修复", comment: "对话：卡片找不到了，只知道是一项修复") }
        if key.hasPrefix("ci:") { return String(localized: "1 项 CI", comment: "对话：卡片找不到了，只知道和 CI 有关") }
        return String(localized: "1 项", comment: "对话：卡片找不到了，不知道是什么")
    }

    var symbol: String {
        switch verb {
        case .approve, .choose: "checkmark"
        case .skip: "forward.end"
        case .edit, .answer, .messageEdited: "pencil"
        case .messageRecalled: "arrow.uturn.backward"
        case .file: "paperclip"
        case .carried: "arrow.turn.down.right"
        }
    }
}
