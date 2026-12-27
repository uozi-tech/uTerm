import Darwin
import Dispatch
import Foundation

/// 终端管家：由 launchd 起（`DetachedJob`），替 `uTermShellAgent` 起每个终端的 `uterm-holder`。它起的都归在它这一组，不算在 uTerm 名下：
/// 强制退出 uTerm 时，系统结束的是 uTerm 那一组，终端留着。
///
/// 除了起进程什么都不做：不碰终端的内容，不联网，也不结束任何终端。它退出、崩溃，终端照常；再起来还在同一组里。
/// 只要有终端在就一直留着：没要「自己负责」的终端，权限（桌面文件夹之类）按责任进程算，那就是它，而它在 uTerm 的包里。
final class KeeperServer: @unchecked Sendable {
    /// 只有同团队签名的 `uTermShellAgent` 能叫它起终端。别的程序借不到它的权限。
    private static let peerRequirement = CodeSigningTeam.requirement(identifiers: [AppIdentity.shellAgent])
    private static let ioSeconds = 5

    private let program: String
    private let directory: String
    private let idleSeconds: Double
    /// 起来时自己是哪个文件：App 更新后同一个路径上就是另一个了。
    private let identity: FileIdentity?
    private var lastUsed = Date()
    private var listener: (source: DispatchSourceRead, fd: Int32)?
    private var idle: DispatchSourceTimer?

    /// `program`：自己的路径，launchd 或者上一份告诉它的。
    init(program: String, directory: String, idleSeconds: Double) {
        self.program = program
        self.directory = directory
        self.idleSeconds = idleSeconds
        identity = FileIdentity(path: program)
    }

    func start() {
        signal(SIGPIPE, SIG_IGN)
        // 它起的终端结束时不留僵尸；数它名下还有几个进程就知道还有几个终端。
        signal(SIGCHLD, SIG_IGN)
        guard chdir(directory) == 0 else { fail("chdir") }
        lock()
        beginListening()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + idleSeconds, repeating: max(1, idleSeconds / 10))
        timer.setEventHandler { [self] in if Self.terminals == 0, Date().timeIntervalSince(lastUsed) >= idleSeconds { exit(0) } }
        timer.resume()
        idle = timer
    }

    private func beginListening() {
        let fd = listen(), source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [self] in accept(fd) }
        source.resume()
        listener = (source, fd)
    }

    private func fail(_ what: String) -> Never {
        fputs("uterm-keeper: \(what): \(String(cString: strerror(errno)))\n", stderr)
        exit(1)
    }

    /// 任何时候只有一个：不然后来的会抢走前一个的 socket。
    private func lock() {
        let fd = open(KeeperProtocol.lockName, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { fail("lock") }
    }

    private func listen() -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { fail("socket") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let name = Array(KeeperProtocol.socketName.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name) }
        unlink(KeeperProtocol.socketName)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 32) == 0 else { fail("listen") }
        return fd
    }

    private func accept(_ listener: Int32) {
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSigPipe: Int32 = 1, limit = timeval(tv_sec: Self.ioSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // 一次只接一个：对方卡住也不能一直占着。
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        guard CodeSigningTeam.peer(of: fd, satisfies: Self.peerRequirement) else { return }
        lastUsed = Date()
        do {
            let (request, control) = try KeeperWire.receive(KeeperRequest.self, over: fd)
            defer { if let control { close(control) } }
            if needsRenewal(for: request) {
                guard FileIdentity(path: request.keeper) != nil, CodeSigningTeam.file(at: request.keeper, satisfies: CodeSigningTeam.requirement(identifiers: [AppIdentity.keeper])) else {
                    return try KeeperWire.send(KeeperReply(error: "not a keeper"), over: fd)
                }
                // 先不听了再答复：不然马上来的下一条会排在就要关掉的 socket 上，没人接。
                if let own = self.listener { own.source.cancel(); close(own.fd) }
                try? KeeperWire.send(KeeperReply(isRenewing: true), over: fd)
                return renew(request.keeper)
            }
            guard let spawn = request.spawn else { return try KeeperWire.send(KeeperReply(terminals: Self.terminals), over: fd) }
            do {
                let pid = try start(spawn, control: control)
                try KeeperWire.send(KeeperReply(terminals: Self.terminals, pid: pid), over: fd)
            } catch let problem as KeeperWire.Failure { try KeeperWire.send(KeeperReply(error: problem.what), over: fd) }
        } catch { fputs("uterm-keeper: \(error.localizedDescription)\n", stderr) }
    }

    // MARK: 换新

    /// App 更新过。比自己旧的一份来问，照样接，不换回旧的。
    private func needsRenewal(for request: KeeperRequest) -> Bool {
        if request.version != KeeperProtocol.version { return request.version > KeeperProtocol.version }
        // 协议一样新：自己这个文件换过了、不在了，才换成来问的那一份。
        return identity == nil || FileIdentity(path: program) != identity
    }

    /// 原地换成新的一份：进程号、归组、名下的终端和它们的责任关系都不变，launchd 看到的还是同一个。换不成就接着用旧的。
    private func renew(_ next: String) {
        let arguments = [next, directory, String(idleSeconds)]
        let cArguments = arguments.map { strdup($0) } + [nil]
        execv(next, cArguments)
        fputs("uterm-keeper: exec: \(String(cString: strerror(errno)))\n", stderr)
        cArguments.forEach { free($0) }
        beginListening()
    }

    struct FileIdentity: Equatable {
        let device: dev_t, inode: ino_t, seconds: Int, nanoseconds: Int
        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            (device, inode, seconds, nanoseconds) = (info.st_dev, info.st_ino, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        }
    }

    // MARK: 起终端

    /// 只起自己旁边的那个 holder，里面只能跑用户的登录 shell 和旁边的 `uterm-ssh`。
    private func start(_ request: KeeperRequest.Spawn, control: Int32?) throws -> pid_t {
        let helpers = (program as NSString).deletingLastPathComponent
        let holder = helpers + "/uterm-holder.app/Contents/MacOS/uterm-holder"
        guard request.arguments.count >= 7 else { throw KeeperWire.Failure(what: "arguments") }
        guard Self.mayRun(request.arguments[5], helpers: helpers) else { throw KeeperWire.Failure(what: "not a terminal program") }
        guard (request.controlFD == nil) == (control == nil) else { throw KeeperWire.Failure(what: "control channel") }
        return try HolderSpawn.start(holder, arguments: request.arguments, environment: request.environment, logPath: request.logPath,
                                     control: control.flatMap { from in request.controlFD.map { (from, $0) } }, ownsResponsibility: request.ownsResponsibility)
    }

    static func mayRun(_ executable: String, helpers: String) -> Bool {
        executable == helpers + "/uterm-ssh" || executable == HolderSpawn.loginShell()
    }

    static var terminals: Int {
        var pids = [pid_t](repeating: 0, count: 4096)
        return Int(max(0, proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))))
    }
}
