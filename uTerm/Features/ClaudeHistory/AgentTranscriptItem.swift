import Foundation

/// 聊天里的一句状态（`AgentTranscriptItem.Kind.status`）。
nonisolated struct AgentTranscriptStatusLine: Equatable, Sendable {
    var text: String
    /// SF Symbols 的名字。
    var symbol: String
    var isError = false
}

/// 历史会话里要显示的一条：用户提问、回答、思考、工具调用……与具体是哪个 Agent 的记录无关，
/// 以后接 Codex 的记录也解析成这些。
nonisolated struct AgentTranscriptItem: Identifiable, Equatable, Sendable {
    nonisolated enum Kind: Equatable, Sendable {
        /// 用户输入的文字（已经去掉系统注入的部分）。按 Markdown 显示。
        case userText(String)
        /// 用户在卡片上点的一下、改的一句：给模型看的原话换成看得懂的（`AgentSentText`）。
        case sent(AgentSentNote)
        /// 用户敲的斜杠命令（`/compact 保留接口`）或 `!` 开头的 shell 命令。
        case command(String)
        /// 上面那种命令的输出。
        case commandOutput(AgentClippedText)
        /// 系统发给模型的通知（后台任务结束之类），只显示一句摘要。
        case notice(String)
        /// 聊天里的一句状态（出错、控制台连上 / 断开、权限已答复）：一个图标加一句淡字，出错的标红。
        case status(AgentTranscriptStatusLine)
        /// 聊天里一段话上面的说话人（控制台：「Claude」「Claude 提醒」加时间）：宿主画的一行，选字拷不走、读屏不念。
        case speaker(AgentTranscriptStatusLine)
        /// Agent 的回答。按 Markdown 显示。
        case assistantText(String)
        case thinking(AgentClippedText)
        case toolCall(AgentToolCall)
        /// 没找到对应调用的工具结果（调用在更早、还没读到的那一段里）。
        case toolResult(AgentToolResult)
        /// 图片只放占位，不解码。
        case image
        /// 上下文被压缩了：画一条分隔线，摘要可以展开看。
        case compactSummary(AgentClippedText)
        /// 这一行太大，没有读进来。
        case oversized(bytes: Int)
        /// 一次回答用了多少（不显示成一行，标题块取最后一条，`AgentTranscriptModel.latestUsage`）。
        case usage(AgentTurnUsage)
        /// 嵌在文档里的一个原生视图（嵌入槽，`MarkdownDocumentSlot`）：聊天里还要人处理的东西（待审批、运行中的工具卡、
        /// 思考中、正在编辑的一条）。值是槽的编号；里面放什么由用处给。会话记录不用。
        case slot(String)
        /// 一轮从这里开始（`AgentTurnMark`），不画。
        case turn(AgentTurnMark)
    }

    nonisolated enum Role: Equatable, Sendable {
        case user, assistant, system
    }

    /// 在一份记录里唯一且稳定：行在文件里的偏移 + 行内序号。
    let id: String
    var kind: Kind
    var timestamp: Date?
    /// 这一步做完的时刻（实时会话才有）。
    var endedAt: Date?

    init(id: String, kind: Kind, timestamp: Date? = nil, endedAt: Date? = nil) {
        self.id = id
        self.kind = kind
        self.timestamp = timestamp
        self.endedAt = endedAt
    }

    var role: Role {
        switch kind {
        case .userText, .sent, .command, .commandOutput, .image, .toolResult: return .user
        case .assistantText, .thinking, .toolCall, .speaker: return .assistant
        case .notice, .status, .compactSummary, .oversized, .usage, .slot, .turn: return .system
        }
    }

    /// 拷贝用的纯文字。
    var plainText: String {
        switch kind {
        case .userText(let text), .command(let text), .notice(let text), .assistantText(let text):
            return text
        case .status(let line):
            return line.text
        case .sent(let note):
            return note.text
        case .commandOutput(let text), .thinking(let text), .compactSummary(let text):
            return text.text
        case .toolCall(let call):
            let head = call.summary.isEmpty ? call.name : "\(call.name) \(call.summary)"
            guard let result = call.result else { return head }
            return head + "\n" + result.content.text
        case .toolResult(let result):
            return result.content.text
        case .image, .oversized, .usage, .slot, .speaker, .turn:
            return ""
        }
    }
}

