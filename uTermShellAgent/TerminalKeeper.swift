import Darwin
import Foundation
import os

/// 找终端管家（`uterm-keeper`）起终端：没在跑就登记、拉起来；App 更新过，它自己换成新的。都不行时说用不了，由调用方自己起。
/// 只在一个队列上用。
nonisolated final class TerminalKeeper {
    enum Outcome: Equatable {
        case started(pid_t)
        /// 交过去了，没等到答复：可能起了，也可能没有。
        case unknown
        case unavailable
    }

    /// 等它开始监听的上限。正常几十毫秒；用户在等终端打开，不能久等。
    static let waitSeconds: TimeInterval = 1.5
    /// 用不了时，隔这么久再试：不让每开一个终端都等一遍。
    static let retrySeconds: TimeInterval = 60

    private let executable: String
    private let directory: String
    private let job: DetachedJob
    private let idleSeconds: Int
    private let log: Logger
    private let connect: () -> FileHandle?
    private var retryAfter = Date.distantPast

    init(executable: String, directory: String, job: DetachedJob, idleSeconds: Int = 600, log: Logger, connect: @escaping () -> FileHandle?) {
        self.executable = executable
        self.directory = directory
        self.job = job
        self.idleSeconds = idleSeconds
        self.log = log
        self.connect = connect
    }

    func spawn(_ spawn: KeeperRequest.Spawn, control: Int32?, now: Date = Date()) -> Outcome {
        guard now >= retryAfter else { return .unavailable }
        do {
            let reply = try ask(KeeperRequest(keeper: executable, spawn: spawn), control: control)
            if let pid = reply.pid { return .started(pid) }
            throw KeeperWire.Failure(what: reply.error ?? "no answer")
        } catch is Unanswered {
            log.error("终端管家没有答复")
            retryAfter = now.addingTimeInterval(Self.retrySeconds)
            return .unknown
        } catch {
            log.error("终端管家用不了，照原来的方式起：\(error.localizedDescription, privacy: .public)")
            retryAfter = now.addingTimeInterval(Self.retrySeconds)
            return .unavailable
        }
    }

    /// 在跑的那个，和它起的还在的终端有几个；不会拉起它。
    var status: (pid: pid_t, terminals: Int)? {
        guard let connection = connect(), let reply = try? exchange(KeeperRequest(keeper: executable), over: connection.fileDescriptor, control: nil), let pid = job.pid else { return nil }
        return (pid, reply.terminals ?? 0)
    }

    var isInstalled: Bool { job.isInstalled }

    private struct Unanswered: Error {}

    private func ask(_ request: KeeperRequest, control: Int32?) throws -> KeeperReply {
        let deadline = Date().addingTimeInterval(Self.waitSeconds)
        var hasStarted = false
        while true {
            if let connection = connect() {
                let reply = try exchange(request, over: connection.fileDescriptor, control: control)
                if reply.isRenewing != true { return reply }
                // 它正在原地换新，马上又会开始监听；不用重新登记。
                hasStarted = true
            } else if !hasStarted {
                try job.start(executable, [directory, String(idleSeconds)], environment: [:], logPath: directory + "/keeper.log")
                hasStarted = true
            }
            guard Date() < deadline else { throw KeeperWire.Failure(what: "timed out") }
            usleep(5_000)
        }
    }

    private func exchange(_ request: KeeperRequest, over fd: Int32, control: Int32?) throws -> KeeperReply {
        var limit = timeval(tv_sec: 3, tv_usec: 0), noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // 要把用户的环境变量交给它：先认清楚是它。
        guard CodeSigningTeam.peer(of: fd, satisfies: CodeSigningTeam.requirement(identifiers: [AppIdentity.keeper])) else { throw KeeperWire.Failure(what: "not the keeper") }
        try KeeperWire.send(request, over: fd, passing: control)
        do { return try KeeperWire.receive(KeeperReply.self, over: fd).value } catch { throw Unanswered() }
    }
}
