import Foundation

/// 同一个会话同一时刻只能有一边在写：经 `agentd` 跑的（`AgentdSession`），或者终端里的编码工具。两边各写各的会把同一份
/// 记录写岔。App 里只有一份（每台机器一份）。
@MainActor
final class AgentSessionWriters {
    typealias Key = AgentLiveSession.Key

    /// 这台 Mac 上的。
    static let shared = AgentSessionWriters()
    private static var servers: [UUID: AgentSessionWriters] = [:]

    /// 一台 SSH 主机上的。
    static func server(_ id: UUID) -> AgentSessionWriters {
        if let writers = servers[id] { return writers }
        let writers = AgentSessionWriters()
        servers[id] = writers
        return writers
    }

    private var chats: [Key: UUID] = [:]
    /// 旧版 Code 在终端里跑着、升级后接回成普通终端的会话：Code 不再管它，但它还在写。
    private var terminals: [Key: WeakTerminal] = [:]

    private struct WeakTerminal { weak var terminal: (any AgentTerminalActivity)? }

    /// 占住一个会话。已经被别的占着时为 false。
    func claim(_ key: Key, for chat: UUID) -> Bool {
        if let holder = chats[key], holder != chat { return false }
        chats[key] = chat
        return true
    }

    func release(chat: UUID) {
        chats = chats.filter { $0.value != chat }
    }

    func chat(holding key: Key) -> UUID? { chats[key] }

    func noteTerminal(_ terminal: any AgentTerminalActivity, writing key: Key) {
        terminals = terminals.filter { $0.value.terminal != nil }
        terminals[key] = WeakTerminal(terminal: terminal)
    }

    func isTerminalWriting(_ key: Key) -> Bool {
        guard let terminal = terminals[key]?.terminal else { return false }
        return !terminal.agentHasExited
    }

    /// 找这台 Mac 上命令行里带着这个会话 ID 的编码工具进程（`claude --resume <ID>`、`codex resume <ID>`、`agy --conversation <ID>`，不管在哪个终端里开的）。
    /// 只认 UUID，拼进命令是安全的；`usesSystemPaths`：SSH 主机上工具不一定在 macOS 的那几个位置。`ps` 自己和这条命令的 shell 不算。
    nonisolated static func processCheckCommand(sessionID: String, usesSystemPaths: Bool = true) -> String? {
        guard UUID(uuidString: sessionID) != nil else { return nil }
        let (bin, usr) = usesSystemPaths ? ("/bin/", "/usr/bin/") : ("", "")
        return "\(bin)ps -axo command= | \(usr)grep -i -F -- '\(sessionID)' | \(usr)grep -E '(^|/)(claude|codex|agy)( |$)' | \(usr)grep -v -E '(^|/)(grep|sh|zsh|bash) ' | \(usr)head -n 1"
    }
}

/// 终端里的编码工具还在不在跑（Mac 的终端窗格）。
@MainActor
protocol AgentTerminalActivity: AnyObject {
    var agentHasExited: Bool { get }
}

/// 在 Code 里经 `agentd` 跑过的会话。编码工具把这样的会话记成「程序调用的」，历史列表本来不列；记下它们的 ID，列表照样列出来，
/// 退出之后还能接着聊。只存本机，不存标题与内容。
@MainActor
enum AgentChatLedger {
    static let limit = 1000

    static func sessionIDs(in defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: DefaultsKey.codeChatSessions) ?? [])
    }

    static func record(_ sessionID: String, in defaults: UserDefaults = .standard) {
        var ids = defaults.stringArray(forKey: DefaultsKey.codeChatSessions) ?? []
        guard ids.last != sessionID else { return }
        ids.removeAll { $0 == sessionID }
        ids.append(sessionID)
        defaults.set(Array(ids.suffix(limit)), forKey: DefaultsKey.codeChatSessions)
    }
}