nonisolated extension AgentTranscriptItem {
    /// 会画成一行（用量只是记账，不画）。分页凑够一页、「有新消息」都只数这些。
    var isDisplayed: Bool {
        switch kind {
        case .usage, .turn: false
        default: true
        }
    }
}

/// 一次回答的用量。各家记录里写的不一样，解析器各自换算成这几样（`ClaudeTranscriptParser` 等）。
nonisolated struct AgentTurnUsage: Equatable, Sendable {
    var model: String?
    /// 这一次模型看到的上下文：输入加缓存（读与写）。每次回答都把整段上下文重新算一遍，所以不能把各次加起来。
    var contextTokens: Int
    var outputTokens: Int
    /// 上下文窗口多大。记录里写了的才有（Codex）；只有模型名的不猜（同一个模型有不同窗口）。
    var contextWindow: Int?
    /// 账号的额度（Codex 每次都随用量记一份）。
    var rateLimits: AgentRateLimits?

    /// 上下文占了窗口的几成；不知道窗口为 nil。
    var contextFraction: Double? {
        guard let contextWindow, contextWindow > 0 else { return nil }
        return min(1, Double(contextTokens) / Double(contextWindow))
    }
}

/// 正跑着的会话自己报的上下文，不等它写进记录。
nonisolated struct AgentLiveContext: Equatable, Sendable {
    var usage: AgentTurnUsage
    /// 就是最后一轮的；不是的话记录里的更新，只借它的窗口大小。
    var isCurrent: Bool

    /// 和从记录里读到的合成一份。记录里常常没写窗口多大（Claude Code），也可能还没列出来。
    func merged(with recorded: AgentTurnUsage?) -> AgentTurnUsage {
        guard !isCurrent, var recorded else { return usage }
        if recorded.contextWindow == nil, let window = usage.contextWindow, recorded.contextTokens <= window { recorded.contextWindow = window }
        return recorded
    }
}

