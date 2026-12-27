import Darwin
import Foundation
import os

/// 这台 Mac 上常驻的 `agentd`：拉起、接上、看状态、停下。
///
/// 任何时候只有一个：起之前先看它是不是正在起、正在退（`DetachedJob.pid`、`agentd.sock.lock`），它自己也凭那把锁拒绝第二个。
nonisolated final class AgentdLauncher: @unchecked Sendable {
    struct Status {
        var pid: pid_t
        /// 作为后台项目单独起的。旧版起的、登记不成退回来的不是：强制退出 uTerm 会连它一起结束。
        var isDetached: Bool
        var startedAt: Date
    }

    typealias Reply = @Sendable (FileHandle?, String?) -> Void

    /// 用户的 shell 启动文件可能很慢。
    static let waitSeconds: TimeInterval = 20
    static let socketName = "agentd.sock"

    private let executable: String
    private let directory: String
    private let job: DetachedJob
    private let shell: String
    private let environment: [String]
    private let log: Logger
    /// 连上 `directory` 里的 socket；没人在听就是 nil。
    private let connect: @Sendable () -> FileHandle?
    private let queue = DispatchQueue(label: "agentd.launcher")

    init(executable: String, directory: String, job: DetachedJob, shell: String, environment: [String], log: Logger,
         connect: @escaping @Sendable () -> FileHandle?) {
        self.executable = executable
        self.directory = directory
        self.job = job
        self.shell = shell
        self.environment = environment
        self.log = log
        self.connect = connect
    }

    // MARK: 接上

    /// 接上正在跑的，没有就拉起来。没有连接、也没有在跑的活 10 分钟后它自己退出，下次拉起的就是当时包里的那一份。
    func open(reply: @escaping Reply) {
        queue.async { self.step(Start(deadline: Date().addingTimeInterval(Self.waitSeconds)), reply) }
    }

    private struct Start {
        let deadline: Date
        var stage = Stage.waiting
        /// 看任务要起一个 `launchctl`，不必每次都看。
        var nextLook = Date.distantPast
        /// 登记之后多久还没有就不等了。launchd 可能推迟一会儿才起，没看到不等于起不来。
        var patience = Date.distantPast

        enum Stage { case waiting, job, child }
    }

    /// 等它开始监听。一次只占 `queue` 一下。
    private func step(_ start: Start, _ reply: @escaping Reply) {
        if let connected = connect() { return reply(connected, nil) }
        guard Date() < start.deadline else {
            log.error("等 agentd 就绪超时")
            return reply(nil, String(localized: "执行程序没有启动，详情见 \(directory)/agentd.log"))
        }
        var start = start
        if start.stage != .child, Date() >= start.nextLook {
            start.nextLook = Date().addingTimeInterval(0.2)
            // 在跑（正在起、正在退），或者锁还被占着（没登记的那种正在退）：都等着，不起第二个。
            if job.pid == nil, !isLocked, start.stage == .waiting || Date() >= start.patience {
                do { try launch(&start) } catch {
                    log.error("起 agentd 失败：\(error.localizedDescription, privacy: .public)")
                    return reply(nil, error.localizedDescription)
                }
            }
        }
        queue.asyncAfter(deadline: .now() + 0.03) { [start] in self.step(start, reply) }
    }

    private func launch(_ start: inout Start) throws {
        if start.stage == .waiting {
            do {
                try job.start(executable, ["login", shell] + options, environment: fixedEnvironment, logPath: resetLog())
                start.stage = .job
                start.patience = Date().addingTimeInterval(4)
                return log.info("agentd 作为后台项目启动")
            } catch {
                log.error("agentd 没能作为后台项目启动（可能在「登录项与扩展」里关掉了），改用随 uTerm 的方式启动，强制退出 uTerm 会连它一起结束：\(error.localizedDescription, privacy: .public)")
            }
        } else {
            log.error("后台项目 agentd 没有起来，改用随 uTerm 的方式启动，强制退出 uTerm 会连它一起结束")
        }
        // 会话要打得开，哪怕没有分开。
        start.stage = .child
        let pid = try Self.spawn(executable, ["uterm-agentd", "login", shell] + options, environment: environment, logPath: resetLog())
        log.info("起 agentd pid=\(pid)")
    }

    private var options: [String] { ["--socket", directory + "/" + Self.socketName, "--data", directory, "--idle-exit", "10m"] }

    /// 写进登记文件的：终端类型、语言这类不变的。启动时的环境里可能有别的，不留在磁盘上；`PATH` 等由登录 shell 给。
    private var fixedEnvironment: [String: String] {
        let names: Set = ["TERM", "COLORTERM", "TERM_PROGRAM", "LANG", "SHELL", "UTERM_COMPUTE_DOCK"]
        return environment.reduce(into: [:]) { found, entry in
            let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2, names.contains(parts[0]) { found[parts[0]] = parts[1] }
        }
    }

    /// 只留这一次的：它很少写，不攒着。launchd 是接着写的，所以先清空。
    private func resetLog() -> String {
        let path = directory + "/agentd.log"
        FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        return path
    }

    /// 有一个占着这个目录。只在确定没有正在起的时候看：看的那一下也会占住锁。
    private var isLocked: Bool {
        let lock = Darwin.open(directory + "/\(Self.socketName).lock", O_RDWR | O_CLOEXEC)
        guard lock >= 0 else { return false }
        defer { close(lock) }
        return flock(lock, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    // MARK: 状态和停止

    /// 没在跑是 nil。不会把它拉起来。
    func status(reply: @escaping @Sendable (_ running: Status?, _ isInstalled: Bool) -> Void) {
        queue.async { reply(self.running(), self.job.isInstalled) }
    }

    /// 停下它，连同它跑的编码工具、后台命令。回还有没有剩下的说明；nil = 都停了。
    func stop(reply: @escaping @Sendable (String?) -> Void) {
        queue.async {
            // 正在起、还没开始监听的也算。
            guard let pid = self.running()?.pid ?? self.job.pid else { return reply(nil) }
            self.log.info("停止 agentd pid=\(pid)")
            let ended = ProcessTree.end(pid, outsider: getpid())
            reply(ended ? nil : String(localized: "有进程没能结束，可以在「活动监视器」里搜索 uterm-agentd 处理"))
        }
    }

    /// 停下它，再从「登录项与扩展」里去掉。下次用到会重新登记。
    func uninstall(reply: @escaping @Sendable (String?) -> Void) {
        stop { problem in
            self.queue.async {
                self.job.remove()
                reply(problem)
            }
        }
    }

    private func running() -> Status? {
        guard let connection = connect() else { return nil }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(connection.fileDescriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 1,
              let path = ProcessTree.path(of: pid), (path as NSString).lastPathComponent == "uterm-agentd" else { return nil }
        return Status(pid: pid, isDetached: job.pid == pid, startedAt: ProcessTree.startedAt(pid) ?? Date())
    }

    /// 脱离当前进程组起一个程序，输出进 `logPath`。
    private static func spawn(_ executable: String, _ arguments: [String], environment: [String], logPath: String) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        ShellSpawn.setDetachedFlags(&attributes)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, logPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        let cArguments = arguments.map { strdup($0) } + [nil]
        let cEnvironment = environment.map { strdup($0) } + [nil]
        defer {
            cArguments.forEach { free($0) }
            cEnvironment.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &actions, &attributes, cArguments, cEnvironment)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        return pid
    }
}

nonisolated enum ShellSpawn {
    /// 自己一个会话，不带走任何 fd，信号回到默认：起它的服务结束时它照常跑。
    static func setDetachedFlags(_ attributes: inout posix_spawnattr_t?) {
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
    }
}
