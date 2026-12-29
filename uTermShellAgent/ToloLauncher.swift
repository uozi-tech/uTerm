import Darwin
import Foundation
import os

/// 这台 Mac 上内嵌的 Tolo：拉起、接上、停下（docs/tolo-embed.md）。
///
/// 真正干活的是包里的 `uterm-tolo`，它再管数据库、后端和连接器。这里只和它的数据目录打交道：
/// - `launcher.lock` 被它锁着 = 在跑；`address` 是它可用之后写的地址，要在锁着时才算数。
/// - `app.lock` 由这边锁着 = uTerm 还要用它；松开后它手上没事 10 分钟就自己退出。
nonisolated final class ToloLauncher: @unchecked Sendable {
    /// 接上了是地址、密钥这些，没接上是出错说明。密钥每次启动都换，所以每次登录都重新问。
    typealias Reply = @Sendable (_ running: ToloReport?, _ problem: String?) -> Void

    /// 第一次要建数据库；用户的 shell 启动文件也可能很慢。
    var waitSeconds: TimeInterval = 60
    private let executable: String
    /// 数据目录。
    let directory: String
    private let ports: ClosedRange<UInt16>
    private let job: DetachedJob
    private let environment: [String: String]
    private let log: Logger
    private let queue = DispatchQueue(label: "tolo.launcher")
    private var appLock: Int32 = -1

    init(executable: String, directory: String, ports: ClosedRange<UInt16>, job: DetachedJob, environment: [String: String], log: Logger) {
        (self.executable, self.directory, self.ports) = (executable, directory, ports)
        (self.job, self.environment, self.log) = (job, environment, log)
    }

    deinit { if appLock >= 0 { close(appLock) } }

    // MARK: 接上

    func open(reply: @escaping Reply) {
        queue.async {
            do { try self.keepRunning() } catch { return reply(nil, error.localizedDescription) }
            // 用户又要用它了。
            try? FileManager.default.removeItem(atPath: self.path("stopped"))
            self.step(Start(deadline: Date().addingTimeInterval(self.waitSeconds)), reply)
        }
    }

    private struct Start {
        let deadline: Date
        var stage = Stage.waiting
        /// 起了之后多久还没有就当没起来。launchd 可能推迟一会儿才起。
        var patience = Date.distantPast
        /// 见到它在跑过：再没了就是起来之后出错退出的，不接着起第二遍。
        var hasRun = false

        enum Stage { case waiting, job, child }
    }

    /// 一次只占 `queue` 一下，停止不用等它起完。平时不到一秒就起来，前三秒看得勤一些。
    private func step(_ start: Start, _ reply: @escaping Reply) {
        var start = start
        if isRunning {
            start.hasRun = start.stage != .waiting
            // 有地址了才细看：`report` 要起一次 launchctl。
            if FileManager.default.fileExists(atPath: path("address")) {
                let report = report()
                if report.address != nil, report.key != nil { return reply(report, nil) }
            }
        } else if start.hasRun {
            return fail(reply)
        } else if Date() >= start.patience, pid == nil {
            if start.stage == .child { return fail(reply) }
            do { try launch(&start) } catch { return reply(nil, error.localizedDescription) }
        }
        guard Date() < start.deadline else { return fail(reply) }
        queue.asyncAfter(deadline: .now() + (Date() < start.deadline.addingTimeInterval(3 - waitSeconds) ? 0.02 : 0.1)) { [start] in self.step(start, reply) }
    }

    private func fail(_ reply: Reply) {
        log.error("内嵌的 Tolo 没有起来：\(self.read("uterm-tolo.log") ?? "", privacy: .public)")
        reply(nil, String(localized: "Tolo 没有启动，详情见 \(directory)/uterm-tolo.log"))
    }

    private func launch(_ start: inout Start) throws {
        start.patience = Date().addingTimeInterval(4)
        try? FileManager.default.removeItem(atPath: path("address")) // 上次被强制结束留下的。
        if start.stage == .waiting {
            do {
                try job.start(executable, options, environment: environment, logPath: resetLog())
                start.stage = .job
                return log.info("内嵌的 Tolo 作为后台项目启动")
            } catch {
                log.error("内嵌的 Tolo 没能作为后台项目启动，改用随 uTerm 的方式启动：\(error.localizedDescription, privacy: .public)")
            }
        }
        start.stage = .child
        _ = try AgentdLauncher.spawn(executable, ["uterm-tolo"] + options, environment: environment.map { "\($0.key)=\($0.value)" }, logPath: resetLog())
    }

    private var options: [String] {
        ["--data", directory, "--ports", "\(ports.lowerBound)-\(ports.upperBound)", "--computer", Host.current().localizedName ?? "Mac",
         // 只是给出「导入 Claude 历史」这一项；导不导、导哪些由用户在 Tolo 里选，原来的文件只读。
         "--claude-history", "on"]
    }

    private func resetLog() -> String {
        let path = directory + "/uterm-tolo.log"
        FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        return path
    }

    private func path(_ name: String) -> String { directory + "/" + name }
    private func read(_ name: String) -> String? { try? String(contentsOfFile: path(name), encoding: .utf8) }

    private var isRunning: Bool {
        let lock = Darwin.open(directory + "/launcher.lock", O_RDWR | O_CLOEXEC)
        guard lock >= 0 else { return false }
        defer { close(lock) }
        return flock(lock, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    // MARK: 不用了、停止

    private func keepRunning() throws {
        guard appLock < 0 else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = Darwin.open(directory + "/app.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // 它看的那一下也会占住：占不到就等下一次 `open` 再试，不耽误打开。
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { close(lock); return }
        appLock = lock
    }

    /// 窗口关了。手上的事照做，做完闲下来它自己退出。
    func leave() {
        queue.async {
            guard self.appLock >= 0 else { return }
            close(self.appLock)
            self.appLock = -1
        }
    }

    /// 不会把它拉起来。
    func status(reply: @escaping @Sendable (ToloReport) -> Void) { queue.async { reply(self.report()) } }

    private func report() -> ToloReport {
        var report = ToloReport(isInstalled: job.isInstalled)
        let files = FileManager.default
        report.isStopped = files.fileExists(atPath: path("stopped"))
        guard isRunning, let pid else {
            // 有定时任务、聊天渠道开着（它自己记的），用户也没有停过它。
            report.startsByItself = files.fileExists(atPath: path("starts-by-itself")) && !report.isStopped
            return report
        }
        let bundled = try? String(contentsOfFile: (executable as NSString).deletingLastPathComponent + "/version", encoding: .utf8)
        (report.pid, report.isDetached) = (pid, job.pid == pid)
        (report.address, report.key, report.version) = (read("address"), read("data/standalone.key"), read("version"))
        report.isOutdated = bundled != nil && report.version != nil && bundled != report.version
        return report
    }

    private var pid: pid_t? { job.pid ?? ProcessTree.running(executable) }

    /// 停下它和它起的全部进程。回还有没有剩下的说明；nil = 都停了。
    /// `byUser`：在设置里停的，之后不自动拉起，直到用户再打开；退出 uTerm 时一起结束的不算。
    func stop(uninstalls: Bool, byUser: Bool, reply: @escaping @Sendable (String?) -> Void) {
        queue.async {
            if byUser, FileManager.default.fileExists(atPath: self.directory) { FileManager.default.createFile(atPath: self.path("stopped"), contents: nil) }
            // 先等它自己依次停下连接器、后端、数据库。
            let ended = self.pid.map { ProcessTree.end($0, outsider: getpid(), grace: 20) } ?? true
            if uninstalls { self.job.remove() }
            reply(ended ? nil : String(localized: "有进程没能结束，可以在「活动监视器」里搜索 uterm-tolo 处理"))
        }
    }
}