/// 账号额度：几个时间窗（Codex 的 primary / secondary；Claude 的 5 小时与每周；Antigravity 的各个 bucket），
/// 各自用了几成、什么时候重置。
nonisolated struct AgentRateLimits: Equatable, Sendable, Codable {
    nonisolated struct Window: Equatable, Sendable, Codable {
        /// 0–100。
        var usedPercent: Double
        var windowMinutes: Int?
        var resetsAt: Date?
        /// 时间窗的名字（Antigravity 的 bucket 名，原样）；有窗长的按窗长起名（`AgentHistoryText.rateLimitWindow`）。
        var label: String? = nil
        /// 只管某个模型的额度（Claude 的 `seven_day_fable` 之类，记录里的原样，首字母大写）；管全部的为 nil。
        var scope: String? = nil
        /// 记下之后已经过了重置时间：之后再没用过（这是最后一次记录），按用了 0 算（`AgentHistoryModel.accountLimits`）。
        var didReset = false
        /// 这一份读数是什么时候的（两份来源合起来时各带各的，见 `AgentStatusLineSnapshot.merging`）。nil = 跟着整份的时间。
        var observedAt: Date? = nil

        /// 是否是只管某一部分模型的细分额度（Claude 的 Fable、Antigravity 的 3p / Claude / GPT）；
        /// 全部模型或本家主池（Claude 全部、Antigravity 的 Gemini）为 false。排序与窄处短名用它分主次。
        var isSecondaryScope: Bool {
            guard let scope else { return false }
            return scope.caseInsensitiveCompare("gemini") != .orderedSame
        }

        /// Antigravity 里第三方模型（`3p`、`claude`、`gpt` 开头的 bucket）的额度：开 agy 是为了用 Gemini，这几项始终不参与
        /// 「最紧」的排序（`tightestFirst` 排到最后），窄处只放一个时不放它们；明细里照样列出。Claude Code 的细分模型
        /// （Fable、Opus 之类）不在此列，而是按当前会话有没有在使用对应模型决定是否参与（`isDemoted(activeModels:)`）。
        var isThirdPartyScope: Bool {
            guard let scope else { return false }
            return ["3p", "claude", "gpt"].contains { scope.caseInsensitiveCompare($0) == .orderedSame }
        }

        /// 这格细分额度管的模型（`scope`）是否对得上某个模型名（状态栏的 `model.id` / `model.display_name`、记录里的 `model`）。
        /// 按 ASCII 字母与数字切词、不分大小写，要求 `scope` 里的每个词都完整出现（如 `"Fable"` 对得上
        /// `"claude-fable-5-2[1m]"` 与 `"Fable 5.2"`，对不上 `"claude-opus-5-5"` 或 `"unfabled"`）。
        func matches(model: String) -> Bool {
            guard let scope else { return false }
            let scopeTokens = Self.modelTokens(scope)
            guard !scopeTokens.isEmpty else { return false }
            let tokens = Set(Self.modelTokens(model))
            return scopeTokens.allSatisfy(tokens.contains)
        }

        func matches(anyModelIn models: [String]) -> Bool {
            models.contains(where: matches(model:))
        }

        /// 这格额度是否应排到主池之后、不抢窄处唯一的位置：
        /// - Antigravity 的第三方模型（`isThirdPartyScope`：`3p` / `claude` / `gpt`）始终排后；
        /// - 其余细分模型（Claude Code 的 `Fable`、`Opus` 等）：当前会话没在用匹配的模型时排后，明细和悬停摘要里照样列出。
        func isDemoted(activeModels: [String]) -> Bool {
            if isThirdPartyScope { return true }
            guard isSecondaryScope else { return false }
            return !matches(anyModelIn: activeModels)
        }

        private static func modelTokens(_ text: String) -> [String] {
            text.lowercased()
                .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
                .map(String.init)
        }
    }

    var primary: Window?
    var secondary: Window?
    /// 套餐名（记录里的原样，如 `prolite`）。
    var plan: String?
    /// 不止两个时间窗的（Antigravity）。
    var extra: [Window] = []

    var windows: [Window] { [primary, secondary].compactMap { $0 } + extra }

    /// 最紧的在前：用了最多（剩得最少）的那个最先碰到上限，窄的地方只放得下一两个时先放它。
    /// 一样多时短的时间窗在前，同样长的主池在细分模型之前。
    /// Antigravity 的第三方模型额度，以及当前没有在用的细分模型额度（如 Claude Code 的 `Fable`），
    /// 不论用了多少都排在最后（`isDemoted(activeModels:)`）。
    static func tightestFirst(_ windows: [Window], activeModels: [String] = []) -> [Window] {
        windows.enumerated().sorted { a, b in
            let leftDemoted = a.element.isDemoted(activeModels: activeModels)
            let rightDemoted = b.element.isDemoted(activeModels: activeModels)
            if leftDemoted != rightDemoted { return !leftDemoted }
            if a.element.usedPercent != b.element.usedPercent { return a.element.usedPercent > b.element.usedPercent }
            let left = a.element.windowMinutes ?? .max, right = b.element.windowMinutes ?? .max
            if left != right { return left < right }
            if a.element.isSecondaryScope != b.element.isSecondaryScope { return !a.element.isSecondaryScope }
            return a.offset < b.offset
        }.map(\.element)
    }
}

/// 用量到了什么程度（额度、上下文共用）：蓝（正常）、黄（快满了）、红（满了或差不多满了）。
///
/// - 红：用了 90% 以上。
/// - 黄：用了 75% 以上；或者额度照这个时间窗里到现在的速度，到重置前会用完（用了至少 20%、窗口过了至少一成时才算，
///   刚开头的一点用量算不出速度）。
/// - 上下文只看用了几成（没有重置时间）。
nonisolated enum AgentUsageLevel: Int, Comparable, Sendable {
    case normal, warning, critical

    static let warningPercent: Double = 75
    static let criticalPercent: Double = 90

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// 只看用了几成（0–100）。
    static func of(percent: Double) -> Self {
        if percent >= criticalPercent { return .critical }
        if percent >= warningPercent { return .warning }
        return .normal
    }

    /// 额度的一个时间窗：用了几成，再看照现在的速度到重置前会不会用完。
    static func of(_ window: AgentRateLimits.Window, now: Date = Date()) -> Self {
        let level = of(percent: window.usedPercent)
        guard level == .normal, !window.didReset, window.usedPercent >= 20,
              let minutes = window.windowMinutes, minutes > 0, let resets = window.resetsAt else { return level }
        let total = Double(minutes) * 60
        let elapsed = 1 - resets.timeIntervalSince(now) / total
        guard elapsed >= 0.1, elapsed < 1 else { return level }
        return window.usedPercent / 100 / elapsed >= 1 ? .warning : level
    }
}

