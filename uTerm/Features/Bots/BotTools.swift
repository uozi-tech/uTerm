import Foundation

/// 会话的提问（`AskUserQuestion` 之类）画成计划卡片：一个问题一项，选项是按钮，「其他」自己写，「跳过」不答。
/// 设备上的线格式不用加东西，旧版手机也能答。
nonisolated enum ConsoleQuestionCard {
    private static let prefix = "ask-"

    static func isQuestion(_ planID: String) -> Bool { planID.hasPrefix(prefix) }
    static func planID(for approvalID: String) -> String { prefix + approvalID }
    static func approvalID(of planID: String) -> String { String(planID.dropFirst(prefix.count)) }

    static func make(approvalID: String, title: String, questions: [AgentdApproval.Question]) -> ConsolePlanCard {
        ConsolePlanCard(planID: planID(for: approvalID), title: title, items: questions.enumerated().map { index, question in
            let fits = (2...ConsoleWire.maxPlanOptions).contains(question.options.count)
            let options = question.options.enumerated().map { place, option in
                // 按钮上放不下的标题截短，全文进说明。
                let isLong = option.label.count > ConsoleWire.maxPlanOptionLabel
                let detail = [isLong ? option.label : nil, option.detail].compactMap { $0 }.joined(separator: "\n")
                return ConsolePlanOption(id: "o\(place)", label: String(option.label.prefix(ConsoleWire.maxPlanOptionLabel)),
                                         detail: detail.isEmpty ? nil : detail)
            }
            var notes: [String] = []
            if question.allowsMultiple {
                notes.append(String(localized: "可以选几个：要选不止一个，写在「其他」里。", comment: "Bot 聊天：提问的卡片，这个问题允许多选"))
            }
            // 没有选项、选项太多：列出来，答案写在「其他」里（按有争议处理，卡片上不出「批准」）。
            if !fits { notes += question.options.map { "- " + [$0.label, $0.detail].compactMap { $0 }.joined(separator: "：") } }
            return ConsolePlanItem(key: "q\(index + 1)", summary: question.text,
                                   detail: notes.isEmpty ? nil : notes.joined(separator: "\n"),
                                   options: fits ? options : nil, contested: fits ? nil : true)
        })
    }

    /// 卡片上按的换回答案；跳过的不在里面。
    static func answers(to questions: [AgentdApproval.Question], states: [String: ConsoleItemState]) -> [String: [String]] {
        var answers: [String: [String]] = [:]
        for (index, question) in questions.enumerated() {
            guard let state = states["q\(index + 1)"], state.status != ConsoleWire.ItemStatus.skipped else { continue }
            if let own = state.answer {
                answers[question.id] = [own]
            } else if let place = state.option.flatMap({ Int($0.dropFirst()) }), question.options.indices.contains(place) {
                answers[question.id] = [question.options[place].label]
            }
        }
        return answers
    }
}

