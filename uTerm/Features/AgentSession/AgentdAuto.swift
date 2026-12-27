import Foundation

/// 没人说话时会话会不会自己接着做（`agentd` 的 `autoRun`，只有 Claude Code 有）。
///
/// Claude Code 的进程还在，后台任务做完了、定好的时间到了，它会自己开始一轮。`agentd` 有后台任务时留着进程；定时只给开了自动运行的
/// 会话（bot）留。说明见 `docs/agent-session.md`「自己接着做」。
nonisolated struct AgentdAuto: Equatable, Sendable {
    /// 能自己开始一轮的原因。
    nonisolated enum Origin: String, Equatable, Sendable {
        /// 派出的任务做完了，结果送回来。
        case tasks
        case background
        case schedule
        /// 接着做没做完的事：用户点了开始，或者上次被切断了。
        case resume = "continue"
    }

    var isEnabled: Bool
    /// 连着自己跑到上限了，等用户说话。
    var isPaused: Bool
    var limit: Int
    var nextRunAt: Date?
    /// 还在跑的后台任务有几个。
    var background: Int
    /// 当时没有在运行、错过了的（一次性的）。
    var missed: [Date]

    init?(json: [String: Any]?) {
        guard let json, let enabled = json["enabled"] as? Bool else { return nil }
        isEnabled = enabled
        isPaused = json["paused"] as? Bool ?? false
        limit = json["limit"] as? Int ?? 0
        nextRunAt = (json["nextRunAt"] as? String).flatMap(Self.date)
        background = json["background"] as? Int ?? 0
        missed = (json["missed"] as? [String] ?? []).compactMap(Self.date)
    }

    /// Go 写的时间：小数位数不定，也可能没有。
    static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

/// 审批方式：同一个项目里上次选的。按机器、工具、目录记，只存本机。「完全访问」不记：每次都要用户自己选。
@MainActor
enum AgentApprovalChoices {
    static let limit = 300

    static func last(_ tool: AgentHistoryTool, in directory: String, on place: String, defaults: UserDefaults) -> AgentdApprovalMode? {
        let entries = defaults.stringArray(forKey: DefaultsKey.codeApprovalChoices) ?? []
        let prefix = key(tool, directory, place)
        return entries.last { $0.hasSuffix(prefix) }.flatMap { AgentdApprovalMode(rawValue: String($0.dropLast(prefix.count))) }
    }

    static func remember(_ mode: AgentdApprovalMode, for tool: AgentHistoryTool, in directory: String, on place: String, defaults: UserDefaults) {
        let suffix = key(tool, directory, place)
        var entries = (defaults.stringArray(forKey: DefaultsKey.codeApprovalChoices) ?? []).filter { !$0.hasSuffix(suffix) }
        if mode != .fullAccess { entries.append(mode.rawValue + suffix) }
        defaults.set(Array(entries.suffix(limit)), forKey: DefaultsKey.codeApprovalChoices)
    }

    private static func key(_ tool: AgentHistoryTool, _ directory: String, _ place: String) -> String {
        ["", place, tool.rawValue, ClaudeProjectPath.normalized(directory) ?? directory].joined(separator: "\t")
    }
}

extension AgentSessionText {
    static func notice(_ origin: AgentdAuto.Origin) -> String {
        switch origin {
        case .tasks: AgentdReport.noticeText
        case .background: String(localized: "后台任务做完了，接着做", comment: "Code 会话：没人说话，它自己开始的一轮")
        case .resume: AgentdReport.continueText
        case .schedule: String(localized: "到了定好的时间，自动运行", comment: "Code 会话：没人说话，它自己开始的一轮")
        }
    }

    static func waitingForBackground(_ count: Int) -> String {
        String(localized: "在等 \(count) 个后台任务，做完会接着做", comment: "Code 会话、bot 的状态")
    }

    /// 开着自动运行、空着的时候怎么说，从最全的到最短的：放不下就用后面的。不写「待命」：像是要到下一个定时才动。
    static func runsAlone(next: Date?) -> [String] {
        let on = String(localized: "自动运行已开启", comment: "bot 的状态")
        let works = String(localized: "有事会接着做", comment: "bot 的状态，接在「自动运行已开启」后面")
        guard let next else { return [[on, works], [on]].map { $0.joined(separator: " · ") } }
        let when = Calendar.current.isDateInToday(next) ? next.formatted(date: .omitted, time: .shortened)
            : next.formatted(.dateTime.month().day().hour().minute())
        let timer = String(localized: "下一个定时 \(when)", comment: "bot 的状态：它自己定的时间；参数是时间")
        return [[on, works, timer], [on, timer], [on]].map { $0.joined(separator: " · ") }
    }

    static func approvalChanged(_ original: AgentdApprovalMode) -> String {
        String(localized: "原来在终端里是「\(name(original))」，迁移后变成了「每次询问」，所以每一步都要你批准。", comment: "Bot：从旧控制台迁来的；参数是审批方式")
    }

    static func restoreApproval(_ original: AgentdApprovalMode) -> String {
        String(localized: "恢复为「\(name(original))」", comment: "Bot：恢复原来的审批方式；参数是审批方式")
    }

    static var keepAsking: String { String(localized: "保持每次询问", comment: "Bot：不恢复原来的审批方式") }

    static var fromNextTurn: String {
        String(localized: "正在跑的这一轮不变，从下一条起生效。", comment: "审批方式的菜单：正忙时换了什么时候算")
    }

    static var neverRuns: String { String(localized: "不会自动运行", comment: "bot 的状态：只在有人说话时做事") }

    static func paused(_ limit: Int) -> String {
        String(localized: "没人说话时已经连着自动运行了 \(limit) 轮，先停下了。", comment: "bot：到了自动运行的上限")
    }
}