/// 截断过的长文字：只留前面一段，记下原来多长。
nonisolated struct AgentClippedText: Equatable, Sendable {
    let text: String
    /// 原文的字符数。
    let totalCount: Int

    var isClipped: Bool { totalCount > text.count }

    init(_ full: String, limit: Int) {
        let count = full.count
        totalCount = count
        text = count > limit ? String(full.prefix(limit)) : full
    }

    init(text: String, totalCount: Int) {
        self.text = text
        self.totalCount = max(totalCount, text.count)
    }

    /// 折起来那一行上的摘要：第一行非空的字，最多 200 字（后面的反正被截掉，整行排版白费）。
    var firstLine: String {
        let line = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first ?? ""
        return String(line.prefix(200))
    }

    /// 折叠时显示的几行。
    func preview(lines: Int, characters: Int) -> String {
        var result = ""
        var taken = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if taken == lines { break }
            if !result.isEmpty { result += "\n" }
            result += line
            taken += 1
            if result.count >= characters { break }
        }
        return result.count > characters ? String(result.prefix(characters)) : result
    }
}

nonisolated struct AgentToolCall: Equatable, Sendable {
    let toolUseID: String?
    let name: String
    /// 参数的一行摘要（命令、文件路径、搜索词……）。
    let summary: String
    var result: AgentToolResult?
    /// 这次调用派出了一个子代理（Claude：`Agent`，旧版本叫 `Task`）。
    var spawn: AgentSpawnRequest? = nil
    /// 派出去的那件事此刻怎样了（实时会话才有）。
    var run: AgentRun? = nil
    /// 还在跑（实时会话才有）。
    var isRunning = false
    /// Agent 自己写的这一步在做什么（Claude 的 Bash `description`、Antigravity 的 `toolSummary`）：折起来那一行优先给它，
    /// 比一长串命令好读。
    var caption: String? = nil
    /// 展开后给看的参数全文（多行的命令、计划的清单）；nil = 用 `summary`。
    var input: String? = nil
    /// 聊天里结束时的样子（会话记录不用）：出错时胶囊上的字（「退出码 1」「执行失败」，nil = 「出错」）、
    /// 行尾的一句淡字（「AI 已批准」「已跳过」）、跳过了的划掉。
    var errorLabel: String? = nil
    var note: String? = nil
    var isSkipped = false
    /// 一开始就展开（聊天里执行失败的命令：原来的卡片失败时结果是摊开的）。用户收起了就不再自己弹开。
    var startsOpen = false
}

nonisolated extension AgentToolCall {
    /// 参数全文：和一行的摘要相同（本来就是单行、没截断）就不另存。
    static func fullInput(_ text: String?, summary: String) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let clipped = AgentClippedText(text, limit: AgentTranscriptLimits.toolInputCharacters)
        let full = clipped.isClipped ? clipped.text + "\n…" : clipped.text
        return full == summary ? nil : full
    }

    /// Agent 写的说明，压成一行；空的为 nil。
    static func caption(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let line = ClaudeSessionScan.singleLine(string, limit: AgentTranscriptLimits.summaryCharacters)
        return line.isEmpty ? nil : line
    }
}

