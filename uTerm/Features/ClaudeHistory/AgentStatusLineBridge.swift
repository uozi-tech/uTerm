import Foundation
import Synchronization

/// 状态栏转接（两端共用）：Claude Code 与 Antigravity 的记录里没有账号额度、也不写上下文窗口多大，只有交给状态栏命令的
/// 那份 JSON 里有（Claude：`rate_limits.five_hour` / `seven_day`、`context_window.context_window_size`；Antigravity：
/// `quota` 的各个 bucket、`context_window`）。我们自己起的 `claude` / `agy` 多带一个 `--settings <文件>`，只在这一次启动里
/// 把状态栏换成主机上的一个小脚本：它把收到的 JSON 存一份，再原样交给你自己配的状态栏命令（没配就什么都不输出，不凭空多一行）。
/// 不改你的 settings.json。
///
/// 主机上的文件都在 `~/.local/share/uterm/statusline/`：
/// - `statusline.sh`：转接脚本（每次连上都按 App 里的这一份重写，改了脚本不会留着旧的）；
/// - `<工具>.settings.json`：传给 `--settings` 的那一份；
/// - `<工具>.original`：你原来配的状态栏命令（连上时从你的 settings.json 里读出来）；没配就没有这个文件；
/// - `<工具>.last.json`：最近一次状态栏的数据（谁最后写算谁的），App 读它；
/// - `<工具>.sessions/<会话 ID>.json`：每个会话最近一次状态栏的数据。额度是账号的，可每个会话手里只有它自己上一次回应带的
///   那份：空闲的会话一重画状态栏，就把旧额度写进 `last.json`、盖掉别的会话刚写的新额度（数字往回掉，过了重置时间的还被
///   说成「已重置」）。所以按会话各存一份，App 把它们全合起来（`AgentRateLimits.Window.fresher`：后一个周期的赢，同一个周期
///   取用得多的），哪个会话最后写都不影响结果；数据在主机上，Mac 和手机读到的是同一份。会话自己的上下文窗口也从这里认；
/// - `<工具>.windows/<模型>`：每个模型最近一次状态栏报的上下文窗口多大（Claude 的记录里只有模型名、不写窗口，同一个
///   模型 Opus 5.5 默认就是 1M）。之后看这个模型的任何会话（不是 uTerm 起的也行）都按它算上下文的百分比。
nonisolated enum AgentStatusLineBridge {
    static let relativeDirectory = ".local/share/uterm/statusline"

    /// 转接的是哪种工具，以及它的用户设置在哪。
    enum Tool: String, Sendable {
        case claude
        case antigravity

        var userSettings: String {
            switch self {
            case .claude: return ".claude/settings.json"
            case .antigravity: return ".gemini/antigravity-cli/settings.json"
            }
        }
    }

    static func directory(home: String) -> String { home + "/" + relativeDirectory }
    static func scriptPath(home: String) -> String { directory(home: home) + "/statusline.sh" }
    static func settingsPath(_ tool: Tool, home: String) -> String { directory(home: home) + "/\(tool.rawValue).settings.json" }
    static func originalPath(_ tool: Tool, home: String) -> String { directory(home: home) + "/\(tool.rawValue).original" }
    static func snapshotPath(_ tool: Tool, home: String) -> String { directory(home: home) + "/\(tool.rawValue).last.json" }
    static func sessionsPath(_ tool: Tool, home: String) -> String { directory(home: home) + "/\(tool.rawValue).sessions" }

    /// 转接脚本。存一份用临时文件 + 改名，App 读到的不会是写了一半的。
    static let script = """
    #!/bin/sh
    # uTerm 的状态栏转接（只在 uTerm 起的 claude / agy 里用，见 --settings）：把状态栏收到的数据存一份给 uTerm 读
    # （账号额度、上下文窗口），再原样交给你自己配的状态栏命令；没配就什么都不显示。你的状态栏照旧在 settings.json 里改，
    # uTerm 每次连上这台主机时重新读一遍。
    dir=$(dirname "$0")
    tool=$1
    input=$(cat)
    tmp="$dir/$tool.last.json.$$"
    printf '%s\\n' "$input" > "$tmp" 2>/dev/null && mv -f "$tmp" "$dir/$tool.last.json" 2>/dev/null
    flat=$(printf '%s' "$input" | tr -d '\\n')
    # 每个会话再各存一份：账号额度要把所有会话的合起来看，last.json 只有一格，会被空闲会话手里的旧数盖掉。
    sid=$(printf '%s' "$flat" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\\([^"]*\\)".*/\\1/p')
    [ -n "$sid" ] || sid=$(printf '%s' "$flat" | sed -n 's/.*"conversation_id"[[:space:]]*:[[:space:]]*"\\([^"]*\\)".*/\\1/p')
    if [ -n "$sid" ]; then
      name=$(printf '%s' "$sid" | tr -c 'A-Za-z0-9._-' '_')
      stmp="$dir/$tool.sessions/$name.json.$$"
      mkdir -p "$dir/$tool.sessions" 2>/dev/null && printf '%s\\n' "$input" > "$stmp" 2>/dev/null \\
        && mv -f "$stmp" "$dir/$tool.sessions/$name.json" 2>/dev/null
    fi
    win=$(printf '%s' "$flat" | sed -n 's/.*"context_window_size"[[:space:]]*:[[:space:]]*\\([0-9][0-9]*\\).*/\\1/p')
    model=$(printf '%s' "$flat" | sed -n 's/.*"model"[[:space:]]*:[[:space:]]*{[^}]*"id"[[:space:]]*:[[:space:]]*"\\([^"]*\\)".*/\\1/p')
    if [ -n "$win" ] && [ "$win" != 0 ] && [ -n "$model" ]; then
      key=$(printf '%s' "$model" | sed 's/\\[.*//' | tr 'A-Z' 'a-z' | tr -c 'a-z0-9._-' '_')
      mkdir -p "$dir/$tool.windows" 2>/dev/null && printf '%s\\n' "$win" > "$dir/$tool.windows/$key" 2>/dev/null
    fi
    if [ -s "$dir/$tool.original" ]; then
      printf '%s\\n' "$input" | sh -c "$(cat "$dir/$tool.original")"
    fi

    """

    /// POSIX shell 的单引号。
    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 装好（或刷新）这种工具的转接，返回要传给 `--settings` 的文件。读你的 settings.json 失败（没有这个文件）当作没配状态栏。
    static func install(_ tool: Tool, provider: any SFTPProviding, home: String) async throws -> String {
        let user = (try? await provider.download(remotePath: home + "/" + tool.userSettings, maximumBytes: 1 << 20))
            .flatMap(UserStatusLine.init(settings:))
        let directory = directory(home: home)
        try await createDirectories(directory, provider: provider)
        try await writeIfChanged(scriptPath(home: home), Data(script.utf8), provider: provider)
        let settings = settingsJSON(tool, scriptPath: scriptPath(home: home), user: user)
        try await writeIfChanged(settingsPath(tool, home: home), settings, provider: provider)
        if let command = user?.command {
            try await writeIfChanged(originalPath(tool, home: home), Data(command.utf8), provider: provider)
        } else {
            try? await provider.removeFile(originalPath(tool, home: home))
        }
        await pruneSessions(tool, provider: provider, home: home)
        return settingsPath(tool, home: home)
    }

    /// 删掉一种工具的状态栏转接（用户拒绝了）：它的配置、原状态栏命令、存下的数据、`extraDirectory`（读额度的探针）。
    /// 别的工具也都没了时，连转接脚本和目录一起删。尽力而为，删不掉的不报。
    static func uninstall(_ tool: Tool, extraDirectory: String, provider: any SFTPProviding, home: String) async {
        for path in [settingsPath(tool, home: home), originalPath(tool, home: home), snapshotPath(tool, home: home)] {
            try? await provider.removeFile(path)
        }
        for tree in [sessionsPath(tool, home: home), directory(home: home) + "/\(tool.rawValue).windows", extraDirectory] {
            try? await RemoteFileOperations.removeTree(at: tree, provider: provider)
        }
        let directory = directory(home: home)
        guard let left = try? await provider.list(path: directory),
              left.allSatisfy({ $0.name == "statusline.sh" }) else { return }
        try? await provider.removeFile(scriptPath(home: home))
        try? await provider.removeDirectory(directory)
    }

    /// 传给 `--settings` 的 JSON：状态栏换成转接脚本。Claude 照抄你的 `padding`；Antigravity 没配自己的状态栏时叠在自带的
    /// 那一行下面（`stack_with_default`，脚本什么都不输出，看到的还是自带的），配了就照你的。
    static func settingsJSON(_ tool: Tool, scriptPath: String, user: UserStatusLine?) -> Data {
        var line: [String: Any] = ["type": "command", "command": "sh \(quoted(scriptPath)) \(tool.rawValue)"]
        if let padding = user?.padding { line["padding"] = padding }
        if tool == .antigravity { line["stack_with_default"] = user?.command == nil ? true : (user?.stacksWithDefault ?? false) }
        return (try? JSONSerialization.data(withJSONObject: ["statusLine": line], options: [.sortedKeys])) ?? Data()
    }

    /// 你在 settings.json 里配的状态栏。
    struct UserStatusLine: Equatable, Sendable {
        var command: String?
        var padding: Int?
        var stacksWithDefault: Bool?

        init?(settings data: Data) {
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let line = object["statusLine"] as? [String: Any] else { return nil }
            let command = (line["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            // 关掉了自定义状态栏（Antigravity 的 `enabled: false`）：当作没配。
            self.command = (line["enabled"] as? Bool == false || command?.isEmpty != false) ? nil : command
            padding = (line["padding"] as? NSNumber)?.intValue
            stacksWithDefault = line["stack_with_default"] as? Bool
        }
    }

    /// 读最近一次状态栏的数据、各个会话各自那一份、各模型的上下文窗口；都没有（还没起过、没装上）为 nil。
    /// 额度是把 `last.json` 与每个会话的那份合起来的（`AgentStatusLineSnapshot.absorb`）。`cache`：没变过的会话文件不重读。
    static func readSnapshot(_ tool: Tool, provider: any SFTPProviding, home: String,
                             cache: AgentStatusLineState? = nil) async -> AgentStatusLineSnapshot? {
        let path = snapshotPath(tool, home: home)
        var snapshot: AgentStatusLineSnapshot?
        if let stat = try? await provider.stat(path),
           let data = try? await provider.download(remotePath: path, maximumBytes: 1 << 20) {
            snapshot = AgentStatusLineSnapshot.parse(data, at: stat.mtime)
        }
        let sessions = await readSessions(tool, provider: provider, home: home, cache: cache)
        let windows = await readModelWindows(tool, provider: provider, home: home)
        guard snapshot != nil || !windows.isEmpty || !sessions.isEmpty else { return nil }
        var result = snapshot ?? AgentStatusLineSnapshot()
        result.modelWindows = windows
        result.absorb(sessions: sessions)
        return result
    }

    /// 只看最近这么久写过的会话文件（最长的时间窗是一周，再旧的读数没有用），最多这么多份（新写的在前）。
    static let sessionMaxAge: TimeInterval = 8 * 86_400
    static let sessionLimit = 32

    /// `<工具>.sessions/` 下每个会话一个 `<会话 ID>.json`（内容同 `last.json`，修改时间就是那份读数的时间）。
    /// 脚本写到一半的临时文件（`.json.<进程号>`）不读。
    static func readSessions(_ tool: Tool, provider: any SFTPProviding, home: String,
                             cache: AgentStatusLineState? = nil, now: Date = Date()) async -> [AgentStatusLineSnapshot] {
        let directory = sessionsPath(tool, home: home)
        guard let entries = try? await provider.list(path: directory) else { return [] }
        let recent = entries
            .filter { !$0.isDirectory && $0.name.hasSuffix(".json") }
            .filter { $0.modifiedAt.map { now.timeIntervalSince($0) < sessionMaxAge } ?? true }
            .sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
            .prefix(sessionLimit)
        var found: [AgentStatusLineSnapshot] = []
        for entry in recent {
            if let cached = cache?.session(entry) {
                found.append(cached)
                continue
            }
            guard let data = try? await provider.download(remotePath: directory + "/" + entry.name, maximumBytes: 1 << 20),
                  let snapshot = AgentStatusLineSnapshot.parse(data, at: entry.modifiedAt) else { continue }
            cache?.remember(snapshot, for: entry)
            found.append(snapshot)
        }
        cache?.keepSessions(named: Set(recent.map(\.name)))
        return found
    }

    /// 清掉旧过 `sessionMaxAge` 的会话文件、脚本没来得及改名的临时文件（装的时候顺手做，清不掉不管）。
    static func pruneSessions(_ tool: Tool, provider: any SFTPProviding, home: String, now: Date = Date()) async {
        let directory = sessionsPath(tool, home: home)
        guard let entries = try? await provider.list(path: directory) else { return }
        for entry in entries where !entry.isDirectory {
            guard let modified = entry.modifiedAt else { continue }
            let age = now.timeIntervalSince(modified)
            if age >= sessionMaxAge || (!entry.name.hasSuffix(".json") && age >= 3600) {
                try? await provider.removeFile(directory + "/" + entry.name)
            }
        }
    }

    static func modelWindowsPath(_ tool: Tool, home: String) -> String { directory(home: home) + "/\(tool.rawValue).windows" }

    /// `<工具>.windows/` 下每个模型一个文件，内容是窗口大小。
    static func readModelWindows(_ tool: Tool, provider: any SFTPProviding, home: String) async -> [String: Int] {
        let directory = modelWindowsPath(tool, home: home)
        guard let entries = try? await provider.list(path: directory) else { return [:] }
        var windows: [String: Int] = [:]
        for entry in entries.prefix(64) where !entry.isDirectory {
            guard let data = try? await provider.download(remotePath: directory + "/" + entry.name, maximumBytes: 64),
                  let size = Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
                  size > 0 else { continue }
            windows[entry.name] = size
        }
        return windows
    }

    /// 模型名在 `<工具>.windows/` 里的文件名：去掉 `[1m]` 这类后缀、小写、别的字符换成 `_`（同脚本里的那一句）。
    static func modelKey(_ model: String) -> String {
        let base = model.split(separator: "[", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? model
        return String(base.lowercased().map { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-") ? ch : "_"
        })
    }

    static func createDirectories(_ directory: String, provider: any SFTPProviding) async throws {
        if (try? await provider.stat(directory)) != nil { return }
        var path = ""
        for component in directory.split(separator: "/") {
            path += "/" + component
            if (try? await provider.stat(path)) == nil { try await provider.createDirectory(path) }
        }
    }

    static func writeIfChanged(_ path: String, _ data: Data, provider: any SFTPProviding) async throws {
        if let existing = try? await provider.download(remotePath: path, maximumBytes: 1 << 20), existing == data { return }
        try await provider.write(path, data: data)
    }
}

/// 状态栏数据里我们要的几样。
nonisolated struct AgentStatusLineSnapshot: Equatable, Sendable {
    /// 状态栏里当前会话正在用的模型（Claude Code 的 `model.id` / `model.display_name`）。
    nonisolated struct ModelInfo: Equatable, Sendable {
        var id: String? = nil
        var displayName: String? = nil
        var at: Date? = nil

        var names: [String] { [id, displayName].compactMap { $0 } }
    }

    var sessionID: String? = nil
    /// 上下文窗口多大（Claude 的状态栏才有）。
    var contextWindow: Int? = nil
    /// 这份状态栏数据里报的当前模型。
    var model: ModelInfo? = nil
    var rateLimits: AgentRateLimits? = nil
    /// 这份数据是几时写的（文件的修改时间）。
    var at: Date? = nil
    /// 各模型最近一次报的上下文窗口（`<工具>.windows/`，键是 `AgentStatusLineBridge.modelKey`）。
    var modelWindows: [String: Int] = [:]
    /// 各个会话自己报的上下文窗口（`<工具>.sessions/`，键是小写的会话 ID）：同一个模型在不同会话里窗口可以不一样
    /// （200k 与 1M），认得这个会话时比按模型猜准。
    var sessionWindows: [String: Int] = [:]
    /// 各个会话最近一次状态栏报的模型（`<工具>.sessions/`，键是小写的会话 ID）：在会话里 `/model` 切了模型后立刻更新，
    /// 不用等下一次模型回应写进记录。
    var sessionModels: [String: ModelInfo] = [:]

    /// 这个会话的上下文窗口：它自己报过的；没有为 nil（再按模型取 `modelWindows`）。
    func contextWindow(forSession id: String) -> Int? {
        let id = id.lowercased()
        return sessionWindows[id] ?? (sessionID == id ? contextWindow : nil)
    }

    /// 这个会话最近一次状态栏报的模型；没有为 nil。
    func model(forSession id: String) -> ModelInfo? {
        let id = id.lowercased()
        return sessionModels[id] ?? (sessionID == id ? model : nil)
    }

    /// 并进各个会话各自那份状态栏数据：额度按时间窗取更新的那份读数（`AgentRateLimits.Window.merge`），每格带着它那个
    /// 会话文件的时间；会话各自的上下文窗口与模型记下来。整份的时间取最新写的那份的。
    mutating func absorb(sessions: [AgentStatusLineSnapshot]) {
        if let sessionID, let contextWindow { sessionWindows[sessionID] = contextWindow }
        if let sessionID, let model { Self.remember(model, forSession: sessionID, in: &sessionModels) }
        var windows = (rateLimits?.windows ?? []).map { $0.observed(at: at) }
        var plan = rateLimits?.plan
        for session in sessions {
            if let id = session.sessionID, let window = session.contextWindow { sessionWindows[id] = window }
            if let id = session.sessionID, let model = session.model {
                Self.remember(model, forSession: id, in: &sessionModels)
            }
            if let written = session.at, written > (at ?? .distantPast) { at = written }
            guard let limits = session.rateLimits else { continue }
            if plan == nil { plan = limits.plan }
            for window in limits.windows {
                AgentRateLimits.Window.merge(window.observed(at: session.at), into: &windows)
            }
        }
        if !windows.isEmpty { rateLimits = AgentRateLimits(primary: nil, secondary: nil, plan: plan, extra: windows) }
    }

    private static func remember(_ model: ModelInfo, forSession id: String, in map: inout [String: ModelInfo]) {
        if let existing = map[id], (existing.at ?? .distantPast) > (model.at ?? .distantPast) { return }
        map[id] = model
    }

    private static func parseModel(_ raw: Any?, at: Date?) -> ModelInfo? {
        if let object = raw as? [String: Any] {
            let id = (object["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let displayName = (object["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            guard id != nil || displayName != nil else { return nil }
            return ModelInfo(id: id, displayName: displayName, at: at)
        }
        if let id = raw as? String, !id.isEmpty {
            return ModelInfo(id: id, displayName: nil, at: at)
        }
        return nil
    }

    /// Claude Code：`rate_limits.five_hour` / `seven_day` 的 `used_percentage`（0–100）与 `resets_at`（秒）。
    /// Antigravity：`quota` 里每个 bucket 的 `remaining_fraction`（0–1，或只给 `remaining_amount`，那就不知道用了几成，不显示）
    /// 与 `reset_time`（ISO 8601）；bucket 名就是时间窗的名字。两边的 `context_window.context_window_size`（0 是不知道）。
    static func parse(_ data: Data, at: Date?) -> AgentStatusLineSnapshot? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let session = (object["session_id"] as? String) ?? (object["conversation_id"] as? String)
        let window = ((object["context_window"] as? [String: Any])?["context_window_size"] as? NSNumber)?.intValue
        let model = parseModel(object["model"], at: at)
        var windows: [AgentRateLimits.Window] = []
        if let limits = object["rate_limits"] as? [String: Any] {
            // 有哪几个就列哪几个：有的账号没有 5 小时的，有的另有只管某个模型的每周额度（`seven_day_fable` 之类）。
            for key in limits.keys.sorted() {
                guard let entry = limits[key] as? [String: Any],
                      let used = (entry["used_percentage"] as? NSNumber)?.doubleValue else { continue }
                let resets = (entry["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                windows.append(claudeWindow(key: key, used: used, resetsAt: resets))
            }
        }
        if let quota = object["quota"] as? [String: Any] {
            for key in quota.keys.sorted() {
                guard let entry = quota[key] as? [String: Any], entry["disabled"] as? Bool != true,
                      let remaining = (entry["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
                let resets = (entry["reset_time"] as? String).flatMap(ClaudeTimestamp.parse)
                windows.append(antigravityWindow(key: key, used: max(0, min(100, (1 - remaining) * 100)), resetsAt: resets))
            }
        }
        let limits = AgentRateLimits(primary: nil, secondary: nil, plan: object["plan_tier"] as? String, extra: windows)
        return AgentStatusLineSnapshot(sessionID: session?.lowercased(), contextWindow: window.flatMap { $0 > 0 ? $0 : nil },
                                       model: model, rateLimits: limits.windows.isEmpty ? nil : limits, at: at)
    }
}

nonisolated extension AgentStatusLineSnapshot {
    /// Claude 状态栏里 `rate_limits` 的一项：`five_hour` / `seven_day` 是全部模型合计的，后面再跟模型名的
    /// （`seven_day_fable`、`seven_day_opus`）只管那个模型。认不出前缀的照原样当名字。
    static func claudeWindow(key: String, used: Double, resetsAt: Date?) -> AgentRateLimits.Window {
        for (prefix, minutes) in [("five_hour", 300), ("seven_day", 7 * 24 * 60)] where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count).drop { $0 == "_" }
            let scope = rest.isEmpty ? nil : rest.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: " ")
            return AgentRateLimits.Window(usedPercent: used, windowMinutes: minutes, resetsAt: resetsAt, scope: scope)
        }
        return AgentRateLimits.Window(usedPercent: used, windowMinutes: nil, resetsAt: resetsAt, label: key)
    }

    /// Antigravity 状态栏里 `quota` 的一项：`<模型组>-<时间窗>`（如 `gemini-5h`、`gemini-weekly`、`3p-weekly`、
    /// `claude-5h`）。拆出时间窗长度（支持进度预警与排序）与模型组（`3p` 在展示层本地化成「第三方」）；认不出后缀的照原样当名字。
    static func antigravityWindow(key: String, used: Double, resetsAt: Date?) -> AgentRateLimits.Window {
        let parts = key.split(whereSeparator: { $0 == "-" || $0 == "_" })
        if let suffix = parts.last, let minutes = antigravityWindowMinutes(String(suffix)) {
            let prefix = parts.dropLast()
            let scope = prefix.isEmpty ? nil : antigravityScopeName(prefix.map(String.init))
            return AgentRateLimits.Window(usedPercent: used, windowMinutes: minutes, resetsAt: resetsAt, scope: scope)
        }
        return AgentRateLimits.Window(usedPercent: used, windowMinutes: nil, resetsAt: resetsAt, label: key)
    }

    private static func antigravityWindowMinutes(_ raw: String) -> Int? {
        let token = raw.lowercased()
        switch token {
        case "weekly": return 7 * 24 * 60
        case "daily": return 24 * 60
        case "hourly": return 60
        default: break
        }
        guard token.count >= 2, let unit = token.last, let value = Int(token.dropLast()),
              value > 0, value <= 10_000 else { return nil }
        switch unit {
        case "m": return value
        case "h": return value * 60
        case "d": return value * 24 * 60
        case "w": return value * 7 * 24 * 60
        default: return nil
        }
    }

    private static func antigravityScopeName(_ tokens: [String]) -> String {
        tokens.map { token in
            switch token.lowercased() {
            case "3p": return "3p"
            case "gpt": return "GPT"
            default: return token.prefix(1).uppercased() + token.dropFirst().lowercased()
            }
        }.joined(separator: " ")
    }
}

/// 侧栏底部一种工具的账号额度（`AgentHistoryModel.accountLimits`）。`windows` 最紧的在前（`tightestFirst`），
/// 过了重置时间的按用了 0 算（`didReset`）。
nonisolated struct AgentAccountLimits: Equatable, Sendable {
    var tool: AgentHistoryTool
    var limits: AgentRateLimits
    var windows: [AgentRateLimits.Window]
    var at: Date?

    /// 窄的地方只显示一个：最接近 100% 的那个时间窗（`windows` 已按最紧的在前排好）。
    var headline: AgentRateLimits.Window? { windows.first }

    /// 一行的读数比整份的「截至」旧过这么久，就在那一行单独写它的时间。
    static let staleReadingGap: TimeInterval = 5 * 60

    /// 这一行的读数是另一次读到的、比 `at` 旧不少（只有 Claude Code 的 /usage 里才有的 Fable 每周额度，可能是几小时前取的）：
    /// 它自己的时间。和整份差不多新、已重置、不知道时间的为 nil。
    func staleReadingTime(of window: AgentRateLimits.Window) -> Date? {
        guard !window.didReset, let at, let observed = window.observedAt,
              at.timeIntervalSince(observed) > Self.staleReadingGap else { return nil }
        return observed
    }

    /// 几种工具只能放一个时放哪个：正在看的会话那种工具有额度就放它的，否则放几种里用得最多的那个时间窗。
    static func headline(of rows: [AgentAccountLimits], preferring tool: AgentHistoryTool?)
        -> (row: AgentAccountLimits, window: AgentRateLimits.Window)? {
        if let row = rows.first(where: { $0.tool == tool }), let window = row.headline { return (row, window) }
        return rows.compactMap { row in row.headline.map { (row: row, window: $0) } }
            .max { $0.window.usedPercent < $1.window.usedPercent }
    }

    /// 悬停摘要放的：最紧的三个（Claude 的 5 小时、每周、只管 Fable 的每周；Antigravity 的 Gemini 5 小时、每周、第三方），
    /// 按时间窗从短到长排（5 小时在前），同样长的主池在前、细分模型在后。
    var compact: [AgentRateLimits.Window] {
        windows.prefix(3).enumerated().sorted { a, b in
            let left = a.element.windowMinutes ?? .max, right = b.element.windowMinutes ?? .max
            if left != right { return left < right }
            let leftScoped = a.element.isSecondaryScope, rightScoped = b.element.isSecondaryScope
            return leftScoped != rightScoped ? !leftScoped : a.offset < b.offset
        }.map(\.element)
    }
}

/// 数据源里记着转接装没装好：拼命令（`resumeCommand` / `newSessionCommand`，nonisolated）时才知道带不带 `--settings`。
nonisolated final class AgentStatusLineState: Sendable {
    private let settings = Mutex<String?>(nil)
    private let writable = Mutex(false)

    var settingsPath: String? { settings.withLock { $0 } }

    func installed(at path: String?) { settings.withLock { $0 = path } }

    /// 用户同意过往这台主机上放状态栏的东西（`RemoteInstallConsentCenter`）。没同意之前读额度的探针也不跑：它要写文件。
    var allowsWrites: Bool { writable.withLock { $0 } }

    func allowWrites() { writable.withLock { $0 = true } }

    // MARK: 读过的会话文件

    /// 读过的会话文件（`<工具>.sessions/`）：修改时间、大小都没变就不重读（会话多时每 10 秒一轮，经中继的远程 Mac 上省一串往返）。
    /// 修改时间只精确到秒：同一秒里又写了一次、大小恰好一样的看不出来，所以同一个修改时间要读到第二次（下一轮还是它，
    /// 说明那一秒之后没再写过）才算定了。
    private struct ReadSession {
        var modifiedAt: Date?
        var size: UInt64?
        var snapshot: AgentStatusLineSnapshot
        var settled: Bool
    }
    private let sessions = Mutex<[String: ReadSession]>([:])

    /// 这个文件上次读到的；没读过、变过、还没定下来为 nil（要重读）。
    func session(_ entry: RemoteEntry) -> AgentStatusLineSnapshot? {
        sessions.withLock { sessions in
            guard let read = sessions[entry.name], read.settled, entry.modifiedAt != nil,
                  read.modifiedAt == entry.modifiedAt, read.size == entry.size else { return nil }
            return read.snapshot
        }
    }

    func remember(_ snapshot: AgentStatusLineSnapshot, for entry: RemoteEntry) {
        sessions.withLock { sessions in
            let previous = sessions[entry.name]
            let settled = previous != nil && previous?.modifiedAt == entry.modifiedAt && previous?.size == entry.size
            sessions[entry.name] = ReadSession(modifiedAt: entry.modifiedAt, size: entry.size, snapshot: snapshot, settled: settled)
        }
    }

    /// 不在这一轮里的（清掉了、落到了 `sessionLimit` 之外）不留。
    func keepSessions(named names: Set<String>) {
        sessions.withLock { sessions in sessions = sessions.filter { names.contains($0.key) } }
    }
}
