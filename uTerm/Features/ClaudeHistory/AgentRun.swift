import Foundation

/// 主对话之外做着的一件事：编码工具自己开的子代理、后台命令，或者派给别的会话的任务。实时会话、历史记录、常驻条用同一个样子。
nonisolated struct AgentRun: Equatable, Sendable, Identifiable {
    nonisolated enum Kind: Equatable, Sendable { case subagent, command, workflow, task }

    nonisolated enum Status: Equatable, Sendable {
        case running
        /// 停下来等用户批准。
        case waiting
        case completed, failed
        /// 停掉了，或者和会话一起断了。
        case interrupted

        var isActive: Bool { self == .running || self == .waiting }
    }

    /// 子代理的编号（它的记录就叫这个）、任务的编号；都没有就是那次调用的编号。
    var id: String
    /// 派出它的那次调用。
    var toolCallID: String?
    var kind = Kind.subagent
    /// 要做什么；没写的是类型名。
    var name: String
    /// 派活的原话。
    var prompt = ""
    var status: Status
    /// 当前步骤，等审批的是等什么，出错的是原因。
    var step = ""
    var startedAt: Date?
    var completedAt: Date?
    /// 内部的步骤，可能只有最近的一段。Codex 没有。
    var steps: [AgentTranscriptItem] = []
    var failedSteps = 0
    /// 结束时它自己说的一句（退出码、结果）。
    var summary = ""
    /// 等的是哪张审批卡（`AgentdSessionFeed.Slot.approval`），点一下跳过去。
    var approvalSlot: String?
    /// 是哪一个派出它的（工作流里的子代理、子代理的子代理）。
    var parentID: String?

    var duration: TimeInterval? {
        guard let startedAt, let completedAt else { return nil }
        return max(0, completedAt.timeIntervalSince(startedAt))
    }

    /// 看它的命令和输出（`AgentRunOutputView`）；子代理、任务看记录。
    var hasOutput: Bool { kind == .command || kind == .workflow }
}

/// 一轮从哪开始、跑没跑完。实时会话由数据源给（历史记录里没有，按提问和时间算），不画出来。
nonisolated struct AgentTurnMark: Equatable, Sendable {
    var isRunning: Bool
    var duration: TimeInterval?
}

/// 折起来的一段过程：一轮结束后是整个过程，进行中是已经做完的几步。
nonisolated struct AgentProcess: Equatable, Sendable {
    let items: [AgentTranscriptItem]
    let isFinished: Bool
    let duration: TimeInterval?
    /// 展开状态的键：接着做、往前翻一页都不变。
    let key: String
    /// 几步出错了。
    let failed: Int

    init(items: [AgentTranscriptItem], isFinished: Bool, duration: TimeInterval? = nil, key: String) {
        self.items = items
        self.isFinished = isFinished
        self.duration = duration
        self.key = key
        failed = items.count(where: \.hasFailed)
    }

    var id: String { items[0].id }
    static let slotPrefix = "process:"
    var slotID: String { Self.slotPrefix + key }
}

nonisolated extension AgentTranscriptItem {
    /// 过程里的一步：思考、工具调用。
    var isStep: Bool {
        switch kind {
        case .thinking, .toolCall, .toolResult: true
        default: false
        }
    }

    /// 出错了；用户没让做、中途停下的不算。
    var hasFailed: Bool {
        switch kind {
        case .toolCall(let call): call.run.map { $0.status == .failed } ?? (call.result?.isError == true && !call.isSkipped)
        case .toolResult(let result): result.isError
        default: false
        }
    }

    var duration: TimeInterval? {
        guard let timestamp, let endedAt else { return nil }
        return max(0, endedAt.timeIntervalSince(timestamp))
    }
}

