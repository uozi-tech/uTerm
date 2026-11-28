import Foundation
import Observation

/// 一个控制台：在某个目录里常驻一个 `claude`，带上 uTerm 的聊天桥接（channel），开起来先跑 `startPrompt`
///（通常是一个技能，如 `/triage`）。只存本机，不跨设备同步：目录与 Claude Code 都是这台 Mac 上的。
nonisolated struct ConsoleProfile: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: UUID
    var name: String
    /// 绝对路径。`claude` 在这里起，项目的 CLAUDE.md 与技能从这里读。
    var directory: String
    /// 开起来后交给 Claude 的第一句话。可以空着。
    var startPrompt: String
    /// `--model` 的值；空着用 Claude Code 自己的缺省。
    var model: String?
    /// 带上 Claude Code 的 Remote Control（`--remote-control <名字>`）：Claude 要你决定时能经 Claude App 推到手机上
    ///（`PushNotification`，Anthropic 的推送；uTerm 自己没有推送）。老数据没有这个键，算关。
    var remoteControl: Bool?

    init(id: UUID = UUID(), name: String, directory: String, startPrompt: String = "", model: String? = nil,
         remoteControl: Bool? = nil) {
        self.id = id
        self.name = name
        self.directory = directory
        self.startPrompt = startPrompt
        self.model = model
        self.remoteControl = remoteControl
    }

    /// 新建时给的缺省名：目录的最后一段。
    static func defaultName(for directory: String) -> String {
        let last = (directory as NSString).lastPathComponent
        return last.isEmpty ? directory : last
    }
}

