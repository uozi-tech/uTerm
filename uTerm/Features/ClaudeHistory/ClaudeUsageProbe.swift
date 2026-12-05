import Foundation

/// 现读 Claude Code 的账号额度。
///
/// 额度有两个被动来源，都会旧：状态栏转接（`AgentStatusLineBridge`）只有每个会话上一次回应带的 5 小时 / 每周，没有只管
/// 某个模型的（Fable）；Claude Code 自己缓存的 `/usage`（`ClaudeUsageCache`）三个时间窗都有、时间也是真的，可它很少去取
/// （实测 16:14 取过之后，一直用到第二天 09:13 才再取）。合起来只能保证不往回掉，保证不了是现在的数（实测侧栏 5 小时
/// 写着 3%～5%，真实已经 27%）。
///
/// 所以缓存旧了就在主机上跑一次 `claude -p /usage`：`/usage` 有不进界面的版本，不调模型（不耗额度），向服务端取一次
/// 额度并把结果写回 `~/.claude.json` 的 `cachedUsageUtilization`——App 照旧从那里读（`ClaudeUsageCache`），不解析它
/// 打印出来的文字（那是给人看的，带语言和时区）。本机约 7 秒写好缓存、十几秒退出（后面在统计「什么在占用额度」）。
///
/// **不能勤读**：取额度的接口（`/api/oauth/usage`）限得很紧。实测一小时里第 4 次就回 429、要求约 56 分钟内别再问，
/// 这期间你自己在 Claude Code 里敲 `/usage` 也读不出来（它记着这次拒绝）。所以隔 `minimumIntervalMinutes` 才读一次
/// （数据源里是缓存旧过一小时才读），并在探测目录里留一个时间戳 `stamp`：Mac 和手机看着同一台主机时不各读各的。
/// 被拒的那一次 `claude` 照样正常退出、只是缓存没更新，调用方读了缓存才知道（见 `ClaudeHistorySource.runUsageProbe`）。
/// 5 小时与每周的额度平时靠各会话的状态栏就是新的（`AgentStatusLineBridge`），现读补的是只管某个模型的那一格（Fable）
/// 和不是 uTerm 起的会话用掉的那部分。
///
/// - `--no-session-persistence`：不留会话记录；`--strict-mcp-config`：不起你配的 MCP 服务；`--settings` 那份只有
///   `disableAllHooks`：不跑你的钩子和状态栏。别的设置（代理之类的环境变量）照你自己的。
/// - 只在实测过的版本上跑（`minimumVersion`）：更早的版本没核对过 `/usage` 在 `-p` 下会不会被当成一句话发给模型。
/// - 在 `~/.local/share/uterm/statusline/claude.probe/` 里跑（Claude Code 会按当前目录在 `~/.claude/projects/` 下建一个
///   空目录，跑完顺手删掉——只删空的）。不改你的 settings.json。
nonisolated enum ClaudeUsageProbe {
    static func directory(home: String) -> String {
        AgentStatusLineBridge.directory(home: home) + "/claude.probe"
    }

    /// 最多等几秒（机器忙的时候实测 18 秒）。
    static let timeoutSeconds = 60

    /// 同一台主机上两次现读至少隔这么多分钟（主机上的 `stamp` 把着，不管是哪台设备来读的）。
    static let minimumIntervalMinutes = 50

    /// 实测过「`-p /usage` 不调模型、会刷新缓存」的最早版本。
    static let minimumVersion = (major: 2, minor: 1, patch: 337)

    /// 结束状态（命令最后一行的状态码）。
    enum Outcome: Equatable, Sendable {
        /// 跑完了。缓存更没更新由调用方读了再判断（没用订阅登录的不会更新）。
        case ran
        /// 这台主机上找不到 `claude`，或者版本太旧：隔很久再试。
        case unavailable
        /// 起了但没跑完（超时、退出码不是 0），过一阵再试。
        case failed
        /// 这台主机上刚现读过（别的设备读的，或者上一次没读到）：没跑，过一阵再看。
        case tooSoon
    }

    static let noDirectoryStatus = 200
    static let noClaudeStatus = 201
    static let timedOutStatus = 203
    static let oldVersionStatus = 204
    static let tooSoonStatus = 205

    static func outcome(status: Int) -> Outcome {
        switch status {
        case 0: return .ran
        case noClaudeStatus, oldVersionStatus: return .unavailable
        case tooSoonStatus: return .tooSoon
        default: return .failed
        }
    }

    /// 传给 `--settings` 的那一份：不跑钩子、不跑状态栏。
    static let settings = Data(#"{"disableAllHooks":true}"#.utf8)

    /// `$2` 探测目录，`$3` 最多等几秒，`$4` 两次现读至少隔几分钟（0 = 不管）。回：开始、结束两行标记，结束标记带状态码
    /// （0 / `…Status` / claude 的退出码）。
    ///
    /// sshd 的 `exec` 不是登录 shell，`PATH` 里常常没有装 `claude` 的那个目录，所以另找几个常见的位置。
    /// 钥匙串里的登录要按 `USER` 找（实测没有它就当成没登录），辅助程序的环境里不一定有，缺了补上。
    static let runScript = #"""
        exec 2>/dev/null
        echo \#(ClaudeSearchCommand.beginMarker)
        cd "$(printf %b "$2")" || { echo "\#(ClaudeSearchCommand.endMarker) \#(noDirectoryStatus)"; exit 0; }
        t=$3
        m=$4
        c=$(command -v claude)
        for p in "$HOME/.local/bin/claude" "$HOME/.claude/local/claude" /opt/homebrew/bin/claude /usr/local/bin/claude; do
          [ -x "$c" ] && break
          c=$p
        done
        [ -x "$c" ] || { echo "\#(ClaudeSearchCommand.endMarker) \#(noClaudeStatus)"; exit 0; }
        v=$("$c" --version </dev/null | sed -n 's/^\([0-9][0-9]*\)\.\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2 \3/p' | head -n 1)
        set -- $v
        [ $# -eq 3 ] && [ $(($1 * 1000000 + $2 * 1000 + $3)) -ge \#(minimumVersion.major * 1_000_000 + minimumVersion.minor * 1000 + minimumVersion.patch) ] \
          || { echo "\#(ClaudeSearchCommand.endMarker) \#(oldVersionStatus)"; exit 0; }
        [ "$m" -gt 0 ] && [ -n "$(find . -maxdepth 1 -name stamp -mmin -"$m")" ] \
          && { echo "\#(ClaudeSearchCommand.endMarker) \#(tooSoonStatus)"; exit 0; }
        : > stamp
        [ -n "$USER" ] || { USER=$(id -un); export USER; }
        [ -n "$LOGNAME" ] || { LOGNAME=$USER; export LOGNAME; }
        "$c" -p /usage --no-session-persistence --strict-mcp-config --settings "$PWD/settings.json" </dev/null >/dev/null &
        k=$!
        i=0
        while [ $i -lt $t ] && kill -0 $k; do
          sleep 1
          i=$((i + 1))
        done
        if kill -0 $k; then
          kill $k; sleep 1; kill -KILL $k
          s=\#(timedOutStatus)
        else
          wait $k
          s=$?
        fi
        d=$HOME/.claude/projects/$(printf %s "$PWD" | sed 's/[^A-Za-z0-9]/-/g')
        rmdir "$d/memory" "$d"
        echo "\#(ClaudeSearchCommand.endMarker) $s"
        exit 0
        """#

    static func command(home: String, timeout: Int = timeoutSeconds,
                        minimumIntervalMinutes: Int = minimumIntervalMinutes) -> String {
        ClaudeSearchCommand.command(script: runScript,
                                    arguments: [directory(home: home), String(timeout), String(minimumIntervalMinutes)])
    }

    /// 装好 `settings.json`（内容没变不重写）。
    static func install(provider: any SFTPProviding, home: String) async throws {
        let directory = directory(home: home)
        try await AgentStatusLineBridge.createDirectories(directory, provider: provider)
        try await AgentStatusLineBridge.writeIfChanged(directory + "/settings.json", settings, provider: provider)
    }

    /// 装好并跑一次。跑不了命令（断线、主机不让 exec）抛出。
    static func run(provider: any SFTPProviding, home: String, timeout: Int = timeoutSeconds) async throws -> Outcome {
        try await install(provider: provider, home: home)
        let output = try await provider.exec(command(home: home, timeout: timeout))
        return outcome(status: try ClaudeSearchCommand.payload(of: output).status)
    }
}
