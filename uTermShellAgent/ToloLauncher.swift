import Darwin
import Foundation
import os

/// 这台 Mac 上内嵌的 Tolo：拉起、接上、停下（docs/tolo-embed.md）。
///
/// 真正干活的是包里的 `uterm-tolo`，它再管数据库、后端和连接器。这里只和它的数据目录打交道：
/// - `launcher.lock` 被它锁着 = 在跑；`address` 是它可用之后写的地址，要在锁着时才算数。
/// - `app.lock` 由这边锁着 = uTerm 还要用它；松开后它手上没事 10 分钟就自己退出。
nonisolated final class ToloLauncher: @unchecked Sendable {
    /// 网页地址和这一次运行的登录密钥。密钥每次启动都换，所以每次登录都重新问。
    typealias Reply = @Sendable (_ address: String?, _ key: String?, _ problem: String?) -> Void

    /// 第一次要建数据库；用户的 shell 启动文件也可能很慢。
    var waitSeconds: TimeInterval = 60
    private let executable: String
    private let directory: String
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
            do { try self.keepRunning() } catch { return reply(nil, nil, error.localizedDescription) }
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

    /// 一次只占 `queue` 一下，停止不用等它起完。
    private func step(_ start: Start, _ reply: @escaping Reply) {
        var start = start
        if isRunning {
            start.hasRun = start.stage != .waiting
            if let address = read("address"), let key = read("data/standalone.key") { return reply(address, key, nil) }
        } else if start.hasRun {
            return fail(reply)
        } else if Date() >= start.patience, job.pid == nil {
            if start.stage == .child { return fail(reply) }
            do { try launch(&start) } catch { return reply(nil, nil, error.localizedDescription) }
        }
        guard Date() < start.deadline else { return fail(reply) }
        queue.asyncAfter(deadline: .now() + 0.1) { [start] in self.step(start, reply) }
    }

    private func fail(_ reply: Reply) {
        log.error("内嵌的 Tolo 没有起来：\(self.read("uterm-tolo.log") ?? "", privacy: .public)")
        reply(nil, nil, String(localized: "Tolo 没有启动，详情见 \(directory)/uterm-tolo.log"))
    }

    private func launch(_ start: inout Start) throws {
        start.patience = Date().addingTimeInterval(4)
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
        ["--data", directory, "--ports", "\(ports.lowerBound)-\(ports.upperBound)", "--computer", Host.current().localizedName ?? "Mac"]
    }

    private func resetLog() -> String {
        let path = directory + "/uterm-tolo.log"
        FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        return path
    }

    private func read(_ name: String) -> String? { try? String(contentsOfFile: directory + "/" + name, encoding: .utf8) }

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

    struct Status {
        var pid: pid_t
        /// 作为后台项目单独起的；登记不成退回来的不是，强制退出 uTerm 会连它一起结束。
        var isDetached: Bool
        /// uTerm 更新过，它还是旧的那一份，手上没事时自己换。
        var isOutdated: Bool
        /// 可用之后才有。
        var address: String?
        var key: String?
    }

    /// 没在跑是 nil。不会把它拉起来。
    func status(reply: @escaping @Sendable (_ running: Status?, _ isInstalled: Bool) -> Void) {
        queue.async {
            var found: Status?
            if self.isRunning, let pid = self.pid {
                let bundled = try? String(contentsOfFile: (self.executable as NSString).deletingLastPathComponent + "/version", encoding: .utf8)
                let current = self.read("version")
                found = Status(pid: pid, isDetached: self.job.pid == pid, isOutdated: bundled != nil && current != nil && bundled != current,
                               address: self.read("address"), key: self.read("data/standalone.key"))
            }
            reply(found, self.job.isInstalled)
        }
    }

    private var pid: pid_t? { job.pid ?? ProcessTree.running(executable) }

    /// 停下它和它起的全部进程。回还有没有剩下的说明；nil = 都停了。
    func stop(uninstalls: Bool, reply: @escaping @Sendable (String?) -> Void) {
        queue.async {
            // 先等它自己依次停下连接器、后端、数据库。
            let ended = self.pid.map { ProcessTree.end($0, outsider: getpid(), grace: 20) } ?? true
            if uninstalls { self.job.remove() }
            reply(ended ? nil : String(localized: "有进程没能结束，可以在「活动监视器」里搜索 uterm-tolo 处理"))
        }
    }
}