/// 过程里的几句话。
nonisolated enum AgentProcessText {
    /// 「处理了 1 分 42 秒」；不知道用了多久就说做了什么。
    static func title(_ process: AgentProcess) -> String {
        guard process.isFinished, let duration = process.duration, duration >= 1 else { return summary(process.items) }
        return String(localized: "处理了 \(spoken(duration))", comment: "对话：一轮结束后，整个过程折成的一行；参数是时长，如「1 分 42 秒」")
    }

    static func failed(_ count: Int) -> String {
        count == 0 ? "" : String(localized: "\(count) 步出错", comment: "对话：折起来的过程里有几步失败，标红")
    }

    static func spoken(_ duration: TimeInterval) -> String {
        Duration.seconds(Int(duration.rounded())).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }

    /// 行尾的用时：不到 1 秒的不写。
    static func clock(_ duration: TimeInterval) -> String {
        let seconds = Int(duration)
        guard seconds > 0 else { return "" }
        return seconds < 60 ? "\(seconds)s" : Duration.seconds(seconds).formatted(.time(pattern: seconds < 3600 ? .minuteSecond : .hourMinuteSecond))
    }

    /// 做完的几步并成一句：「读取了 3 个文件，运行了 2 条命令」，按第一次出现的先后。
    static func summary(_ items: [AgentTranscriptItem]) -> String {
        var order: [Phrase] = [], counts: [Phrase: Int] = [:]
        for item in items {
            guard case .toolCall(let call) = item.kind else { continue }
            let phrase = Phrase(call)
            if counts[phrase] == nil { order.append(phrase) }
            counts[phrase, default: 0] += 1
        }
        guard !order.isEmpty else { return String(localized: "思考", comment: "对话记录里的一步") }
        return order.map { $0.text(counts[$0] ?? 1) }.joined(separator: String(localized: "，", comment: "对话：做完的几步并成一句，几件事之间"))
    }

    private nonisolated enum Phrase: Hashable {
        case read, changed, ran, searched, browsed, delegated, messaged, planned, checked, asked, used

        init(_ call: AgentToolCall) {
            if call.run != nil { self = .delegated; return }
            self = switch AgentToolPresentation.kind(of: call.name) {
            case .read: .read
            case .edit, .write, .delete: .changed
            case .shell: .ran
            case .search, .findFiles, .listDirectory: .searched
            case .webSearch, .webFetch, .browser: .browsed
            case .subagent: .delegated
            case .message: .messaged
            case .plan, .progress: .planned
            case .schedule, .backgroundTask: .checked
            case .question: .asked
            case .finish, .skill, .findTools, .workflow, .worktree, .sendFile, .other: .used
            }
        }

        func text(_ count: Int) -> String {
            switch self {
            case .read: String(localized: "读取了 \(count) 个文件", comment: "对话：做完的几步并成一句")
            case .changed: String(localized: "改了 \(count) 个文件", comment: "对话：做完的几步并成一句")
            case .ran: String(localized: "运行了 \(count) 条命令", comment: "对话：做完的几步并成一句")
            case .searched: String(localized: "搜索了 \(count) 次", comment: "对话：做完的几步并成一句")
            case .browsed: String(localized: "查了 \(count) 次网页", comment: "对话：做完的几步并成一句")
            case .delegated: String(localized: "派了 \(count) 个子代理", comment: "对话：做完的几步并成一句")
            case .messaged: String(localized: "发了 \(count) 条消息", comment: "对话：做完的几步并成一句；给子代理或别的会话")
            case .planned: String(localized: "更新了计划", comment: "对话：做完的几步并成一句")
            case .checked: String(localized: "查看了后台任务和定时", comment: "对话：做完的几步并成一句")
            case .asked: String(localized: "问了 \(count) 个问题", comment: "对话：做完的几步并成一句")
            case .used: String(localized: "用了 \(count) 次其他工具", comment: "对话：做完的几步并成一句")
            }
        }
    }

    // MARK: 子代理

    /// 「5 个子代理：1 个运行中，1 个等你审批」。
    static func overview(_ runs: [AgentRun]) -> String {
        let counts: [(AgentRun.Status, (Int) -> String)] = [
            (.running, { String(localized: "\($0) 个运行中", comment: "对话：几个子代理各自怎样了") }),
            (.waiting, { String(localized: "\($0) 个等你审批", comment: "对话：几个子代理各自怎样了") }),
            (.completed, { String(localized: "\($0) 个完成", comment: "对话：几个子代理各自怎样了") }),
            (.failed, { String(localized: "\($0) 个失败", comment: "对话：几个子代理各自怎样了") }),
            (.interrupted, { String(localized: "\($0) 个中断", comment: "对话：几个子代理各自怎样了") }),
        ]
        let parts = counts.compactMap { status, text in
            let count = runs.count { $0.status == status }
            return count > 0 ? text(count) : nil
        }.joined(separator: String(localized: "，", comment: "对话：做完的几步并成一句，几件事之间"))
        return String(localized: "\(runs.count) 个子代理：\(parts)", comment: "对话：子代理的汇总；参数是个数、「1 个运行中，1 个等你审批」")
    }

    /// 常驻条的标题：「后台还有 3 个任务，1 个等你审批」。停了、失败的也说一声。
    static func background(_ runs: [AgentRun]) -> String {
        let active = runs.count(where: \.status.isActive), waiting = runs.count { $0.status == .waiting }, ended = runs.count - active
        if active == 0 { return String(localized: "\(ended) 个后台任务没有完成", comment: "输入框上方：后台的活停了或失败了，都不在跑了") }
        if waiting > 0 { return String(localized: "后台还有 \(active) 个任务，\(waiting) 个等你审批", comment: "输入框上方：后台还有活在跑") }
        if ended > 0 { return String(localized: "后台还有 \(active) 个任务，\(ended) 个没有完成", comment: "输入框上方：后台还有活在跑，另有几个停了或失败了") }
        return String(localized: "后台还有 \(active) 个任务", comment: "输入框上方：后台还有活在跑")
    }

    /// 一行里名字后面的那句。
    static func state(_ run: AgentRun) -> String {
        switch run.status {
        case .running, .completed: run.step
        case .waiting: String(localized: "等审批：\(run.step)", comment: "对话：子代理停下来等用户批准；参数是要做什么")
        case .failed: run.step.isEmpty ? String(localized: "失败") : run.step
        case .interrupted where !run.step.isEmpty: run.step
        case .interrupted: String(localized: "会话重启时中断，可重新启动", comment: "对话：子代理没做完就断了")
        }
    }
}
