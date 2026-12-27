import Foundation

/// bot 在 Mac 上的说法；两端共用的在 `ConsoleCopy`。
@MainActor
enum BotCopy {
    static var occupied: String {
        String(localized: "这个会话正在别处运行（旧版控制台或终端）。在那边结束后，这里自动接着聊。",
               comment: "Bot 的状态：它的会话还开在别的进程里，两边不能同时写")
    }

    static func waiting(_ count: Int) -> String {
        String(localized: "\(count) 项等你处理", comment: "Bot 一行：没批的计划、没答的权限和问题")
    }

    /// `waiting`：它停下来等着用户的有几项。有的话不说「待命」：那像是什么事都没有。
    static func title(_ state: BotRuntime.State, isWorking: Bool, waiting: Int = 0) -> String {
        if state == .running, !isWorking, waiting > 0 { return Self.waiting(waiting) }
        if state == .occupied { return String(localized: "会话正在别处运行", comment: "Bot 的状态，在侧栏一行里") }
        return ConsoleCopy.state(ConsoleRemote.stateName(state), connected: true, working: isWorking)
    }

    /// 换了工具之后聊天里的一句。
    static func changedTool(to tool: AgentHistoryTool, resumes: Bool, carrying count: Int) -> String {
        let name = tool.displayName
        return switch (resumes, count > 0) {
        case (false, true): String(localized: "换成了 \(name)，开始新的会话。最近的 \(count) 条聊天会随你的下一条消息一起交给它，更早的它不知道。", comment: "Bot 聊天里的系统提示；参数是工具名、条数")
        case (false, false): String(localized: "换成了 \(name)，开始新的会话。", comment: "Bot 聊天里的系统提示；参数是工具名")
        case (true, true): String(localized: "换回了 \(name)，接着用它原来的会话。离开期间的 \(count) 条聊天会随你的下一条消息一起交给它。", comment: "Bot 聊天里的系统提示；参数是工具名、条数")
        case (true, false): String(localized: "换回了 \(name)，接着用它原来的会话。", comment: "Bot 聊天里的系统提示；参数是工具名")
        }
    }

    static func daemonExited(_ date: Date) -> String {
        String(localized: "后台程序在 \(date.formatted(date: .omitted, time: .shortened)) 意外退出，已经重新启动。当时没做完的停在了那里。", comment: "Bot 聊天里的系统提示；参数是时间")
    }

    static func missedRun(_ date: Date) -> String {
        String(localized: "错过了定在 \(date.formatted(date: .abbreviated, time: .shortened)) 的自动运行，那时它没有在运行。需要的话跟它说一声。", comment: "Bot 聊天里的系统提示；参数是时间")
    }

    /// 空着的时候会怎样，写在名字下面；从最全的到最短的。正在做事时不说。
    static func idle(_ driver: BotDriver) -> [String] {
        let auto = driver.session?.auto
        // 和任务条、右侧列表数同一份；旧的 `agentd` 列不全时才用它自己报的数。
        let running = driver.session?.chatRuns.count(where: \.status.isActive) ?? 0
        if running > 0 || (auto?.background ?? 0) > 0 { return [AgentSessionText.waitingForBackground(running > 0 ? running : auto?.background ?? 0)] }
        guard driver.runsAlone, auto?.isPaused != true else {
            let ready = ConsoleCopy.state(.running, connected: true)
            return [ready + " · " + AgentSessionText.neverRuns, AgentSessionText.neverRuns]
        }
        return AgentSessionText.runsAlone(next: auto?.nextRunAt)
    }

    static var runsAloneHint: String {
        String(localized: "它自己定了时间或循环时，到点就开始，不用你说话，会用掉额度；打开时先把没做完的接着做。没人说话时最多连着运行 20 轮。退出 uTerm 后也会运行；重启电脑后要打开 uTerm。",
               comment: "Bot 编辑面板：自动运行的说明")
    }

    static var cannotRunAlone: String {
        String(localized: "这个工具没有定时和循环，不会自动运行。", comment: "Bot 编辑面板：Codex、Antigravity")
    }

    static var cannotChangeTool: String {
        String(localized: "正在做事或等你批准时不能换工具", comment: "Bot 编辑面板")
    }

    static func tone(_ state: BotRuntime.State) -> ConsoleCopy.Tone {
        state == .occupied ? .warning : ConsoleCopy.stateTone(ConsoleRemote.stateName(state), connected: true)
    }

    static func problem(_ problem: BotProfile.Problem) -> String {
        switch problem {
        case .directory: String(localized: "工作目录必须是绝对路径，且不能含换行等控制字符")
        case .model: String(localized: "模型名里有不能用的字符", comment: "Bot 编辑面板")
        }
    }
}
