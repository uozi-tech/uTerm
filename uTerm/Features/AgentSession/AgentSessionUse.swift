import Foundation

/// 接着一份记录写之前：它是不是正被别的编码工具进程写着。
nonisolated enum AgentSessionUse: Equatable, Sendable {
    case free
    /// 确定：进程正打开着这份记录写，或者命令行里就带着这个会话 ID。
    case open(Place)
    /// 只是可能：同一种工具在同一个目录里跑着，看不出它用的是哪个会话，而这份记录在它起来之后还写过。
    case suspected(Place)

    /// 经一台 Mac 续接时的约定：它回绝时用 `suspectedCode`，设备问过用户再发一次，带上 `ignoresSuspicion`（不转给 `agentd`）。
    static let suspectedCode = "suspected", ignoresSuspicion = "ignoreSuspectedUse"

    /// 在哪里跑着，给人看的。
    struct Place: Equatable, Sendable {
        var app: String?
        var tty: String?
        var pid: Int?

        var text: String {
            [app, tty.map { String(localized: "终端 \($0)", comment: "编码工具在哪里运行；参数是终端设备名，比如 ttys003") },
             pid.map { String(localized: "进程 \(String($0))", comment: "编码工具在哪里运行；参数是进程号") }]
                .compactMap { $0 }.joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
        }
    }

    /// 要查的那份记录。`directory` 不知道就只认确定的。
    struct Target: Equatable, Sendable {
        var tool: AgentHistoryTool
        var sessionID: String
        var directory: String?
    }
}

