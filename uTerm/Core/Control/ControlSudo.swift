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
///
/// 没有可用的密码时跑 `sudo -n`：免密的主机照常跑，要密码的立刻失败（`requiresPassword` 认出来）。
nonisolated enum ControlSudo {

    /// 这台主机这次怎么提权。
    enum Mode: Sendable, Equatable {
        /// 用这个密码回答 sudo 的提示。
        case password(String)
        /// 不送密码（`sudo -n`）：只有免密 sudo 或 root 能过。
        case passwordless
    }

    /// 一次执行要发出去的东西。
    struct Plan: Sendable {
        /// 发给远端的整条命令（还会再被 `SupervisedExec` 包一层报 pid 与退出码）。
        let command: String
        /// 写进标准输入的字节；`passwordless` 为 nil。
        let stdin: Data?
        /// 这次的提示标记；`passwordless` 为 nil。
        let marker: String?
        let mode: Mode
    }

    /// sudo 的提示标记：每次执行换一个，别的输出撞不上。
    static func makeMarker() -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        return "__UTERM_SUDO_" + bytes.map { String(format: "%02x", $0) }.joined() + "__"
    }

    static func plan(_ command: String, mode: Mode, marker: String = makeMarker()) -> Plan {
        let inner = ControlHandler.shellJoin(["/bin/sh", "-c", "exec </dev/null\n" + command])
        switch mode {
        case .password(let password):
            return Plan(
                command: "sudo -S -k -p \(ControlHandler.shellJoin([marker])) -- \(inner)",
                stdin: Data((password + "\n").utf8),
                marker: marker,
                mode: mode
            )
        case .passwordless:
            return Plan(command: "sudo -n -- \(inner)", stdin: nil, marker: nil, mode: mode)
        }
    }

    /// 密码里有换行时 sudo 只读到第一段，自动输入一定不对。
    static func isUsablePassword(_ password: String) -> Bool {
        !password.isEmpty && !password.contains(where: { $0 == "\n" || $0 == "\r" })
    }

    /// 密码被拒：sudo 问了第二次（`promptsSeen` 来自 `PromptWatch`，数的是完整的输出流，不受裁剪影响）；
    /// 或者退出码 1、输出里是 sudo 自己认证失败的原话（不认 `-p` 的 sudo、或只给一次机会的配置）。
    static func passwordRejected(promptsSeen: Int, output: String, exitCode: Int?) -> Bool {
        if promptsSeen >= 2 { return true }
        guard exitCode == 1 else { return false }
        return rejectionPhrases.contains { output.contains($0) }
    }

    /// `sudo -n` 因为要密码而失败。传统 sudo 说 `a password is required`，sudo-rs 说 `interactive authentication is required`。
    static func requiresPassword(output: String, exitCode: Int?) -> Bool {
        guard exitCode == 1 else { return false }
        return output.contains("a password is required") || output.contains("interactive authentication is required")
    }

    /// 交回去之前抹掉：提示标记（连同 sudo 可能在它后面补的一个换行），以及万一被命令回显出来的密码原文。
    /// sudo-rs 不原样印 `-p` 的提示，而是包成 `[sudo: <标记>] Password: ` 再换行（0.2.13 在 awm 上实测），外壳要整段去掉；
    /// 传统 sudo 只印标记、不换行，命令输出紧跟在同一行，所以不能按整行删。
    static func scrub(_ output: String, plan: Plan) -> String {
        var text = output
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

    /// 边收边数标记，数到第二次就让看门狗停。标记可能被切在两块输出之间，所以留着上一块的尾巴一起找。
    final class PromptWatch: @unchecked Sendable {
        private let marker: [UInt8]
        private let lock = NSLock()
        private var carry: [UInt8] = []
        private var seen = 0

        init(marker: String) {
            self.marker = Array(marker.utf8)
        }

        /// 到目前为止 sudo 印了几次提示（= 问了几次密码）。
        var promptsSeen: Int {
            lock.withLock { seen }
        }

        /// 输出流上的一块。返回 true = sudo 已经第二次要密码了。
        func observe(_ data: Data) -> Bool {
            lock.withLock {
                guard !marker.isEmpty else { return false }
                let window = carry + Array(data)
                seen += Self.occurrences(of: marker, in: window)
                carry = Array(window.suffix(marker.count - 1))
                return seen >= 2
            }
        }

        private static func occurrences(of needle: [UInt8], in haystack: [UInt8]) -> Int {
            guard haystack.count >= needle.count else { return 0 }
            var count = 0
            var index = 0
            while index <= haystack.count - needle.count {
                if haystack[index..<index + needle.count].elementsEqual(needle) {
                    count += 1
                    index += needle.count
                } else {
                    index += 1
                }
            }
            return count
        }
    }
}
