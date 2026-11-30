import Foundation

/// 现读 Antigravity 的账号额度。
///
/// 额度只在 `agy` 交给状态栏命令的 JSON 里有（`quota`），`agy` 不把它存到磁盘，也没有查额度的子命令。状态栏转接
/// （`AgentStatusLineBridge`）只记得住 uTerm 自己起的 `agy`：在桌面版、别的终端里用掉的额度它看不到，侧栏就一直停在上次
/// 那个数（实测停在两天前的「每周 10%」，实际已经 52%）。所以隔一会儿在主机上静默起一次 `agy`：只带一个把状态栏 JSON
/// 存下来的 `--settings`，不发提示词（不耗额度），拿到第一份带 `quota` 的就结束（本机约 2 秒）。
///
/// `agy` 是全屏界面，没有终端起不来（`bubbletea: could not open TTY`），所以经 `script`（Linux 是 util-linux 的
/// `script -qfec`，macOS / BSD 是 `script -q /dev/null`）或 `python3` 的 `pty` 给它一个伪终端。结束时连同它派生的进程整组
/// 发 SIGHUP、再 SIGKILL（`launch.sh` 记下的进程号就是那个会话的进程组）。
///
/// 主机上的文件在 `~/.local/share/uterm/statusline/antigravity.probe/`：`capture.sh`（状态栏命令：带 `quota` 的才存）、
/// `launch.sh`（伪终端里跑的：记进程号、回主目录、起 `agy`，它自己的日志写到 /dev/null，不往 agy 的日志目录里一次添一份）、`settings.json`；结果是同目录的 `out.json`（App 读它，
/// 文件的修改时间就是读数的时间）。不改你的 settings.json。
nonisolated enum AntigravityQuotaProbe {
    static func directory(home: String) -> String {
        AgentStatusLineBridge.directory(home: home) + "/antigravity.probe"
    }

    static func resultPath(home: String) -> String { directory(home: home) + "/out.json" }

    /// 等 `agy` 报出额度最多几秒（第一次起、要先登录的慢一些）。
    static let timeoutSeconds = 20

    /// 结束状态（命令最后一行的状态码）。
    enum Outcome: Equatable, Sendable {
        /// 读到了，`out.json` 是新的。
        case read
        /// 这台主机上找不到 `agy`，或者给不了伪终端（`script` / `python3` 都没有）：之后不再试。
        case unavailable
        /// 起了但没等到额度（没登录、网络不通、超时），过一阵再试。
        case noQuota
    }

    static let noDirectoryStatus = 200
    static let noAgyStatus = 201
    static let noTerminalStatus = 202
    static let noQuotaStatus = 203

    static func outcome(status: Int) -> Outcome {
        switch status {
        case 0: return .read
        case noAgyStatus, noTerminalStatus: return .unavailable
        default: return .noQuota
        }
    }

    /// 状态栏命令：收到的 JSON 里有 `quota` 才存（刚起来的头几次还没有），临时文件 + 改名，App 读到的不会是写了一半的。
    static let captureScript = """
    #!/bin/sh
    # uTerm 现读 Antigravity 账号额度用（见 launch.sh）：只存带额度的那份状态栏数据。
    input=$(cat)
    case $input in *'"quota"'*) ;; *) exit 0;; esac
    dir=$(dirname "$0")
    printf '%s\\n' "$input" > "$dir/out.json.$$" 2>/dev/null && mv -f "$dir/out.json.$$" "$dir/out.json" 2>/dev/null

    """

    /// 在伪终端里跑：记下进程号（会话的进程组，结束时整组收掉），回主目录起 `agy`。
    static let launchScript = """
    #!/bin/sh
    # uTerm 现读 Antigravity 账号额度用：静默起一次 agy（不发提示词），状态栏报出额度后 uTerm 就结束它。
    echo $$ > pid
    a=$(command -v agy) || a=$HOME/.local/bin/agy
    s=$PWD/settings.json
    cd "$HOME" 2>/dev/null
    exec "$a" --settings "$s" --log-file /dev/null

    """

    static func settingsJSON(home: String) -> Data {
        let line: [String: Any] = ["type": "command", "stack_with_default": true,
                                   "command": "sh \(AgentStatusLineBridge.quoted(directory(home: home) + "/capture.sh"))"]
        return (try? JSONSerialization.data(withJSONObject: ["statusLine": line], options: [.sortedKeys])) ?? Data()
    }

    /// `$2` 探测目录，`$3` 最多等几秒。回：开始、结束两行标记，结束标记带状态码（0 / `no…Status`）。
    ///
    /// sshd 的 `exec` 不是登录 shell，`PATH` 里常常没有 `~/.local/bin`（`agy` 装在那儿），所以另找一遍。
    static let runScript = #"""
        exec 2>/dev/null
        echo \#(ClaudeSearchCommand.beginMarker)
        cd "$(printf %b "$2")" || { echo "\#(ClaudeSearchCommand.endMarker) \#(noDirectoryStatus)"; exit 0; }
        t=$3
        a=$(command -v agy) || a=$HOME/.local/bin/agy
        [ -x "$a" ] || { echo "\#(ClaudeSearchCommand.endMarker) \#(noAgyStatus)"; exit 0; }
        rm -f out.json pid
        TERM=xterm-256color; export TERM
        os=$(uname -s)
        if [ "$os" = Linux ] && script -qfec true /dev/null </dev/null >/dev/null; then
          script -qfec "exec sh launch.sh" /dev/null </dev/null >/dev/null &
        elif [ "$os" != Linux ] && command -v script >/dev/null; then
          script -q /dev/null sh launch.sh </dev/null >/dev/null &
        elif command -v python3 >/dev/null; then
          python3 -c 'import pty; pty.spawn(["sh", "launch.sh"])' </dev/null >/dev/null &
        else
          echo "\#(ClaudeSearchCommand.endMarker) \#(noTerminalStatus)"; exit 0
        fi
        k=$!
        i=0
        while [ $i -lt $t ]; do
          [ -s out.json ] && break
          kill -0 $k || break
          sleep 1
          i=$((i + 1))
        done
        g=$(cat pid)
        case $g in ''|*[!0-9]*) ;; *) kill -HUP -$g; sleep 1; kill -KILL -$g;; esac
        kill $k
        rm -f pid
        if [ -s out.json ]; then echo "\#(ClaudeSearchCommand.endMarker) 0"; else echo "\#(ClaudeSearchCommand.endMarker) \#(noQuotaStatus)"; fi
        exit 0
        """#

    static func command(home: String, timeout: Int = timeoutSeconds) -> String {
        ClaudeSearchCommand.command(script: runScript, arguments: [directory(home: home), String(timeout)])
    }

    /// 装好三个文件（内容没变不重写）。
    static func install(provider: any SFTPProviding, home: String) async throws {
        let directory = directory(home: home)
        try await AgentStatusLineBridge.createDirectories(directory, provider: provider)
        try await AgentStatusLineBridge.writeIfChanged(directory + "/capture.sh", Data(captureScript.utf8), provider: provider)
        try await AgentStatusLineBridge.writeIfChanged(directory + "/launch.sh", Data(launchScript.utf8), provider: provider)
        try await AgentStatusLineBridge.writeIfChanged(directory + "/settings.json", settingsJSON(home: home), provider: provider)
    }

    /// 装好并跑一次。跑不了命令（断线、主机不让 exec）抛出。
    static func run(provider: any SFTPProviding, home: String) async throws -> Outcome {
        try await install(provider: provider, home: home)
        let output = try await provider.exec(command(home: home))
        return outcome(status: try ClaudeSearchCommand.payload(of: output).status)
    }

    /// 最近一次现读到的额度（读数的时间是文件的修改时间）；没有为 nil。
    static func read(provider: any SFTPProviding, home: String) async -> (limits: AgentRateLimits, at: Date?)? {
        let path = resultPath(home: home)
        guard let stat = try? await provider.stat(path),
              let data = try? await provider.download(remotePath: path, maximumBytes: 1 << 20),
              let limits = AgentStatusLineSnapshot.parse(data, at: stat.mtime)?.rateLimits else { return nil }
        return (limits, stat.mtime)
    }
}
