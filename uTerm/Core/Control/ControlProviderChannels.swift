import Foundation
import NIOCore
import Synchronization
import USSHKit

/// Provider 目标的命令通道，套成连接池认的 `ControlExecChannel`：`run` / `run-many` / `mac run` 与 SSH 主机走同一条
/// `SupervisedExec`，输出、退出码、超时的形状都一样。
///
/// - 每条命令各开一条 `exec-v1` 通道（协议第 12 节），本身不握着什么连接；会话与链路归 `ProviderShell`（和界面共用），
///   所以 `close()` 只叫停这里正在跑的命令，不关会话。
/// - 超时杀进程组用协议的原语：`signal TERM`，宽限 `SupervisedExec.killGraceSeconds` 秒还没结束就 `signal KILL` 并断开
///   （服务端对断开的命令整组 HUP、5 秒后 KILL）。不靠「包装报出来的 pid 就是组号」——那是 sshd 的行为，Provider 不保证。
nonisolated final class ProviderExecChannel: ControlExecChannel {
    private let route: ProviderHostRoute
    /// 正在跑的命令：包装首行报出来的 pid → 那一次调用。看门狗按 pid 叫停。
    private let running = Mutex<[Int32: ProviderExecCall]>([:])

    init(route: ProviderHostRoute) {
        self.route = route
    }

    /// 建一条并先跑一条 `:`：会话打不开、授权没了、目标不可用、路数满了，都在这里就以 `ControlConnectError` 暴露，
    /// 和 SSH 的急切握手一样（`run` 据此回 `auth_failed` / `connect_failed` / `server_busy`，而不是命令跑到一半才冒出来）。
    static func connect(_ route: ProviderHostRoute) async throws -> ProviderExecChannel {
        let channel = ProviderExecChannel(route: route)
        do {
            _ = try await channel.commands().exec(":")
        } catch {
            throw ControlConnectError.fromProvider(error)
        }
        return channel
    }

    /// 一条新的文件通道上的 SFTP 会话（连接池的 `makeSFTP`）。
    static func openSFTP(_ route: ProviderHostRoute) async throws -> any SFTPProviding {
        do {
            return try await route.shell().sftp()
        } catch {
            throw ControlConnectError.fromProvider(error)
        }
    }

    private func commands() async throws -> ProviderExec {
        let shell = try await route.shell()
        guard let exec = shell.exec else {
            throw ControlConnectError.connectRejected(ProviderChannelError.execUnavailable.localizedDescription)
        }
        return exec
    }

    /// 一次性命令（`SupervisedExec` 发 kill、`SFTPProviding.exec`）：同 SSH 的契约，合并输出至多 64 000 字节，
    /// 非零退出抛 `SSHCommandError.nonZeroExit`。经 `execStreaming`，取消时同样叫停目标上的命令。
    func exec(_ command: String) async throws -> String {
        let collected = Collected()
        do {
            try await execStreaming(command, stdin: nil) { data in
                if !collected.append(data, limit: ProviderExec.collectLimit) { collected.overflowed() }
            }
        } catch SSHCommandError.nonZeroExit(let status, _) {
            throw SSHCommandError.nonZeroExit(status, output: ByteBuffer(bytes: collected.data))
        }
        if collected.didOverflow { throw SSHCommandError.outputTooLarge(limit: ProviderExec.collectLimit) }
        return String(decoding: collected.data, as: UTF8.self)
    }

    private nonisolated final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        private var overflow = false

        func append(_ data: Data, limit: Int) -> Bool {
            lock.withLock {
                guard bytes.count + data.count <= limit else { return false }
                bytes.append(data)
                return true
            }
        }

        func overflowed() { lock.withLock { overflow = true } }
        var didOverflow: Bool { lock.withLock { overflow } }
        var data: Data { lock.withLock { bytes } }
    }

    func execStreaming(_ command: String, onOutput: @escaping @Sendable (Data) -> Void) async throws {
        try await execStreaming(command, stdin: nil, sudo: false, onOutput: onOutput)
    }

    func execStreaming(_ command: String, stdin: Data?, onOutput: @escaping @Sendable (Data) -> Void) async throws {
        try await execStreaming(command, stdin: stdin, sudo: false, onOutput: onOutput)
    }

    func execStreaming(_ command: String, stdin: Data?, sudo: Bool, onOutput: @escaping @Sendable (Data) -> Void) async throws {
        let call: ProviderExecCall
        do {
            call = try await commands().start(command, stdin: stdin != nil, sudo: sudo)
        } catch {
            throw ControlConnectError.fromProvider(error)
        }
        var sniffer = PIDSniffer()
        var announced: Int32?
        defer {
            if let announced { _ = running.withLock { $0.removeValue(forKey: announced) } }
        }
        // 取消（命令行断开、主开关关了）：叫目标上的命令停下（TERM，随后断开，服务端整组 HUP / KILL），抛
        // `CancellationError`。输出流在取消时可能不报错、直接结束，所以循环之后再看一次：没读到 `exit` 时
        // `exitStatus()` 会一直等下去。
        do {
            try await withTaskCancellationHandler {
                if let stdin {
                    try await call.write(stdin)
                    try await call.closeInput()
                }
                for try await chunk in call.output {
                    if announced == nil, case .stdout(let data) = chunk, let pid = sniffer.feed(data) {
                        announced = pid
                        running.withLock { $0[pid] = call }
                    }
                    onOutput(chunk.data)
                }
                try Task.checkCancellation()
            } onCancel: {
                call.cancel()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        let status = try await call.exitStatus()
        guard status.isSuccess else { throw SSHCommandError.nonZeroExit(status, output: ByteBuffer()) }
    }

    var groupTerminator: (@Sendable (Int32) async -> Void)? {
        { [self] pid in await terminate(pid) }
    }

    /// TERM → 宽限 → KILL 并断开。命令已经结束（不在表里）就什么都不做。
    func terminate(_ pid: Int32) async {
        guard let call = running.withLock({ $0[pid] }) else { return }
        try? await call.signal(.term)
        let deadline = ContinuousClock.now + .seconds(SupervisedExec.killGraceSeconds)
        while ContinuousClock.now < deadline {
            // 读输出的那一边读到 `exit` 就把它从表里摘掉。
            guard running.withLock({ $0[pid] }) != nil else { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await call.signal(.kill)
        call.cancel()
    }

    /// 连接池放掉这台主机（`disconnect`、空闲回收、主开关关了）：叫停还在跑的命令。会话不关，界面可能还在用。
    func close() async {
        let calls = running.withLock { table -> [ProviderExecCall] in
            defer { table.removeAll() }
            return Array(table.values)
        }
        calls.forEach { $0.cancel() }
    }
}

/// 从标准输出的开头认出 `SSHCommandExecutor.wrapAnnouncingPID` 报的 pid（`__UTERM_PID__:<n>\n`）。
nonisolated struct PIDSniffer {
    private var head = Data()
    private var settled = false
    /// 第一行再长也不会超过这么多：超过了就不是包装出来的那一行。
    private static let maxLine = 64

    /// 喂一块标准输出；认出来的那一次返回 pid，其余返回 nil。
    mutating func feed(_ data: Data) -> Int32? {
        guard !settled else { return nil }
        head.append(data.prefix(Self.maxLine - head.count + 1))
        guard let newline = head.firstIndex(of: UInt8(ascii: "\n")) else {
            if head.count > Self.maxLine { settled = true }
            return nil
        }
        settled = true
        let line = String(decoding: head[head.startIndex..<newline], as: UTF8.self)
        let prefix = SSHCommandExecutor.pidMarker + ":"
        guard line.hasPrefix(prefix), let pid = Int32(line.dropFirst(prefix.count)), pid > 1 else { return nil }
        return pid
    }
}

extension ControlConnectError {
    /// Provider 通道打开 / 续会话失败，归到命令行认的几类。授权没了是 `authFailed`（要用户重新授权），这台 Mac 锁着是
    /// `deviceLocked`（授权还在，解锁就好），路数满了是 `channelLimit`（稍后再来），网络一时不通、断了是可重试的
    /// `connectFailed`，其余（目标没了、没权限、要更新的 uTerm、命令没能起来）重试也不会好，归 `connectRejected`。
    static func fromProvider(_ error: any Error) -> any Error {
        if error is CancellationError || error is ControlConnectError { return error }
        let channel: ProviderChannelError
        switch error {
        case let failure as ProviderChannelError: channel = failure
        case let failure as ProviderError: channel = .from(failure)
        default: return ControlConnectError.connectFailed(FriendlyError.describe(error))
        }
        let text = channel.localizedDescription
        switch channel {
        case .stopped(.needsAuthorization, _), .request(.needsAuthorization):
            return ControlConnectError.authFailed(text)
        case .request(.deviceLocked):
            return ControlConnectError.deviceLocked
        case .stopped(.busy, _):
            return ControlConnectError.channelLimit(text)
        case .request(.canceled):
            // 会话被关掉了（账户重新授权、目标的通道变了）：换一个会话再来就好。
            return ControlConnectError.released(text)
        case .disconnected, .outcomeUnknown:
            return ControlConnectError.connectFailed(text)
        case .request(let request) where request.isTransient:
            return ControlConnectError.connectFailed(text)
        default:
            return ControlConnectError.connectRejected(text)
        }
    }
}
