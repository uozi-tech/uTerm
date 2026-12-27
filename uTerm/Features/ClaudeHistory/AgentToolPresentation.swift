import Foundation

/// 一次工具调用在对话记录里怎么说（两端共用）：折起来那一行是「做了什么」加「对什么」——「运行命令 · 跑单测」
/// 「读取 · AgentTranscriptItem.swift」，不是原样的工具名加参数 JSON（`update_steps {"steps":[{"status":…`，2026-12-11 用户报
/// 「工具调用的原始输出都出来，不友好」）。原样的参数与输出在展开里，照旧能看、能拷贝。
///
/// 三家 Agent（Claude Code、Codex、Antigravity）的工具名各不相同，在这里归成几类。认不出的工具：名字拆成词，
/// 参数只给认得出的那一个字符串，不给 JSON。
nonisolated struct AgentToolPresentation: Equatable, Sendable {
    nonisolated enum Kind: Equatable, Sendable {
        case shell, read, edit, write, delete, search, findFiles, listDirectory, webSearch, webFetch
        case subagent, message, plan, progress, question, schedule, backgroundTask, browser, finish
        case skill, findTools, workflow, worktree, sendFile
        case other(String)
    }

    let kind: Kind
    /// 「运行命令」「读取」……
    let label: String
    /// 折起来那一行在标题后面的灰字。空 = 不给。
    let target: String
    /// 灰字是命令、路径这类：用等宽字。
    let targetIsCode: Bool
    /// 展开后放在结果上面的参数全文；空 = 不给（和折起来那一行一样就不重复）。
    let detail: String
    let detailIsCode: Bool

    init(_ call: AgentToolCall) {
        let kind = Self.kind(of: call.name)
        self.kind = kind
        label = Self.label(kind)
        // 认不出的参数（整个参数表原样转成的 JSON）不上折起来那一行，展开里照给。
        let summary = Self.looksLikeJSON(call.summary) ? "" : call.summary
        let full = call.input ?? call.summary

        switch kind {
        case .shell:
            // Agent 写了这一步在干什么就给它，命令放进展开里。
            if let caption = call.caption {
                (target, targetIsCode) = (caption, false)
            } else {
                (target, targetIsCode) = (summary, true)
            }
            (detail, detailIsCode) = (full, true)
        case .read, .edit, .write, .delete, .listDirectory:
            // 路径只露文件名，全路径在展开里。
            target = Self.lastPathComponent(summary)
            targetIsCode = true
            (detail, detailIsCode) = (full == target ? "" : full, true)
        case .search, .findFiles:
            (target, targetIsCode) = (summary, true)
            (detail, detailIsCode) = (full == summary ? "" : full, true)
        case .webFetch:
            (target, targetIsCode) = (Self.shortURL(summary), false)
            (detail, detailIsCode) = (full, true)
        case .subagent:
            (target, targetIsCode) = (call.spawn?.description ?? call.caption ?? summary, false)
            (detail, detailIsCode) = (full == target ? "" : full, false)
        case .plan:
            (target, targetIsCode) = (summary, false)
            (detail, detailIsCode) = (call.input ?? (summary.isEmpty ? full : ""), call.input == nil)
        case .webSearch, .message, .progress, .question, .schedule, .backgroundTask, .browser, .finish, .skill, .findTools, .workflow, .worktree, .sendFile:
            (target, targetIsCode) = (call.caption ?? summary, false)
            (detail, detailIsCode) = (full == target ? "" : full, Self.looksLikeJSON(full))
        case .other:
            if let caption = call.caption {
                (target, targetIsCode) = (caption, false)
            } else {
                (target, targetIsCode) = (summary, true)
            }
            (detail, detailIsCode) = (full == target ? "" : full, true)
        }
    }

    // MARK: 展开里给什么

    /// 结果值不值得在展开里给：计划、进展这类的回执（「OK」「Plan updated」）与只有一句「成功」的不给，
    /// 出错的、带图的照给。（2026-12-11 用户报计划清单下面挂一个「OK」潦草。）
    func showsResult(_ result: AgentToolResult) -> Bool {
        if result.isError || result.imageCount > 0 { return true }
        let text = result.content.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return false }
        if kind == .plan || kind == .progress { return false }
        let bare = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!。！ "))
        return !Self.acknowledgements.contains(bare)
    }

    private static let acknowledgements: Set<String> = [
        "ok", "okay", "success", "succeeded", "successful", "done", "true", "updated", "plan updated", "completed",
    ]

    /// 计划的一步：展开里画成清单（图标 + 标题），不是一段带 ✓ 的文字。
    struct ChecklistItem: Equatable, Sendable {
        enum Mark: Equatable, Sendable { case done, active, pending }
        let mark: Mark
        let title: String
    }

    /// 计划的展开内容拆成清单（`AgentPlanSteps.checklist` 的格式）；不是清单为 nil。
    var checklist: [ChecklistItem]? {
        guard kind == .plan, !detailIsCode, !detail.isEmpty else { return nil }
        var items: [ChecklistItem] = []
        for line in detail.split(separator: "\n", omittingEmptySubsequences: true) {
            let marks: [(String, ChecklistItem.Mark)] = [("✓ ", .done), ("▸ ", .active), ("○ ", .pending)]
            guard let (prefix, mark) = marks.first(where: { line.hasPrefix($0.0) }) else { return nil }
            items.append(ChecklistItem(mark: mark, title: String(line.dropFirst(prefix.count))))
        }
        return items.isEmpty ? nil : items
    }

    // MARK: 分类

    private static let kinds: [String: Kind] = {
        var table: [String: Kind] = [:]
        func add(_ kind: Kind, _ names: String...) { for name in names { table[name] = kind } }
        add(.shell, "bash", "shell", "exec_command", "local_shell", "run_command", "run_terminal_cmd", "container.exec")
        add(.read, "read", "read_file", "view_file", "notebookread", "view_image", "view_file_outline", "view image")
        add(.edit, "edit", "multiedit", "edit_file", "notebookedit", "apply_patch", "replace_file_content",
            "multi_replace_file_content")
        add(.write, "write", "write_file", "write_to_file")
        add(.delete, "delete", "delete_file")
        add(.search, "grep", "grep_search", "search", "codebase_search")
        add(.findFiles, "glob", "file_search", "find_by_name")
        add(.listDirectory, "ls", "list_dir")
        add(.webSearch, "websearch", "web_search", "search_web", "web search")
        add(.webFetch, "webfetch", "fetch", "read_url_content")
        add(.subagent, "agent", "task", "invoke_subagent", "spawn_agent", "collaboration task", "subagent activity")
        add(.message, "send_message", "followup_task", "sendmessage", "sendtoproject")
        add(.plan, "todowrite", "update_plan", "update_steps", "taskcreate", "taskupdate", "tasklist", "taskget",
            "enterplanmode", "exitplanmode", "plan progress", "plan")
        add(.progress, "update_focus")
        add(.question, "ask_question", "askuserquestion", "request_user_input")
        add(.schedule, "schedule", "croncreate", "cronlist", "crondelete", "schedulewakeup", "remotetrigger", "waiting")
        add(.backgroundTask, "manage_task", "bashoutput", "killshell", "write_stdin", "taskoutput", "taskstop", "monitor",
            "listagents", "mcptaskcheck", "readnotifications")
        add(.skill, "skill")
        add(.findTools, "toolsearch")
        add(.workflow, "workflow")
        add(.worktree, "enterworktree", "exitworktree")
        add(.sendFile, "senduserfile", "pushnotification")
        add(.browser, "webview_browser")
        add(.finish, "finish")
        return table
    }()

    static func kind(of name: String) -> Kind {
        kinds[name.lowercased()] ?? .other(humanized(name))
    }

    static func label(_ kind: Kind) -> String {
        switch kind {
        case .shell: return String(localized: "运行命令", comment: "对话记录：工具调用——跑一条 shell 命令")
        case .read: return String(localized: "读取", comment: "对话记录：工具调用——读一个文件")
        case .edit: return String(localized: "编辑", comment: "对话记录：工具调用——改一个文件")
        case .write: return String(localized: "写入", comment: "对话记录：工具调用——写出（新建或整个覆盖）一个文件")
        case .delete: return String(localized: "删除", comment: "对话记录：工具调用——删一个文件")
        case .search: return String(localized: "搜索", comment: "对话记录：工具调用——在代码里搜文字")
        case .findFiles: return String(localized: "查找文件", comment: "对话记录：工具调用——按名字找文件")
        case .listDirectory: return String(localized: "列出目录", comment: "对话记录：工具调用——列一个目录")
        case .webSearch: return String(localized: "搜索网页", comment: "对话记录：工具调用——上网搜索")
        case .webFetch: return String(localized: "打开网页", comment: "对话记录：工具调用——读一个网页")
        case .subagent: return String(localized: "子代理", comment: "对话记录：工具调用——派出一个子代理")
        case .message: return String(localized: "发消息", comment: "对话记录：工具调用——给子代理发消息")
        case .plan: return String(localized: "更新计划", comment: "对话记录：工具调用——更新任务清单")
        case .progress: return String(localized: "进展", comment: "对话记录：工具调用——Agent 报一下正在做什么")
        case .question: return String(localized: "提问", comment: "对话记录：工具调用——Agent 问用户问题")
        case .schedule: return String(localized: "定时", comment: "对话记录：工具调用——Agent 定一个稍后再做的事")
        case .backgroundTask: return String(localized: "后台任务", comment: "对话记录：工具调用——查看或管理后台任务")
        case .browser: return String(localized: "浏览器", comment: "对话记录：工具调用——操作浏览器")
        case .finish: return String(localized: "完成", comment: "对话记录：工具调用——子代理交回结果")
        case .skill: return String(localized: "使用技能", comment: "对话记录：工具调用——按一份技能说明做")
        case .findTools: return String(localized: "查找工具", comment: "对话记录：工具调用——找可用的工具")
        case .workflow: return String(localized: "运行工作流", comment: "对话记录：工具调用——按脚本派几个子代理")
        case .worktree: return String(localized: "切换工作树", comment: "对话记录：工具调用——进出一个 git worktree")
        case .sendFile: return String(localized: "发给你", comment: "对话记录：工具调用——把文件或通知发给用户")
        case .other(let name): return name
        }
    }

    /// 过程里一步的动作词，后面接具体的文件、命令、收件人。
    var verb: String {
        switch kind {
        case .shell: String(localized: "运行", comment: "对话的过程：动作词，后面是命令")
        case .message: String(localized: "发给", comment: "对话的过程：动作词，后面是「收件人：内容」")
        case .plan: String(localized: "计划", comment: "对话的过程：更新了待办清单，后面是「2/5 · 正在做的一步」")
        case .backgroundTask: String(localized: "查看", comment: "对话的过程：动作词，看后台任务")
        default: label
        }
    }

    // MARK: 组

    /// 连续几次调用折成的那一行的灰字：「运行命令 ×3、读取 ×2、编辑」，按第一次出现的先后。
    static func groupSummary(_ items: [AgentTranscriptItem]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for item in items {
            guard case .toolCall(let call) = item.kind else { continue }
            let label = label(kind(of: call.name))
            if counts[label] == nil { order.append(label) }
            counts[label, default: 0] += 1
        }
        return order.map { label in
            let count = counts[label] ?? 1
            return count > 1 ? "\(label) ×\(count)" : label
        }.joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
    }

    // MARK: 小工具

    /// `mcp__server__open_binary` → 「server · Open binary」；`NotebookRead` → 「Notebook read」。
    static func humanized(_ name: String) -> String {
        if name.hasPrefix("mcp__") {
            let parts = name.dropFirst(5).components(separatedBy: "__")
            if parts.count >= 2 { return parts[0] + " · " + humanized(parts.dropFirst().joined(separator: "__")) }
        }
        var words = ""
        var previous: Character?
        for character in name {
            if character == "_" || character == "-" {
                words.append(" ")
            } else {
                if character.isUppercase, let previous, previous.isLowercase { words.append(" ") }
                words.append(contentsOf: character.lowercased())
            }
            previous = character
        }
        let trimmed = words.split(separator: " ").joined(separator: " ")
        guard let first = trimmed.first else { return name }
        return first.uppercased() + trimmed.dropFirst()
    }

    static func looksLikeJSON(_ text: String) -> Bool {
        guard let first = text.first else { return false }
        return first == "{" || first == "["
    }

    /// 路径只留文件名；`a/b.swift, c/d.swift`（Codex 一次补丁改的几个文件）逐个取。
    static func lastPathComponent(_ path: String) -> String {
        if path.contains(", ") {
            return path.components(separatedBy: ", ").map(lastPathComponent).joined(separator: ", ")
        }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard trimmed.contains("/"), let last = trimmed.split(separator: "/").last else { return path }
        return String(last)
    }

    /// 去掉 `https://` 与 `www.`，留主机和路径。
    static func shortURL(_ url: String) -> String {
        var text = url
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        return text
    }
}