/// 起控制台在终端里敲的那一行。和「继续这个会话」同一套规矩（`ClaudeResumeCommand`）：目录、文件按单引号
/// 引起来，开场白、模型名只收单行、没有控制字符；任何一样不合规矩就不给命令，不会拼出能注入别的命令的东西。
nonisolated enum ConsoleLaunchCommand {
    /// channel 在 MCP 配置里的名字，也是 `--dangerously-load-development-channels server:<名字>` 里的那个。
    static let serverName = "uterm-console"
    /// `TerminalTrackedRun.validate` 的上限。
    static let maxBytes = 4096

    enum Failure: Error, Equatable {
        case directory
        case configPath
        case startPrompt
        case model
        case tooLong
    }

    /// `bridgePath` 给了时，起 claude 之前先在这个目录的本地配置（`claude mcp … --scope local`，只在本机、只管这个目录）
    /// 登记一份休眠的桥接（`dormantEntry`）。Claude Code 启动时的 channel 提示只认 `.mcp.json` 与用户 / 本地配置里的名字，
    /// 不认 `--mcp-config`，不登记就会多一行黄字「no MCP server configured with that name」（不影响收消息）。同名时
    /// `--mcp-config` 那份顶掉本地那份（实测只起前者），所以控制台照常；同目录的普通会话起到的是休眠那份：不声明 channel、
    /// 没有工具、不连 uTerm，不会抢控制台的消息。每次先删再加，App 挪了位置也跟着更新。
    static func make(profile: ConsoleProfile, mcpConfigPath: String, bridgePath: String? = nil) -> Result<String, Failure> {
        guard let directory = ClaudeResumeCommand.quotedDirectory(profile.directory) else { return .failure(.directory) }
        guard let config = ClaudeResumeCommand.quotedDirectory(mcpConfigPath) else { return .failure(.configPath) }
        var command = "cd -- \(directory) && "
        if let bridgePath {
            guard bridgePath.hasPrefix("/"), let entry = quotedArgument(dormantEntry(bridgePath: bridgePath)) else {
                return .failure(.configPath)
            }
            command += "{ claude mcp remove --scope local \(serverName) >/dev/null 2>&1;"
                + " claude mcp add-json --scope local \(serverName) \(entry) >/dev/null 2>&1; true; } && "
        }
        // 只加载控制台自己的桥接，不带用户 / 项目 / 插件里的其他 MCP：用户机器上可能装着上百个工具的 MCP（实测一个逆向
        // 工具集 207 个工具约 30 万 token），而 shell 里设了 CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS 时工具搜索是关的、
        // 全部定义每一轮都进上下文，工作流的每个子代理都背着它，一次分诊上千万 token。
        command += "claude --strict-mcp-config --mcp-config \(config)"
        command += " --dangerously-load-development-channels server:\(serverName)"
        if let model = profile.model?.trimmingCharacters(in: .whitespaces), !model.isEmpty {
            guard isModelName(model) else { return .failure(.model) }
            command += " --model \(model)"
        }
        if profile.remoteControl == true {
            // 名字一定带上：`--remote-control` 的名字可省，省了的话后面的参数会被它当成名字。
            let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            command += " --remote-control " + (quotedArgument(name.isEmpty ? "uTerm" : name) ?? "'uTerm'")
        }
        let prompt = profile.startPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prompt.isEmpty {
            guard let quoted = quotedArgument(prompt) else { return .failure(.startPrompt) }
            // `--dangerously-load-development-channels` 收多个值，后面紧跟的开场白会被它当成又一个 channel（Claude Code
            // 报 entries must be tagged、直接退出），`--` 结束选项后才是位置参数。
            command += " -- \(quoted)"
        }
        guard command.utf8.count <= maxBytes else { return .failure(.tooLong) }
        return .success(command)
    }

    /// 单行、没有控制字符的参数，按 POSIX shell 的单引号规则引起来。开头是 `-` 的会被 claude 当成选项，
    /// 前面加 `--` 分不开（claude 的 prompt 是位置参数），所以直接不收。
    static func quotedArgument(_ value: String) -> String? {
        guard !value.hasPrefix("-"),
              !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `claude-opus-5-5`、`sonnet`、`opus[1m]` 这类：字母数字与 `-._[]`，不用引号。
    static func isModelName(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 80, !value.hasPrefix("-") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._[]")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// 本地配置里那份休眠桥接的登记内容（`claude mcp add-json` 的 JSON）。
    static func dormantEntry(bridgePath: String) -> String {
        let entry: [String: Any] = ["type": "stdio", "command": bridgePath, "args": ["--dormant"]]
        let data = (try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// 给 `claude --mcp-config` 的文件内容：只登记 uTerm 的桥接。环境变量把控制台 id、要连的 socket、收附件的目录
    /// 交给它（Claude Code 拉起 MCP 服务时照这里设环境）。
    static func mcpConfig(bridgePath: String, consoleID: UUID, socketPath: String, inboxPath: String) -> Data {
        let config: [String: Any] = [
            "mcpServers": [
                serverName: [
                    "type": "stdio",
                    "command": bridgePath,
                    "args": [String](),
                    "env": [
                        "UTERM_CONSOLE_ID": consoleID.uuidString,
                        "UTERM_CONSOLE_SOCKET": socketPath,
                        "UTERM_CONSOLE_INBOX": inboxPath,
                        "UTERM_CONSOLE_TRANSPORT": "uterm",
                    ],
                ],
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys,
                                                                                .withoutEscapingSlashes])) ?? Data()
    }
}

/// 控制台列表。存在本机偏好里（`DefaultsKey.consoleProfiles`，JSON）。
@MainActor
@Observable
final class ConsoleProfileStore {
    static let shared = ConsoleProfileStore()

    private(set) var profiles: [ConsoleProfile]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        profiles = Self.load(from: defaults)
    }

    func profile(_ id: UUID) -> ConsoleProfile? { profiles.first { $0.id == id } }

    func upsert(_ profile: ConsoleProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        save()
    }

    func remove(_ id: UUID) {
        profiles.removeAll { $0.id == id }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: DefaultsKey.consoleProfiles)
    }

    nonisolated static func load(from defaults: UserDefaults) -> [ConsoleProfile] {
        guard let data = defaults.data(forKey: DefaultsKey.consoleProfiles),
              let profiles = try? JSONDecoder().decode([ConsoleProfile].self, from: data) else { return [] }
        return profiles
    }
}
