import Foundation

/// bot 在 Mac 上的说法；两端共用的在 `ConsoleCopy`。
@MainActor
enum BotCopy {
    static var occupied: String {
        String(localized: "这个会话正在别处运行（旧版控制台或终端）。在那边结束后，这里自动接着聊。",
               comment: "Bot 的状态：它的会话还开在别的进程里，两边不能同时写")
    }

    static func title(_ state: BotRuntime.State, isWorking: Bool) -> String {
        if state == .occupied { return String(localized: "会话正在别处运行", comment: "Bot 的状态，在侧栏一行里") }
        return ConsoleCopy.state(ConsoleRemote.stateName(state), connected: true, working: isWorking)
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