/// 交给会话的一句话怎么写。
nonisolated enum BotPrompt {
    /// 排着的里头下一次该一起交的：同一张卡片上连着按的几下合成一句，别的一件一句。
    static func nextBatch(_ events: [ConsoleEvent]) -> [ConsoleEvent] {
        guard let first = events.first else { return [] }
        guard first.kind == ConsoleWire.EventKind.planAction else { return [first] }
        return Array(events.prefix { $0.kind == first.kind && $0.planID == first.planID })
    }

    /// `files`：附件在本机的路径（会话读得到的）。不认识的事件为 nil。
    static func text(for events: [ConsoleEvent], files: [String] = []) -> String? {
        guard let first = events.first else { return nil }
        switch first.kind {
        case ConsoleWire.EventKind.message:
            let text = first.text ?? ""
            guard !files.isEmpty else { return text.isEmpty ? nil : text }
            let list = "[Attached files, saved on this Mac]\n" + files.map { "- " + $0 }.joined(separator: "\n")
            return text.isEmpty ? list : text + "\n\n" + list
        case ConsoleWire.EventKind.messageRevision:
            let original = fenced(String((first.original ?? "").prefix(600)))
            guard first.action == ConsoleWire.MessageRevision.edit else {
                return "[message-recalled] The user withdrew this earlier message. Disregard it:\n" + original
            }
            return "[message-edited] The user changed this earlier message:\n\(original)\nThis is what they meant:\n\(fenced(first.text ?? ""))"
        case ConsoleWire.EventKind.planAction:
            var lines: [String] = [], edits: [String] = []
            for event in events {
                guard let plan = event.planID, let key = event.itemKey, let action = event.action else { continue }
                let option = event.option.map { " option=" + $0 } ?? ""
                lines.append("[plan-action] \(action) \(key)\(option) plan=\(plan)")
                if action == ConsoleWire.PlanAction.edit.rawValue, let text = event.text {
                    edits.append("New wording for \(key):\n" + fenced(text))
                }
            }
            return lines.isEmpty ? nil : ([lines.joined(separator: "\n")] + edits).joined(separator: "\n\n")
        default:
            return nil
        }
    }

    private static let carriedMessages = 30, carriedCharacters = 8_000, carriedPerMessage = 1_000

    /// 换了工具：之前的聊天写成一段，放在下一句前面。只带最近的，长的截短；没有可带的为 nil。
    static func carried(_ items: [ConsoleChatItem], carry: BotProfile.Carry, excluding skipped: Set<String> = []) -> (text: String, count: Int)? {
        var lines: [String] = [], length = 0
        for item in items.reversed() where !skipped.contains(item.id) && item.recalled != true {
            if let since = carry.since, item.date <= since { break }
            guard let said = said(item) else { continue }
            let line = (item.role == .user ? "User: " : carry.from + ": ") + String(said.prefix(carriedPerMessage))
            guard lines.count < carriedMessages, length + line.count <= carriedCharacters else { break }
            lines.append(line)
            length += line.count
        }
        guard !lines.isEmpty else { return nil }
        return ("[Earlier in this chat, before you took over from \(carry.from). For context only: it has been dealt with, do not act on it again.]\n"
            + lines.reversed().joined(separator: "\n\n") + "\n[End of the earlier chat]", lines.count)
    }

    private static func said(_ item: ConsoleChatItem) -> String? {
        if let plan = item.plan {
            let items = plan.items.map { "- \($0.key) (\(item.itemStates?[$0.key]?.status ?? ConsoleWire.ItemStatus.pending)): \($0.summary)" }
            return "[Plan card \(plan.planID): \(plan.title)]\n" + items.joined(separator: "\n")
        }
        guard item.kind == .message || item.kind == .notify else { return nil }
        let files = item.attachments.map { "[file: \($0.info.name)]" }
        let text = ([item.text] + files).filter { !$0.isEmpty }.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    /// 按的是换工具之前的卡片：现在这个会话没见过它，把那几项的内容带上。
    static func cardContext(for events: [ConsoleEvent], in items: [ConsoleChatItem], joinedAt: Date?) -> String? {
        guard let joinedAt, let planID = events.first?.planID,
              let card = items.last(where: { $0.plan?.planID == planID }), card.date < joinedAt, let plan = card.plan else { return nil }
        let keys = Set(events.compactMap(\.itemKey))
        let parts = plan.items.filter { keys.contains($0.key) }.map { item in
            var lines = ["\(item.key): \(item.summary)"]
            if let detail = item.detail { lines.append(detail) }
            if let draft = card.itemStates?[item.key]?.draft ?? item.draft { lines.append("Draft:\n" + fenced(draft)) }
            for option in item.options ?? [] { lines.append("Option \(option.id): \(option.label)") }
            return lines.joined(separator: "\n")
        }
        return parts.isEmpty ? nil : "That card was sent before you took over. What it says:\n" + parts.joined(separator: "\n\n")
    }

    private static func fenced(_ text: String) -> String { "```\n" + text.replacingOccurrences(of: "```", with: "'''") + "\n```" }
}

/// bot 的会话能用、由 App 实现的工具：提醒、发文件、计划卡片。调用经 `agentd` 交过来（`AgentdHostCall`）。
nonisolated enum BotTools {
    enum Call: Equatable, Sendable {
        /// 提醒，或者只是把文件发到聊天里。
        case message(kind: String, text: String, files: [String])
        case plan(ConsolePlanCard, text: String?)
        case update(ConsoleCardUpdate)
    }

    /// 给会话看的错误，所以用英文、不进文案目录。
    struct Failure: LocalizedError, Equatable {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func session(for bot: BotProfile) -> AgentdBotSession {
        AgentdBotSession(botID: bot.id, instructions: instructions, tools: Data(declaration.utf8), runsAlone: bot.canRunAlone && bot.runsAlone == true)
    }

    static func parse(_ call: AgentdHostCall) throws -> Call {
        let arguments = (try? JSONSerialization.jsonObject(with: call.arguments) as? [String: Any]) ?? [:]
        func text(_ key: String, in object: [String: Any]) -> String? {
            (object[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        switch call.tool {
        case "notify", "send_files":
            let files = arguments["files"] as? [String] ?? []
            guard files.count <= ConsoleWire.maxFilesPerPost else { throw Failure("at most \(ConsoleWire.maxFilesPerPost) files per message") }
            if let bad = files.first(where: { !$0.hasPrefix("/") }) { throw Failure("files must be absolute paths: \(bad)") }
            let body = text("text", in: arguments) ?? ""
            guard !body.isEmpty || !files.isEmpty else { throw Failure("text or files is required") }
            return .message(kind: call.tool == "notify" ? ConsoleWire.PostKind.notify : ConsoleWire.PostKind.reply, text: body, files: files)
        case "send_plan_card":
            guard let planID = text("plan_id", in: arguments), !ConsoleQuestionCard.isQuestion(planID) else { throw Failure("plan_id is required") }
            let items = try (arguments["items"] as? [[String: Any]] ?? []).map { item in
                guard let key = text("key", in: item), ConsoleWire.isPlanItemKey(key) else {
                    throw Failure("every item needs a key made of letters, digits and #:-_./@")
                }
                guard let summary = text("summary", in: item) else { throw Failure("\(key): summary is required") }
                return ConsolePlanItem(key: key, summary: summary, detail: text("detail", in: item), draft: text("draft", in: item),
                                       options: try (item["options"] as? [[String: Any]]).map { try options($0, key: key) },
                                       contested: item["contested"] as? Bool == true ? true : nil)
            }
            guard !items.isEmpty else { throw Failure("a plan card needs at least one item") }
            guard Set(items.map(\.key)).count == items.count else { throw Failure("item keys must be unique on a card") }
            return .plan(ConsolePlanCard(planID: planID, title: text("title", in: arguments) ?? "", items: items), text: text("text", in: arguments))
        case "update_plan_item":
            return .update(ConsoleCardUpdate(planID: text("plan_id", in: arguments) ?? "", itemKey: text("item_key", in: arguments) ?? "",
                                             status: text("status", in: arguments) ?? "", note: text("note", in: arguments),
                                             draft: text("draft", in: arguments), option: text("option", in: arguments),
                                             contested: arguments["contested"] as? Bool))
        default:
            throw Failure("unknown tool: \(call.tool)")
        }
    }

    /// 不像样的选项报错让会话改，不替它猜。
    private static func options(_ raw: [[String: Any]], key: String) throws -> [ConsolePlanOption] {
        guard (2...ConsoleWire.maxPlanOptions).contains(raw.count) else {
            throw Failure("\(key): options needs 2 to \(ConsoleWire.maxPlanOptions) entries; a yes/no item has no options")
        }
        let options = try raw.map { option in
            guard let id = option["id"] as? String, ConsoleWire.isPlanItemKey(id) else {
                throw Failure("\(key): every option needs an id made of letters, digits and #:-_./@")
            }
            let label = (option["label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, label.count <= ConsoleWire.maxPlanOptionLabel else {
                throw Failure("\(key): option \(id) needs a label of 1 to \(ConsoleWire.maxPlanOptionLabel) characters (put the explanation in detail)")
            }
            return ConsolePlanOption(id: id, label: label, detail: (option["detail"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                     recommended: option["recommended"] as? Bool == true ? true : nil)
        }
        guard Set(options.map(\.id)).count == options.count else { throw Failure("\(key): option ids must be unique") }
        guard options.filter({ $0.recommended == true }).count <= 1 else { throw Failure("\(key): recommend at most one option") }
        return options
    }

    private static let instructions = """
        You are a standing assistant in uTerm, a chat the user keeps open for months, on their Mac and their phone. This is \
        one continuous conversation; between messages the user may be away for hours.

        Your replies are shown in the chat as you write them, as Markdown. Tool calls are not shown there, so say what you \
        found and did. Earlier parts of this conversation may mention a "uterm-console" channel, <channel> blocks and tools \
        named reply, compact or download_attachment: those are gone. Just reply.

        Before work that takes more than about a minute, first say in one line what you are about to do. When something \
        finishes or needs the user while they may be away, call `notify` with a short text; plan cards, questions and \
        permission requests already notify them. Use `send_files` to show files in the chat.

        Work that is independent, long, or better suited to another model goes to a task with the `agentd_tasks` tools: \
        `list_models` lists the Claude, Codex and Antigravity models, `dispatch_task` starts one. Pick the provider and model that fit \
        the work, and give parallel parts to different tasks. Results come back to you as a message.

        Plans that need approval: send them with `send_plan_card` (plan_id = an id for this plan, one item per decision, \
        item key = a stable key such as pr#123, `draft` = the exact text to post). Approving an item is the user's final \
        approval of exactly what the card shows, so `summary` states the exact action and `draft` holds the exact text. A \
        choice between alternatives is one item with 2 to 4 `options`; mark the one you recommend. A card must be decidable \
        on a phone without opening anything else: `detail` says what it is, your recommendation and why, the risk and the \
        evidence. Do not end a reply with a list of decisions to answer by typing; put them on a card.

        Button presses arrive as a message with one line per press: "[plan-action] <approve|skip|edit> <item_key> plan=<id>", \
        or "[plan-action] choose <item_key> option=<option_id> plan=<id>".
        - approve and choose: carry out that item as shown, without asking again, unless something changed since the card was \
        sent; then put it on a new card (a new plan_id, the same key) saying what changed.
        - skip drops the item. edit replaces its draft and is not an approval.
        - After acting, call `update_plan_item` with executed, failed or skipped and a short note. Every approved item must end \
        in one of these. Use in_progress while something takes long.
        - An item the user has decided never goes back to pending on that card. What needs a new decision goes on a new card \
        with a new plan_id and the same key; uTerm marks the old one superseded.
        - `contested: true` hides Approve while the facts are in dispute. Clear it with `update_plan_item` (status pending, \
        contested false) once settled.
        - Approvals typed in plain words count too.

        "[message-edited]" and "[message-recalled]" tell you the user changed or withdrew an earlier message. If you already \
        did something for it that cannot be undone, say what.
        """

    static let declaration = #"""
        {"name":"uterm_bot","instructions":"Show things in the user's uTerm chat: notifications, files and cards to approve.","tools":[
        {"name":"notify","description":"Notify the user on their Mac and phone, also when they are not looking at the chat. For something finished or waiting on them, not for ordinary replies.","inputSchema":{"type":"object","properties":{"text":{"type":"string","description":"Message (Markdown). The first line is the notification."},"files":{"type":"array","items":{"type":"string"},"description":"Absolute paths of files to attach (max 10, 50 MB each)."}},"required":["text"]}},
        {"name":"send_files","description":"Show files in the chat.","inputSchema":{"type":"object","properties":{"files":{"type":"array","items":{"type":"string"},"description":"Absolute paths (max 10, 50 MB each)."},"text":{"type":"string","description":"Optional caption (Markdown)."}},"required":["files"]}},
        {"name":"send_plan_card","description":"Show a plan awaiting approval as a card: per item Approve / Skip / Other, or one button per option for a choice.","inputSchema":{"type":"object","properties":{"plan_id":{"type":"string"},"title":{"type":"string"},"text":{"type":"string","description":"Optional intro shown above the items (Markdown)."},"items":{"type":"array","items":{"type":"object","properties":{"key":{"type":"string","description":"Stable item key, e.g. pr#123. Letters, digits and #:-_./@"},"summary":{"type":"string","description":"One line: exactly what will happen."},"detail":{"type":"string","description":"What it is, recommendation, risk, evidence (Markdown)."},"draft":{"type":"string","description":"Exact text that would be posted."},"contested":{"type":"boolean"},"options":{"type":"array","minItems":2,"maxItems":4,"description":"For a choice between alternatives. Leave out for a yes/no item.","items":{"type":"object","properties":{"id":{"type":"string"},"label":{"type":"string","description":"Button title, max 40 characters."},"detail":{"type":"string","description":"One line: the consequence."},"recommended":{"type":"boolean"}},"required":["id","label"]}}},"required":["key","summary"]}}},"required":["plan_id","title","items"]}},
        {"name":"update_plan_item","description":"Update one item of a plan card: its outcome after acting, in_progress while working on it, or clear its contested mark. Fails and changes nothing when the item is not on a card or would be reopened.","inputSchema":{"type":"object","properties":{"plan_id":{"type":"string"},"item_key":{"type":"string"},"status":{"type":"string","enum":["pending","approved","in_progress","skipped","executed","failed","expired","superseded"]},"note":{"type":"string"},"draft":{"type":"string","description":"New draft text, when the wording changed."},"option":{"type":"string","description":"The option chosen, when the user answered by typing."},"contested":{"type":"boolean"}},"required":["plan_id","item_key","status"]}}
        ]}
        """#
}