/// 查的办法：一条命令看完这台机器上当前用户的编码工具进程，本机、SSH 主机（Linux、macOS）是同一条，只读、不结束任何进程。
///
/// - 不把别的进程的命令行带出来：输出的只有进程号、工具、终端、跑了多久、在哪个 App 里、工作目录，和它正打开着写的会话文件的名字。
/// - Codex 的会话文件从开始写就一直开着，据此能认准；看不出开着哪一份的才按目录和时间猜。
/// - `agentd` 起的不算：同一个会话有没有别人在用，由它自己和 `AgentSessionWriters` 管。
nonisolated enum AgentSessionUseProbe {
    /// 只认 UUID，拼进命令是安全的。整条里没有单引号和 `!`，任何登录 shell 都能跑（同 `AgentdHostPackage`）。
    static func command(sessionID: String) -> String? {
        guard AgentSessionPlace.isSessionID(sessionID) else { return nil }
        return "sh -c '" + script.replacingOccurrences(of: "@ID@", with: sessionID.lowercased()) + "'"
    }

    /// `P|进程号|工具|终端|跑了多久|命令行带着这个 ID|带着别的 ID|接着旧会话|换了目录|App`、`C|进程号|工作目录`、`F|进程号|打开着写的会话文件名`、
    /// `N|此刻`、`M|这份记录最后写的时间`。
    private static let script: String = [
        #"PATH="$PATH:/usr/bin:/bin:/usr/sbin:/sbin"; export PATH; id=@ID@"#,
        #"r=$(ps -axww -o pid=,ppid=,uid=,tty=,etime=,command= 2>/dev/null | awk -v me="$(id -u)" -v id="$id" "\#(processes)")"#,
        #"[ -n "$r" ] || exit 0"#,
        #"printf "%s\n" "$r"; echo "N|$(date +%s)""#,
        #"p=$(printf "%s\n" "$r" | cut -d "|" -f 2)"#,
        // Linux 看 /proc，别处用 lsof（macOS 自带）。
        #"if [ -d /proc/self/fd ]; then for x in $p; do echo "C|$x|$(readlink /proc/$x/cwd 2>/dev/null)"; ls -l /proc/$x/fd 2>/dev/null | awk -v p="$x" "\#(linuxFiles)"; done"#,
        #"else lsof -nPw -a -p "$(echo $p | tr " " ,)" -Fpfan 2>/dev/null | awk "\#(macFiles)"; fi"#,
        #"s="-c %Y"; stat $s / >/dev/null 2>&1 || s="-f %m""#,
        #"find "$HOME/.codex/sessions" "$HOME/.gemini/antigravity-cli/conversations" -name "*$id*" -exec stat $s {} + 2>/dev/null | sed "s/^/M|/""#,
        #"exit 0"#,
    ].joined(separator: "; ")

    /// 在双引号里：`$`、`"` 要转义。不用 `{n}`，老的 mawk 不认。
    private static let processes = [
        #"function kind(s) { "#,
        #"if (match(s, /^([^ ]*\/)?(codex|agy|claude)( |\$)/) || match(s, /^\/[^|]*\.app\/Contents\/[^ ]*\/(codex|agy|claude)( |\$)/)) { s = substr(s, 1, RLENGTH); sub(/ \$/, \"\", s); sub(/.*\//, \"\", s); return s } "#,
        // npm 装的：node 起一个同名的子进程，子进程在的话只看子进程。
        #"if (match(s, /^([^ ]*\/)?(node|bun) [^ ]*\/(codex|claude)(\.js)?( |\$)/)) { s = substr(s, 1, RLENGTH); return s ~ /codex/ ? \"codex+\" : \"claude+\" } "#,
        #"return \"\" } "#,
        #"function app(s,  i, h) { i = index(s, \".app/Contents/\"); if (i < 2) return \"\"; h = substr(s, 1, i - 1); if (h ~ / \//) return \"\"; return sub(/^\/.*\//, \"\", h) ? h : \"\" } "#,
        #"{ q = \$1; pp[q] = \$2; u[q] = \$3; t[q] = \$4; e[q] = \$5; \$1 = \$2 = \$3 = \$4 = \$5 = \"\"; sub(/^ +/, \"\"); c[q] = \$0; k[q] = u[q] == me ? kind(\$0) : \"\" } "#,
        #"END { for (q in k) if (k[q] == \"codex\" || k[q] == \"claude\") inner[pp[q]] = 1; "#,
        #"for (q in k) { if (k[q] == \"\") continue; if (k[q] ~ /\+\$/) { if (q in inner) continue; sub(/\+\$/, \"\", k[q]) } "#,
        #"host = app(c[q]); mine = 0; a = q; for (n = 0; n < 60; n++) { a = pp[a]; if (a == \"\" || a <= 1) break; if (c[a] ~ /^([^ ]*\/)?uterm-agentd/ || c[a] ~ /\/uterm-agentd( |\$)/) mine = 1; if (host == \"\") host = app(c[a]) } "#,
        #"if (mine) continue; s = tolower(c[q]) \" \"; same = index(s, id) && (s ~ / fork /) == 0; other = 0; "#,
        #"if (index(s, id) == 0 && s ~ /[ =][0-9a-f]+-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+ /) other = 1; "#,
        #"again = k[q] == \"agy\" ? s ~ / (--continue|-c|--conversation) / : s ~ / resume /; moved = s ~ / (-c|--cd)[ =]/ && c[q] ~ / (-C|--cd)[ =]/; "#,
        #"print \"P|\" q \"|\" k[q] \"|\" t[q] \"|\" e[q] \"|\" (same ? 1 : 0) \"|\" other \"|\" (again ? 1 : 0) \"|\" (moved ? 1 : 0) \"|\" host } }"#,
    ].joined()

    private static let fileName = #"/(rollout-|conversations\/)[^\/]*\$/"#
    private static let linuxFiles = #"\$1 ~ /^l.w/ && match(\$0, \#(fileName)) { print \"F|\" p \"|\" substr(\$0, RSTART) }"#
    private static let macFiles = #"/^p/ { p = substr(\$0, 2) } /^f/ { f = substr(\$0, 2); a = \"\" } /^a/ { a = \$0 } /^n/ { if (f == \"cwd\") print \"C|\" p \"|\" substr(\$0, 2); else if (a ~ /[wu]/ && match(\$0, \#(fileName))) print \"F|\" p \"|\" substr(\$0, RSTART) }"#

    // MARK: 看结果

    private struct Process {
        var tool: AgentHistoryTool
        var tty: String?
        var elapsed: TimeInterval
        var hasID: Bool, hasOtherID: Bool, resumes: Bool, moved: Bool
        var app: String?
        var directory: String?
        var sessions: Set<String> = []
    }

    /// 命令的输出 → 这份记录有没有人在用。读不懂的行跳过（登录 shell 会打印欢迎语）；什么都没有就是没人用。
    static func use(of target: AgentSessionUse.Target, in output: String) -> AgentSessionUse {
        let (processes, now, writtenAt) = parse(output)
        let id = target.sessionID.lowercased()
        var suspect: AgentSessionUse.Place?
        for (pid, process) in processes.sorted(by: { $0.key < $1.key }) where process.tool == target.tool {
            let place = AgentSessionUse.Place(app: process.app, tty: process.tty, pid: pid)
            // 起来之后换过会话的，命令行里还是原来那个：以它此刻开着的为准。
            if process.sessions.contains(id) || process.sessions.isEmpty && process.hasID {
                // 没有终端的 agy 可能只是留在后台。
                if process.tool != .antigravity || process.tty != nil { return .open(place) }
                suspect = suspect ?? place
                continue
            }
            guard suspect == nil, process.sessions.isEmpty, !process.hasOtherID, process.tty != nil,
                  process.moved || isSame(process.directory, target.directory) else { continue }
            let hasWritten = if let now, let writtenAt { writtenAt >= now - process.elapsed - 2 } else { false }
            if process.resumes || hasWritten { suspect = place }
        }
        return suspect.map(AgentSessionUse.suspected) ?? .free
    }

    private static func parse(_ output: String) -> ([Int: Process], now: TimeInterval?, writtenAt: TimeInterval?) {
        var processes: [Int: Process] = [:], now: TimeInterval?, writtenAt: TimeInterval?
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "|", maxSplits: line.hasPrefix("P|") ? 9 : line.hasPrefix("C|") || line.hasPrefix("F|") ? 2 : 1,
                                   omittingEmptySubsequences: false).map(String.init)
            switch (parts[0], parts.count) {
            case ("P", 10):
                guard let pid = Int(parts[1]), let tool = tools[parts[2]] else { continue }
                processes[pid] = Process(tool: tool, tty: parts[3].hasPrefix("?") || parts[3] == "-" ? nil : parts[3], elapsed: seconds(parts[4]),
                                         hasID: parts[5] == "1", hasOtherID: parts[6] == "1", resumes: parts[7] == "1", moved: parts[8] == "1",
                                         app: parts[9].isEmpty ? nil : parts[9])
            case ("C", 3): Int(parts[1]).map { processes[$0]?.directory = unescaped(parts[2]) }
            case ("F", 3):
                guard let pid = Int(parts[1]), let id = parts[2].firstMatch(of: /[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}/) else { continue }
                processes[pid]?.sessions.insert(id.output.0.lowercased())
            case ("N", 2): now = TimeInterval(parts[1])
            case ("M", 2): writtenAt = [writtenAt, TimeInterval(parts[1])].compactMap { $0 }.max()
            default: continue
            }
        }
        return (processes, now, writtenAt)
    }

    private static let tools: [String: AgentHistoryTool] = ["codex": .codex, "claude": .claude, "agy": .antigravity]

    /// `ps` 的 `[[天-]时:]分:秒`。
    private static func seconds(_ etime: String) -> TimeInterval {
        let days = etime.split(separator: "-")
        let clock = (days.last ?? "").split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
        return clock + (days.count == 2 ? (Double(days[0]) ?? 0) * 86_400 : 0)
    }

    /// macOS 的 `/tmp`、`/var` 是链接，进程报的是 `/private` 下的真路径。
    private static func isSame(_ a: String?, _ b: String?) -> Bool {
        func plain(_ path: String?) -> String? {
            guard let path = path.flatMap(ClaudeProjectPath.normalized) else { return nil }
            return path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
        }
        guard let a = plain(a) else { return false }
        return a == plain(b)
    }

    /// `lsof` 在没有设语言的环境里把中文目录写成 `\xe4\xb8…`。
    private static func unescaped(_ path: String) -> String {
        guard path.contains("\\x") else { return path }
        var bytes: [UInt8] = [], rest = Substring(path)
        while let first = rest.first {
            if rest.hasPrefix("\\x"), let byte = UInt8(rest.dropFirst(2).prefix(2), radix: 16) {
                bytes.append(byte)
                rest = rest.dropFirst(4)
            } else {
                bytes += Array(String(first).utf8)
                rest = rest.dropFirst()
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
