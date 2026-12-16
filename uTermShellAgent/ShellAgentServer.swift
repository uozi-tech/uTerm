import Darwin
import Foundation
import IOSurface
import os

/// 辅助程序本体：收连接（只认 uTerm 主程序）、拉起 holder、替主程序连 holder 的 socket。
///
/// 这里不留任何会话状态：会话归 holder，socket 目录就是真值。所以这个进程随 uTerm 退出也不影响任何 shell。
nonisolated final class ShellAgentServer: NSObject, NSXPCListenerDelegate, LocalShellAgentProtocol, @unchecked Sendable {
    static let version = "10"
    /// 等 holder 开始监听的上限。正常几毫秒。
    private static let spawnWaitSeconds = 5.0
    /// 控制通道在 holder 和 `uterm-ssh` 里的 fd 号。0/1/2 之后第一个，holder 自己开的 fd 都排在它后面。
    private static let childControlFD: Int32 = 3

    private let queue = DispatchQueue(label: "com.uozi.uTerm.ShellAgent")
    /// 文件请求并发着做（读写互不相干）；跑命令、等变化可能占很久，单独一个池子，不挤普通读写。
    private let fileQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.uozi.uTerm.ShellAgent.files"
        queue.maxConcurrentOperationCount = 16
        return queue
    }()
    private let longFileQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.uozi.uTerm.ShellAgent.files.long"
        queue.maxConcurrentOperationCount = 16
        return queue
    }()
    private let log = Logger(subsystem: "com.uozi.uTerm", category: "shell-agent")
    private let connectionLock = NSLock()
    private var connectionIDs: [ObjectIdentifier: UUID] = [:]

    override init() {
        super.init()
        // holder 退出时不留僵尸（XPC 服务还活着的时候它是 holder 的父进程）。
        signal(SIGCHLD, SIG_IGN)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(LocalShellAgent.clientRequirement)
        connection.exportedInterface = NSXPCInterface(with: LocalShellAgentProtocol.self)
        connection.exportedObject = self
        let key = ObjectIdentifier(connection)
        let ownerID = UUID()
        connectionLock.withLock { connectionIDs[key] = ownerID }
        connection.invalidationHandler = { [weak self] in
            self?.connectionLock.withLock { _ = self?.connectionIDs.removeValue(forKey: key) }
            RDMASessionManager.shared.closeSessions(ownedBy: ownerID)
        }
        connection.resume()
        return true
    }

    private func currentConnectionOwnerID() -> UUID? {
        guard let current = NSXPCConnection.current() else { return nil }
        let key = ObjectIdentifier(current)
        return connectionLock.withLock { connectionIDs[key] }
    }

    func ping(reply: @escaping @Sendable (String) -> Void) {
        reply(Self.version)
    }

    func fileRequest(_ payload: Data, reply: @escaping @Sendable (Data) -> Void) {
        let isLong = RemoteFileCodec.operation(of: payload)?.isLongRunning ?? false
        (isLong ? longFileQueue : fileQueue).addOperation {
            reply(RemoteFileService.handle(payload))
        }
    }

    func scopedFileRequest(_ payload: Data, scope: Data, reply: @escaping @Sendable (Data) -> Void) {
        // 范围解不开就什么都不放行，不能退回成「不限定」。
        guard let scope = try? JSONDecoder().decode(RemoteFileScope.self, from: scope) else {
            reply(RemoteFileCodec.packReply(.failure(RemoteFileCodec.requestID(of: payload) ?? UUID(),
                                                     RemoteFileError(.invalid, String(localized: "共享范围解不开"))), compress: false))
            return
        }
        let isLong = RemoteFileCodec.operation(of: payload)?.isLongRunning ?? false
        (isLong ? longFileQueue : fileQueue).addOperation {
            reply(RemoteFileService.handle(payload, scope: scope))
        }
    }

    func openLocalPath(_ path: String, reply: @escaping @Sendable (Bool) -> Void) {
        queue.async {
            var info = stat()
            guard path.hasPrefix("/"), stat(path, &info) == 0 else {
                reply(false)
                return
            }
            let type = info.st_mode & S_IFMT
            // FIFO、设备、套接字：不打开也不显示。
            guard type == S_IFREG || type == S_IFDIR else {
                reply(false)
                return
            }
            let action = LocalPathOpenPolicy.action(path: path, isDirectory: type == S_IFDIR,
                                                    isExecutable: info.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = LocalPathOpenPolicy.openArguments(path: path, action: action)
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                reply(true)
            } catch {
                self.log.error("打开路径失败：\(error.localizedDescription, privacy: .public)")
                reply(false)
            }
        }
    }

    func rdmaDiagnostics(reply: @escaping @Sendable (Data) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let rdmaCtlPath = "/usr/bin/rdma_ctl"
            let devinfoPath = "/usr/bin/ibv_devinfo"
            guard FileManager.default.isExecutableFile(atPath: rdmaCtlPath) else {
                let unsupported = LocalRDMADiagnostics(supported: false, enabled: false, ports: [])
                reply((try? JSONEncoder().encode(unsupported)) ?? Data())
                return
            }
            let statusOutput = Self.runProbeCommand(rdmaCtlPath, arguments: ["status"], timeout: 2.0)
            let isEnabled = statusOutput?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "enabled"
            let devinfoOutput: String? = if isEnabled, FileManager.default.isExecutableFile(atPath: devinfoPath) {
                Self.runProbeCommand(devinfoPath, arguments: ["-v"], timeout: 2.0)
            } else {
                nil
            }
            let diagnostics = LocalRDMADiagnostics.parse(statusOutput: statusOutput, devinfoOutput: devinfoOutput)
            reply((try? JSONEncoder().encode(diagnostics)) ?? Data())
        }
    }

    func rdmaPrepareSession(id: String, preferredDevice: String?, isSender: Bool, stripBytes: Int,
                            reply: @escaping @Sendable (Data?, String?) -> Void) {
        let ownerID = currentConnectionOwnerID()
        RDMASessionManager.shared.prepare(id: id, preferredDevice: preferredDevice, isSender: isSender,
                                          stripBytes: stripBytes, ownerID: ownerID, reply: reply)
    }

    func rdmaConnectSession(id: String, peerEndpoint: Data, probeTimeoutMillis: Int,
                            reply: @escaping @Sendable (String?) -> Void) {
        RDMASessionManager.shared.connect(id: id, peerEndpointData: peerEndpoint,
                                          probeTimeoutMillis: probeTimeoutMillis, reply: reply)
    }

    func rdmaSendFrame(id: String, surface: IOSurface, header: Data,
                       reply: @escaping @Sendable (Data?, String?) -> Void) {
        RDMASessionManager.shared.sendFrame(id: id, surface: surface, headerData: header, reply: reply)
    }

    func rdmaReceiveNextFrame(id: String, timeoutMillis: Int,
                              reply: @escaping @Sendable (IOSurface?, Data?, String?) -> Void) {
        RDMASessionManager.shared.receiveNextFrame(id: id, timeoutMillis: timeoutMillis, reply: reply)
    }

    func rdmaWakeSession(id: String) {
        RDMASessionManager.shared.wake(id: id)
    }

    func rdmaSendInput(id: String, channel: UInt32, sequence: UInt32, payload: Data) {
        RDMASessionManager.shared.sendInput(id: id, channel: channel, sequence: sequence, payload: payload)
    }

    func rdmaReceiveNextInput(id: String, timeoutMillis: Int,
                              reply: @escaping @Sendable (UInt32, UInt32, Data?, String?) -> Void) {
        RDMASessionManager.shared.receiveNextInput(id: id, timeoutMillis: timeoutMillis, reply: reply)
    }

    func rdmaMeasureRTT(id: String, timeoutMillis: Int,
                        reply: @escaping @Sendable (UInt32, String?) -> Void) {
        RDMASessionManager.shared.measureRTT(id: id, timeoutMillis: timeoutMillis, reply: reply)
    }

    func rdmaUpdateVBlank(id: String, targetNanos: UInt64, periodNanos: UInt32) {
        RDMASessionManager.shared.updateVBlank(id: id, targetNanos: targetNanos, periodNanos: periodNanos)
    }

    func rdmaCloseSession(id: String, reply: @escaping @Sendable () -> Void) {
        RDMASessionManager.shared.close(id: id, reply: reply)
    }

    func rdmaBulkPrepareReceive(id: String, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                                reply: @escaping @Sendable (UInt64, String?) -> Void) {
        RDMASessionManager.shared.bulkPrepareReceive(id: id, handle: handle, path: path,
                                                     offset: offset, length: length, reply: reply)
    }

    func rdmaBulkFinishReceive(id: String, token: UInt64, timeoutMillis: Int,
                               reply: @escaping @Sendable (Data?, String?) -> Void) {
        RDMASessionManager.shared.bulkFinishReceive(id: id, token: token, timeoutMillis: timeoutMillis, reply: reply)
    }

    func rdmaBulkCancelReceive(id: String, token: UInt64) {
        RDMASessionManager.shared.bulkCancelReceive(id: id, token: token)
    }

    func rdmaBulkSend(id: String, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64, timeoutMillis: Int,
                      reply: @escaping @Sendable (Data?, String?) -> Void) {
        RDMASessionManager.shared.bulkSend(id: id, handle: handle, path: path,
                                           offset: offset, length: length, timeoutMillis: timeoutMillis, reply: reply)
    }

    static let windowProxyExecutable = "uTermWindowProxy.app/Contents/MacOS/uTermWindowProxy"

    /// 为远端 App 构造轻量 `.app` 代理壳（硬链接已签名二进制 + 软链 Resources + 写入目标 App 名到 Info.plist），
    /// 让 macOS Dock 悬停提示、⌘Tab 与调度中心原生显示远端 App 名称而非 `uTermWindowProxy`。
    private static func prepareWindowProxyShim(appName: String, helperExecutable: String) -> String? {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let sanitized = trimmed
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !sanitized.isEmpty else { return nil }

        // 稳定 FNV-1a 64-bit 哈希作为独立 Bundle ID 后缀，让不同远端 App 在 Dock 中互不合并。
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in trimmed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let shortHash = String(format: "%08llx", hash & 0xFFFF_FFFF)

        let fm = FileManager.default
        let cachesRoot = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let shimApp = cachesRoot
            .appendingPathComponent("com.uozi.uTerm/ProxyShims", isDirectory: true)
            .appendingPathComponent("\(sanitized).app", isDirectory: true)
        let contentsDir = shimApp.appendingPathComponent("Contents", isDirectory: true)
        let macosDir = contentsDir.appendingPathComponent("MacOS", isDirectory: true)
        let shimBin = macosDir.appendingPathComponent("uTermWindowProxy")
        let shimRes = contentsDir.appendingPathComponent("Resources")
        let shimPlist = contentsDir.appendingPathComponent("Info.plist")

        let sourceApp = URL(fileURLWithPath: helperExecutable)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceRes = sourceApp.appendingPathComponent("Resources").path

        do {
            try fm.createDirectory(at: macosDir, withIntermediateDirectories: true)

            // 二进制优先 APFS 硬链接（零字节占用且保留原 Developer ID Mach-O 签名），版本更新时按 inode 自动刷新。
            let srcAttrs = try fm.attributesOfItem(atPath: helperExecutable)
            let srcInode = srcAttrs[.systemFileNumber] as? UInt64
            let dstInode = (try? fm.attributesOfItem(atPath: shimBin.path))?[.systemFileNumber] as? UInt64
            if srcInode == nil || dstInode != srcInode {
                try? fm.removeItem(at: shimBin)
                do {
                    try fm.linkItem(atPath: helperExecutable, toPath: shimBin.path)
                } catch {
                    try fm.copyItem(atPath: helperExecutable, toPath: shimBin.path)
                }
            }

            // Resources 软链指向当前 uTerm.app 内的 default.metallib 等资源，升级后自动对齐最新路径。
            let existingDest = try? fm.destinationOfSymbolicLink(atPath: shimRes.path)
            if existingDest != sourceRes {
                try? fm.removeItem(at: shimRes)
                try fm.createSymbolicLink(atPath: shimRes.path, withDestinationPath: sourceRes)
            }

            let plist: [String: Any] = [
                "CFBundleName": trimmed,
                "CFBundleDisplayName": trimmed,
                "CFBundleExecutable": "uTermWindowProxy",
                "CFBundleIdentifier": "com.uozi.uTerm.window-proxy.\(shortHash)",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "2.9.0",
                "NSHighResolutionCapable": true,
                "NSSupportsAutomaticGraphicsSwitching": true,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            if (try? Data(contentsOf: shimPlist)) != data {
                try data.write(to: shimPlist, options: .atomic)
            }
            return shimBin.path
        } catch {
            return nil
        }
    }

    func spawnWindowProxy(appName: String, macName: String,
                          reply: @escaping @Sendable (FileHandle?, Int32, String?) -> Void) {
        queue.async {
            do {
                let rawExecutable = try self.helper(Self.windowProxyExecutable)
                let executable = Self.prepareWindowProxyShim(appName: appName, helperExecutable: rawExecutable) ?? rawExecutable
                var fds: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                    reply(nil, 0, "socketpair failed: \(String(cString: strerror(errno)))")
                    return
                }
                let parentFD = fds[0]
                let childFD = fds[1]
                var noSigPipe: Int32 = 1
                var bufSize: Int32 = 4 * 1024 * 1024
                _ = setsockopt(parentFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(childFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(parentFD, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(childFD, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
                _ = fcntl(parentFD, F_SETFD, FD_CLOEXEC)

                var actions: posix_spawn_file_actions_t?
                posix_spawn_file_actions_init(&actions)
                defer { posix_spawn_file_actions_destroy(&actions) }
                posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
                posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
                posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
                posix_spawn_file_actions_adddup2(&actions, childFD, Self.childControlFD)

                var attributes: posix_spawnattr_t?
                posix_spawnattr_init(&attributes)
                defer { posix_spawnattr_destroy(&attributes) }
                posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

                let args = [executable, "--app", appName, "--mac", macName]
                let cArgs = args.map { strdup($0) } + [nil]
                let env = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
                let cEnv = env.map { strdup($0) } + [nil]
                defer {
                    cArgs.forEach { free($0) }
                    cEnv.forEach { free($0) }
                }

                var pid: pid_t = 0
                let rc = posix_spawn(&pid, executable, &actions, &attributes, cArgs, cEnv)
                close(childFD)
                guard rc == 0 else {
                    close(parentFD)
                    reply(nil, 0, "posix_spawn failed: \(String(cString: strerror(rc)))")
                    return
                }
                self.log.notice("起独立窗口代理进程 pid=\(pid) app=\(appName, privacy: .public) mac=\(macName, privacy: .public)")
                reply(FileHandle(fileDescriptor: parentFD, closeOnDealloc: true), pid, nil)
            } catch {
                reply(nil, 0, error.localizedDescription)
            }
        }
    }

    /// 跑一个只读探测命令并收标准输出（带总时长上限）。
    ///
    /// 本进程把 `SIGCHLD` 设成了忽略（防止 holder 留僵尸），不能靠 `Process.waitUntilExit()` / `waitpid`：
    /// 用 `posix_spawn` + 管道读到 EOF + `RemoteFileService.ExitWatch`（kqueue `NOTE_EXITSTATUS`），超时则整组 `SIGKILL`。
    private static func runProbeCommand(_ executable: String, arguments: [String], timeout: TimeInterval) -> String? {
        var pipeEnds: [Int32] = [-1, -1]
        guard pipe(&pipeEnds) == 0 else { return nil }
        let readEnd = pipeEnds[0]
        let writeEnd = pipeEnds[1]
        defer { close(readEnd) }
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(readEnd, F_SETFL, O_NONBLOCK)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_START_SUSPENDED))

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)

        let argv = [executable] + arguments
        let cArguments = argv.map { strdup($0) } + [nil]
        let cEnvironment = RemoteFileService.defaultEnvironment().map { strdup($0) } + [nil]
        defer {
            cArguments.forEach { free($0) }
            cEnvironment.forEach { free($0) }
        }

        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, cArguments, cEnvironment)
        close(writeEnd)
        guard spawned == 0 else { return nil }

        let watch = RemoteFileService.ExitWatch(pid)
        defer { watch.close() }
        kill(pid, SIGCONT)

        let deadline = Date().addingTimeInterval(timeout)
        let maxBytes = 256 * 1024
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var timedOut = false
        var status: Int32 = 0
        var exited = false
        var exitedAt: Date?

        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                timedOut = true
                break
            }
            var descriptor = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(max(1, min(100, Int(remaining * 1000))))
            let ready = poll(&descriptor, 1, waitMs)
            if ready > 0 {
                let got = Darwin.read(readEnd, &buffer, buffer.count)
                if got > 0 {
                    if output.count < maxBytes {
                        output.append(contentsOf: buffer[0..<min(got, maxBytes - output.count)])
                    }
                    continue
                }
                if got == 0 { break }
                if errno != EAGAIN, errno != EINTR { break }
            }
            if !exited, watch.exited(status: &status) {
                exited = true
                exitedAt = Date()
            }
            if let exitedAt, Date().timeIntervalSince(exitedAt) > 0.2 { break }
        }

        if timedOut {
            if !exited {
                kill(-pid, SIGKILL)
                _ = watch.exited(status: &status, wait: 0.2)
            }
            return nil
        }
        if !exited {
            _ = watch.exited(status: &status, wait: 0.2)
        }
        return String(decoding: output, as: UTF8.self)
    }

    func openSession(namespace: String, id: String, directory shellDirectory: String?, columns: Int, rows: Int, ownsResponsibility: Bool,
                     reply: @escaping @Sendable (FileHandle?, String?) -> Void) {
        queue.async {
            do {
                let directory = try self.directory(namespace: namespace)
                let name = try Self.socketName(id: id)
                if let existing = self.connect(directory: directory, name: name) {
                    reply(existing, nil)
                    return
                }
                let shell = Self.loginShell()
                let pid = try self.spawnHolder(
                    directory: directory, name: name, columns: columns, rows: rows,
                    workingDirectory: shellDirectory ?? NSHomeDirectory(), executable: shell,
                    argv0: "-" + (shell as NSString).lastPathComponent,
                    environment: Self.environment(shell: shell, sessionID: id), controlFD: nil,
                    ownsResponsibility: ownsResponsibility)
                reply(try self.waitForHolder(pid: pid, directory: directory, name: name), nil)
            } catch {
                self.log.error("起会话失败：\(error.localizedDescription, privacy: .public)")
                reply(nil, error.localizedDescription)
            }
        }
    }

    func openSSHSession(namespace: String, id: String, columns: Int, rows: Int,
                        reply: @escaping @Sendable (FileHandle?, FileHandle?, String?) -> Void) {
        queue.async {
            do {
                let directory = try self.directory(namespace: namespace)
                let name = try Self.socketName(id: id)
                if let existing = self.connect(directory: directory, name: name) {
                    reply(existing, nil, nil)
                    return
                }
                var pair: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw AgentError(String(localized: "建控制通道失败")) }
                _ = fcntl(pair[0], F_SETFD, FD_CLOEXEC)
                _ = fcntl(pair[1], F_SETFD, FD_CLOEXEC)
                // 这一头 XPC 编码回复时会 dup 一份。另一头传给 holder 之后这边就不留了。
                let appEnd = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
                defer { close(pair[1]) }
                let pid = try self.spawnHolder(
                    directory: directory, name: name, columns: columns, rows: rows,
                    workingDirectory: NSHomeDirectory(), executable: try self.helper("uterm-ssh"),
                    argv0: "uterm-ssh", environment: Self.environment(shell: Self.loginShell()) + ["UTERM_SSH_CONTROL_FD=\(Self.childControlFD)"],
                    controlFD: pair[1], ownsResponsibility: true)
                reply(try self.waitForHolder(pid: pid, directory: directory, name: name), appEnd, nil)
            } catch {
                self.log.error("起 SSH 会话失败：\(error.localizedDescription, privacy: .public)")
                reply(nil, nil, error.localizedDescription)
            }
        }
    }

    /// 等 holder 开始监听（它先监听再起子进程，连得上就说明子进程已经起来了）。
    private func waitForHolder(pid: pid_t, directory: String, name: String) throws -> FileHandle {
        let deadline = Date().addingTimeInterval(Self.spawnWaitSeconds)
        while Date() < deadline {
            if let connected = connect(directory: directory, name: name) { return connected }
            guard kill(pid, 0) == 0 else { throw AgentError(String(localized: "holder 启动后立刻退出了，详情见 \(directory)/holder.log")) }
            usleep(5_000)
        }
        kill(pid, SIGKILL)
        throw AgentError(String(localized: "等 holder 就绪超时"))
    }

    func connectSession(namespace: String, id: String, reply: @escaping @Sendable (FileHandle?, String?) -> Void) {
        queue.async {
            do {
                let directory = try self.directory(namespace: namespace)
                let name = try Self.socketName(id: id)
                guard let connected = self.connect(directory: directory, name: name) else {
                    throw AgentError(String(localized: "这个终端已经不在了"))
                }
                reply(connected, nil)
            } catch {
                reply(nil, error.localizedDescription)
            }
        }
    }

    func listSessions(namespace: String, reply: @escaping @Sendable ([String]) -> Void) {
        queue.async {
            guard let directory = try? self.directory(namespace: namespace),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
                reply([])
                return
            }
            var live: [String] = []
            for name in names where name.hasSuffix(".sock") {
                if let connection = self.connect(directory: directory, name: name) {
                    try? connection.close()
                    live.append(String(name.dropLast(".sock".count)))
                } else {
                    unlink("\(directory)/\(name)")
                }
            }
            reply(live)
        }
    }

    // MARK: - 路径

    private static func socketName(id: String) throws -> String {
        // id 来自主程序，但要拼路径，只认 UUID。
        guard UUID(uuidString: id) != nil else { throw AgentError(String(localized: "会话 id 无效")) }
        return id.lowercased() + ".sock"
    }

    private func directory(namespace: String) throws -> String {
        guard !namespace.isEmpty, namespace.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw AgentError(String(localized: "命名空间无效"))
        }
        let path = NSHomeDirectory() + "/Library/Application Support/uTerm/sessions/" + namespace
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return path
    }

    // MARK: - 连接

    /// 切进目录用相对路径连：完整路径可能超过 `sun_path` 上限（用户名长的时候）。
    /// 工作目录是进程全局的，所以只在 `queue` 上调；别处都用绝对路径。
    private func connect(directory: String, name: String) -> FileHandle? {
        guard chdir(directory) == 0 else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(name.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let length = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        guard result == 0 else {
            close(fd)
            return nil
        }
        // XPC 编码回复时会 dup 一份，回复发出后这个 FileHandle 释放、关掉这边这份。
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // MARK: - 拉起 holder

    /// holder 是 App 包（tccd 按 bundle id 认它，系统设置里有名字和图标，见 `Config/uterm-holder-Info.plist`），
    /// 可执行文件名不变，按进程名找 holder 的地方不受影响。
    static let holderExecutable = "uterm-holder.app/Contents/MacOS/uterm-holder"

    /// .../uTerm.app/Contents/XPCServices/uTermShellAgent.xpc → .../uTerm.app/Contents/Helpers/<name>
    private func helper(_ name: String) throws -> String {
        let path = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Helpers/\(name)").path
        guard FileManager.default.isExecutableFile(atPath: path) else { throw AgentError(String(localized: "找不到 \(path)")) }
        return path
    }

    private func spawnHolder(directory: String, name: String, columns: Int, rows: Int, workingDirectory: String,
                             executable: String, argv0: String,
                             environment: [String], controlFD: Int32?, ownsResponsibility: Bool = false) throws -> pid_t {
        let holder = try helper(Self.holderExecutable)
        let arguments = [holder, directory, name, String(max(1, columns)), String(max(1, rows)), workingDirectory, executable, argv0]

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // 新会话：脱离 XPC 服务的进程组，服务退出时 launchd 清进程组不会清到它。
        // 只把下面明确打开的 fd 带过去，别把 XPC 服务的东西漏给会活很久的进程。
        // 信号掩码和处置也要清：这个线程可能屏蔽着信号，带过去 holder 连 SIGTERM 都收不到。
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        if ownsResponsibility { Self.disclaimResponsibility(&attributes) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        let logPath = "\(directory)/holder.log"
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_addopen(&actions, 2, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        if let controlFD { posix_spawn_file_actions_adddup2(&actions, controlFD, Self.childControlFD) }

        let cArguments = arguments.map { strdup($0) } + [nil]
        let cEnvironment = environment.map { strdup($0) } + [nil]
        defer {
            cArguments.forEach { free($0) }
            cEnvironment.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, holder, &actions, &attributes, cArguments, cEnvironment)
        guard result == 0 else { throw AgentError(String(localized: "起 holder 失败：\(String(cString: strerror(result)))")) }
        log.info("起 holder \(name, privacy: .public) pid=\(pid) \(executable, privacy: .public) \(columns)×\(rows)")
        return pid
    }

    /// 让新进程自己当责任进程（Terminal、iTerm、lldb 都这么起子进程）。
    ///
    /// 本地网络权限按责任进程放行。默认责任进程是 App：App 一死，系统立刻丢弃这个进程树上局域网连接的包，
    /// App 重开也恢复不了，写一次就 EHOSTUNREACH。holder 自己当责任进程后，权限归它（它是 App 包 `uterm-holder.app`，说明文字在包的 Info.plist 里），
    /// 跟 App 活不活无关。文稿等隐私授权也跟着归它，所以本机 shell 要用户选，SSH 用不到这些授权，总是这样起。SPI 没有头文件，SDK 也不保证有符号，所以按名字找；找不到就退回默认行为。
    private static func disclaimResponsibility(_ attributes: inout posix_spawnattr_t?) {
        typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let symbol = dlsym(defaultHandle, "responsibility_spawnattrs_setdisclaim") else { return }
        _ = unsafeBitCast(symbol, to: Disclaim.self)(&attributes, 1)
    }

    /// 用户的登录 shell（目录服务里的 `UserShell`），取不到就用 zsh。
    static func loginShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/zsh"
    }

    /// 在 launchd 给的环境上补终端相关的几项；PATH 等由登录 shell 自己读 `/etc/zprofile`（path_helper）补全。
    ///
    /// `sessionID`：这个终端在 uTerm 里的编号，写进 `UTERM_SESSION_ID`。终端里跑的 `utermctl` 凭它告诉 uTerm
    /// 「我在哪个终端里」，uTerm 再现查此刻是哪台设备在用这个终端——设备会换，编号不会，所以环境变量里只放编号。
    static func environment(shell: String, sessionID: String? = nil) -> [String] {
        var env = ProcessInfo.processInfo.environment.filter { key, _ in
            !key.hasPrefix("XPC_") && !key.hasPrefix("__CF")
        }
        if let sessionID { env["UTERM_SESSION_ID"] = sessionID }
        env["UTERM_COMPUTE_DOCK"] = "1"
        var rdmaDev = [CChar](repeating: 0, count: 64)
        let rdmaGbps = uterm_rdma_cached_active_port(&rdmaDev, rdmaDev.count)
        if rdmaGbps > 0 {
            let devName = rdmaDev.withUnsafeBufferPointer { buf in
                String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            if !devName.isEmpty { env["UTERM_RDMA_DEVICE"] = devName }
            env["UTERM_RDMA_GBPS"] = String(rdmaGbps)
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "uTerm"
        env["SHELL"] = shell
        if env["LANG"] == nil { env["LANG"] = posixLocale() }
        return env.map { "\($0.key)=\($0.value)" }
    }

    /// 「终端」app 的做法：按系统语言与地区拼 `zh_CN.UTF-8` 这种形式；拼不出来就用 en_US.UTF-8。
    static func posixLocale() -> String {
        let locale = Locale.current
        guard let language = locale.language.languageCode?.identifier,
              let region = locale.region?.identifier else { return "en_US.UTF-8" }
        return "\(language)_\(region).UTF-8"
    }
}

nonisolated private struct AgentError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