/// 计划类工具（Claude `TodoWrite`、Codex `update_plan`、Antigravity `update_steps`）的参数：一串步骤。
/// 折起来那一行给「做到第几步 · 正在做的那步」，展开是清单，不给原样的 JSON。
nonisolated enum AgentPlanSteps {
    nonisolated struct Step: Equatable, Sendable {
        let title: String
        let status: String

        var isDone: Bool { ["completed", "done", "complete"].contains(status.lowercased()) }
        var isActive: Bool { ["in_progress", "inprogress", "active", "running"].contains(status.lowercased()) }
    }

    /// 按几个可能的键取出步骤；一个也认不出来为 nil。
    static func steps(_ value: Any?, titleKeys: [String], statusKey: String = "status") -> [Step]? {
        guard let list = value as? [Any] else { return nil }
        let steps = list.compactMap { element -> Step? in
            guard let object = element as? [String: Any],
                  let title = titleKeys.lazy.compactMap({ object[$0] as? String }).first(where: { !$0.isEmpty }) else { return nil }
            return Step(title: ClaudeSessionScan.singleLine(title, limit: AgentTranscriptLimits.summaryCharacters),
                        status: object[statusKey] as? String ?? "")
        }
        return steps.isEmpty ? nil : steps
    }

    /// 「2/5 · 正在做的那步」；没有正在做的取最后做完的一步，都没做取第一步。
    static func headline(_ steps: [Step]) -> String {
        let done = steps.filter(\.isDone).count
        let current = steps.first(where: \.isActive) ?? steps.last(where: \.isDone) ?? steps[0]
        return "\(done)/\(steps.count) · \(current.title)"
    }

    /// 展开后的清单：✓ 做完、▸ 正在做、○ 没做。
    static func checklist(_ steps: [Step]) -> String {
        steps.map { ($0.isDone ? "✓ " : $0.isActive ? "▸ " : "○ ") + $0.title }.joined(separator: "\n")
    }
}

/// 派子代理时写的参数。
nonisolated struct AgentSpawnRequest: Equatable, Sendable {
    var description: String?
    var agentType: String?
}

nonisolated struct AgentToolResult: Equatable, Sendable {
    let toolUseID: String?
    let content: AgentClippedText
    let isError: Bool
    let imageCount: Int
    /// 派子代理那次调用的结果里报的子代理 ID（用来找到它的记录）。
    var spawnedAgentID: String? = nil
}

/// 显示的上限。记录里的字节大头是工具结果，展开也只给前面一段。
nonisolated enum AgentTranscriptLimits {
    /// 用户与回答的文字。
    static let textCharacters = 200_000
    static let thinkingCharacters = 60_000
    /// 工具结果、命令输出展开后最多显示多少字。
    static let toolResultCharacters = 16_000
    static let compactSummaryCharacters = 60_000
    /// 工具调用摘要。
    static let summaryCharacters = 200
    /// 工具调用展开后给的参数全文（多行的命令、计划清单）。
    static let toolInputCharacters = 4_000
    /// 折叠时的预览。
    static let previewLines = 6
    static let previewCharacters = 600
    /// 一行超过这么大就不解析，显示成「太大」。
    static let maxLineBytes = 8 * 1024 * 1024
    /// 每次往前读多大一块。
    static let chunkBytes = 256 * 1024
    /// 一页至少攒够多少条，或者读满多少字节就停。
    static let pageItems = 40
    static let pageBytes = 2 * 1024 * 1024
    /// 切走之后留着的对话最多几份（`AgentHistoryModel.recentTranscripts`）。
    static let keptTranscripts = 6
    /// 条目多过这个数的不留（跟了很久、往前翻了很多页的）：占内存，切回来整份重排也慢。
    static let keptTranscriptItems = 2000
}

/// 把工具结果挂到它的调用下面。结果在下一条 `user` 行里，分页时两者可能落在不同的页，
/// 所以每次拼页之后整体再挂一遍。
nonisolated enum AgentTranscriptAssembler {
    static func attachResults(_ items: [AgentTranscriptItem]) -> [AgentTranscriptItem] {
        var output: [AgentTranscriptItem] = []
        output.reserveCapacity(items.count)
        var openCalls: [String: Int] = [:]
        for item in items {
            switch item.kind {
            case .toolCall(let call):
                if let id = call.toolUseID, call.result == nil { openCalls[id] = output.count }
                output.append(item)
            case .toolResult(let result):
                if let id = result.toolUseID, let index = openCalls.removeValue(forKey: id),
                   case .toolCall(var call) = output[index].kind {
                    call.result = result
                    output[index].kind = .toolCall(call)
                } else {
                    output.append(item)
                }
            case .userText(let text):
                output += AgentdReport.items(for: item, text: text) ?? AgentSentText.items(for: item, text: text) ?? [item]
            default:
                output.append(item)
            }
        }
        return output
    }
}
