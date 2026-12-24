import Foundation

/// 命令行 `run --sudo` 的远端一半：把命令包成 sudo 调用、认出密码被拒、把输出里的提示与密码抹掉。
///
/// 有密码时跑 `sudo -S -k -p '<一次性标记>' -- /bin/sh -c '<命令>'`，密码只作为 exec 通道标准输入的一行送出
/// （`SSHCommandExecutor.runStreaming(_:stdin:onOutput:)`），写完就发 EOF：
/// - 密码不进 argv：远端 `ps` 看得见命令行。
/// - `-k`：不沿用远端缓存的 sudo 凭据，每次都按这一次送的密码判，判错就是判错。
/// - `-p` 换成每次随机的标记：sudo 每问一次密码就把它印一次（印在 stderr，`2>&1` 合进输出）。印了第二次说明
///   第一次送的密码没通过，看门狗立刻终止进程组，不陪着 sudo 重试。传统 sudo 与 sudo-rs 都认 `-S -k -p -n`。
/// - 内层先 `exec </dev/null`：主机给了免密（NOPASSWD）或登录用户就是 root 时 sudo 不读那一行，它会留在标准输入里，
///   不能让被跑的命令读到。
/// - 内层接着打印另一个一次性哨兵（`started`，命令行里断成两半，见 `announce`）：sudo 放行才走得到这里。哨兵之后输出里再出现的标记、sudo 的原话
///   都是命令自己的输出，不再算提示。提示标记写在 sudo 的命令行里，命令一跑 `ps` / `pgrep -af` 就会把它列出来，
///   不分先后会被当成「sudo 又要密码了」（2026-12-04 在 awm 上把认证通过、已经跑完的命令报成了密码被拒）。
///
/// 没有可用的密码时跑 `sudo -n`：免密的主机照常跑，要密码的立刻失败（`requiresPassword` 认出来）。
nonisolated enum ControlSudo {

    /// 这台主机这次怎么提权。
    enum Mode: Sendable, Equatable {
        /// 用这个密码回答 sudo 的提示。
        case password(String)
        /// 不送密码（`sudo -n`）：只有免密 sudo 或 root 能过。
        case passwordless
        /// Provider 自己提权（`exec-v1` 的 `start.sudo = true`）：由控制面配置的凭据在服务端跑 sudo，客户端不经手密码。
        case providerManaged
    }

    /// 一次执行要发出去的东西。
    struct Plan: Sendable {
        /// 发给远端的整条命令（还会再被 `SupervisedExec` 包一层报 pid 与退出码）。
        let command: String
        /// 写进标准输入的字节；`passwordless` 为 nil。
        let stdin: Data?
        /// 这次的提示标记；`passwordless` 为 nil。
        let marker: String?
        /// 内层 shell 第一行打印的哨兵：看到它说明 sudo 已经放行、命令开始跑了。
        let started: String
        let mode: Mode
    }

    /// 一次性标记：每次执行换一个，别的输出撞不上。提示标记与开始哨兵前缀不同，谁也不是谁的子串。
    static func makeMarker(prefix: String = "__UTERM_SUDO_") -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        return prefix + bytes.map { String(format: "%02x", $0) }.joined() + "__"
    }

    static func makeStartedMarker() -> String {
        makeMarker(prefix: "__UTERM_SUDO_RUN_")
    }

    static func plan(
        _ command: String,
        mode: Mode,
        marker: String = makeMarker(),
        started: String = makeStartedMarker()
    ) -> Plan {
        let inner = ControlHandler.shellJoin(["/bin/sh", "-c", "exec </dev/null\n" + announce(started) + command])
        switch mode {
        case .password(let password):
            return Plan(
                command: "sudo -S -k -p \(ControlHandler.shellJoin([marker])) -- \(inner)",
                stdin: Data((password + "\n").utf8),
                marker: marker,
                started: started,
                mode: mode
            )
        case .passwordless, .providerManaged:
            return Plan(command: "sudo -n -- \(inner)", stdin: nil, marker: nil, started: started, mode: mode)
        }
    }

    /// 内层 shell 打印开始哨兵的那一行。命令行里把哨兵从中间用 `''` 断开，shell 执行 `echo` 时才拼成完整的一串：
    /// sudo 回「not allowed to execute '<命令行>'」、命令自己跑 `ps` / `pgrep -af` 时，命令行里那段都拼不出哨兵，
    /// 不会被当成「命令已开始」，scrub 也只会删掉真正印出来的那一行。哨兵只含字母数字与下划线，`echo` 原样印出。
    static func announce(_ started: String) -> String {
        let middle = started.index(started.startIndex, offsetBy: started.count / 2)
        return "echo \(started[..<middle])''\(started[middle...])\n"
    }

    /// 密码里有换行时 sudo 只读到第一段，自动输入一定不对。
    static func isUsablePassword(_ password: String) -> Bool {
        !password.isEmpty && !password.contains(where: { $0 == "\n" || $0 == "\r" })
    }

    /// 密码被拒：命令还没开始（`commandStarted` 来自 `PromptWatch`）时 sudo 问了第二次（`promptsSeen` 数的是完整的
    /// 输出流，不受裁剪影响）；或者退出码 1、输出里是 sudo 自己认证失败的原话（不认 `-p` 的 sudo、或只给一次机会的配置）。
    /// 命令开始了就说明 sudo 放行过，之后的一切都是命令自己的。
    static func passwordRejected(promptsSeen: Int, commandStarted: Bool, output: String, exitCode: Int?) -> Bool {
        if commandStarted { return false }
        if promptsSeen >= 2 { return true }
        guard exitCode == 1 else { return false }
        return rejectionPhrases.contains { output.contains($0) }
    }

    /// `sudo -n` 因为要密码而失败。传统 sudo 说 `a password is required`，sudo-rs 说 `interactive authentication is required`。
    static func requiresPassword(commandStarted: Bool, output: String, exitCode: Int?) -> Bool {
        guard !commandStarted, exitCode == 1 else { return false }
        return output.contains("a password is required") || output.contains("interactive authentication is required")
    }

    /// 交回去之前抹掉：开始哨兵那一行、提示标记（连同 sudo 可能在它后面补的一个换行），以及万一被命令回显出来的密码原文。
    /// sudo-rs 不原样印 `-p` 的提示，而是包成 `[sudo: <标记>] Password: ` 再换行（0.2.13 在 awm 上实测），外壳要整段去掉；
    /// 传统 sudo 只印标记、不换行，命令输出紧跟在同一行，所以不能按整行删。
    static func scrub(_ output: String, plan: Plan) -> String {
        var text = output
        text = text.replacingOccurrences(
            of: NSRegularExpression.escapedPattern(for: plan.started) + "\\r?\\n?", with: "", options: .regularExpression)
        if let marker = plan.marker {
            let wrapped = "\\[sudo: " + NSRegularExpression.escapedPattern(for: marker) + "\\] Password: ?\\n?"
            text = text.replacingOccurrences(of: wrapped, with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: marker + "\n", with: "")
            text = text.replacingOccurrences(of: marker, with: "")
        }
        if case .password(let password) = plan.mode, !password.isEmpty {
            text = text.replacingOccurrences(of: password, with: redaction)
        }
        return text
    }

    static let redaction = "******"

    /// 只收 sudo 自己才会说的话：被跑的命令自己报个「Authentication failed」不能算成 sudo 密码错。
    private static let rejectionPhrases = [
        "incorrect password attempt",
        "Sorry, try again.",
        "sudo: Authentication failed",
        "sudo: no password was provided",
    ]

    /// 边收边看：数 sudo 印了几次提示，并认出开始哨兵。哨兵之后不再数——那是命令自己的输出（比如 `ps` 列出了 sudo 的命令行）。
    /// 标记与哨兵都可能被切在两块输出之间，所以留着上一块的尾巴一起找；只认至少含一个新字节的匹配，尾巴里的不重复算。
    final class PromptWatch: @unchecked Sendable {
        private let marker: [UInt8]
        private let started: [UInt8]
        private let lock = NSLock()
        private var carry: [UInt8] = []
        private var seen = 0
        private var running = false

        init(marker: String?, started: String) {
            precondition(started.count >= 2, "开始哨兵不能为空")
            self.marker = Array((marker ?? "").utf8)
            self.started = Array(started.utf8)
        }

        convenience init(plan: Plan) {
            self.init(marker: plan.marker, started: plan.started)
        }

        /// 命令开始前 sudo 印了几次提示（= 问了几次密码）。
        var promptsSeen: Int {
            lock.withLock { seen }
        }

        /// sudo 已经放行、内层 shell 开始跑了。
        var commandStarted: Bool {
            lock.withLock { running }
        }

        /// 输出流上的一块。返回 true = 命令还没开始，sudo 已经第二次要密码了。
        func observe(_ data: Data) -> Bool {
            lock.withLock {
                guard !running else { return false }
                let window = carry + Array(data)
                let fresh = carry.count
                let startedAt = Self.firstMatch(of: started, in: window, endingAfter: fresh)
                if !marker.isEmpty {
                    seen += Self.matches(of: marker, in: window, endingAfter: fresh, before: startedAt ?? window.count)
                }
                if startedAt != nil {
                    running = true
                    carry = []
                    return false
                }
                carry = Array(window.suffix(max(marker.count, started.count) - 1))
                return seen >= 2
            }
        }

        /// 不重叠的匹配个数：起点在 `before` 之前、终点越过 `endingAfter`（含新字节）。
        private static func matches(of needle: [UInt8], in haystack: [UInt8], endingAfter fresh: Int, before limit: Int) -> Int {
            var count = 0
            var index = 0
            while index < limit, index + needle.count <= haystack.count {
                if haystack[index..<index + needle.count].elementsEqual(needle) {
                    if index + needle.count > fresh { count += 1 }
                    index += needle.count
                } else {
                    index += 1
                }
            }
            return count
        }

        private static func firstMatch(of needle: [UInt8], in haystack: [UInt8], endingAfter fresh: Int) -> Int? {
            guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
            for index in 0...(haystack.count - needle.count)
            where index + needle.count > fresh && haystack[index..<index + needle.count].elementsEqual(needle) {
                return index
            }
            return nil
        }
    }
}
