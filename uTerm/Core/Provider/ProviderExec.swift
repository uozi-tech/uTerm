import Foundation
import NIOCore
import Synchronization
import USSHKit

/// 命令的一块输出（协议第 12 节：第一个字节是来源）。
nonisolated enum ProviderExecOutput: Equatable, Sendable {
    case stdout(Data)
    case stderr(Data)

    var data: Data {
        switch self {
        case .stdout(let data), .stderr(let data): return data
        }
    }
}

/// 发给命令整个进程组的信号（第 12 节的 `signal.name`）。
nonisolated enum ProviderExecSignal: String, Sendable {
    case int = "INT", term = "TERM", kill = "KILL", hup = "HUP"
}

/// Provider 的命令通道（`exec-v1`）：一条连接跑一条命令，没有终端。
///
/// 退出状态用 USSHCore 的 `SSHExitStatus`，非零退出时便捷入口抛的也是 `SSHCommandError.nonZeroExit`、输出超限抛
/// `outputTooLarge`：上层（`SSHCommandExecutor`、`SupervisedExec`、遥测、文件浏览器的 `exec`）对 SSH 怎么写的，
/// 对这里照样成立，套成 `ControlExecChannel` 只要加一个空的 `close()`。
nonisolated struct ProviderExec: Sendable {
    let opener: any ProviderChannelOpener

    /// 第 12 节：`command` 至多 1 MiB。
    static let maxCommandBytes = 1 << 20
    /// 标准输入一条消息至多这么大（与服务端发的输出同一个上限）。
    static let maxMessageBytes = 64 * 1024
    /// 便捷入口 `exec` 至多收这么多字节的输出，同 SSH 的 `ConnectedClient.exec`。
    static let collectLimit = 64_000

    init(opener: any ProviderChannelOpener) {
        self.opener = opener
    }

    /// 起一条命令，等到 `hello`（命令起来了）才返回。还没起来就断了、凭据被拒的，在这里续一次 / 重试一次，
    /// 起来之后断了的不重试：再发一遍等于跑两次。
    /// - Parameter stdin: true = 之后要经 `write` / `closeInput` 送标准输入；false = 标准输入是 `/dev/null`。
    /// - Parameter sudo: true = 由 Provider 侧以 sudo 提权执行（仅对声明了 `sudo` feature 的目标）。
    func start(_ command: String, cwd: String? = nil, stdin: Bool = false, sudo: Bool = false) async throws -> ProviderExecCall {
        guard command.utf8.count <= Self.maxCommandBytes else { throw ProviderChannelError.commandTooLong }
        return try await opener.openChannel(.exec) { socket in
            try await ProviderExecCall.start(on: socket, command: command, cwd: cwd, stdin: stdin, sudo: sudo)
        }
    }

    /// 跑完一条命令：每块输出回调一次，返回退出状态（非零退出不是错误）。任务被取消时给命令的进程组发 TERM、断开，
    /// 抛 `CancellationError`（服务端随后补 HUP / KILL）。
    func run(_ command: String, cwd: String? = nil, stdin: Data? = nil, sudo: Bool = false,
             onOutput: @escaping @Sendable (ProviderExecOutput) -> Void) async throws -> SSHExitStatus {
        let call = try await start(command, cwd: cwd, stdin: stdin != nil, sudo: sudo)
        do {
            return try await withTaskCancellationHandler {
                if let stdin {
                    try await call.write(stdin)
                    try await call.closeInput()
                }
                for try await chunk in call.output { onOutput(chunk) }
                return try await call.exitStatus()
            } onCancel: {
                call.cancel()
            }
        } catch {
            // 取消时连接是本端关的，读到的是「断开」：按取消报。
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    // MARK: - 与 SSH 同样的契约

    /// 跑一条命令，标准输出与标准错误按到达顺序合在一起返回，至多 64 000 字节。
    /// 非零退出抛 `SSHCommandError.nonZeroExit`（带已收的输出），超限抛 `SSHCommandError.outputTooLarge`（命令被结束）。
    func exec(_ command: String) async throws -> String {
        let call = try await start(command)
        var collected = Data()
        do {
            try await withTaskCancellationHandler {
                for try await chunk in call.output {
                    guard collected.count + chunk.data.count <= Self.collectLimit else {
                        throw SSHCommandError.outputTooLarge(limit: Self.collectLimit)
                    }
                    collected.append(chunk.data)
                }
            } onCancel: {
                call.cancel()
            }
            // `output` 的迭代被取消时直接结束、不抛错：按取消报，别让调用方以为是断线。
            try Task.checkCancellation()
        } catch {
            call.cancel()
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        let status = try await call.exitStatus()
        guard status.isSuccess else { throw SSHCommandError.nonZeroExit(status, output: ByteBuffer(bytes: collected)) }
        return String(decoding: collected, as: UTF8.self)
    }

    /// 流式：标准输出与标准错误每到一块就交给 `onOutput`，命令结束才返回；非零退出在末尾抛
    /// `SSHCommandError.nonZeroExit`（`output` 为空，输出已经交出去了）。`stdin` 非 nil 时先写完再发 EOF。
    func execStreaming(_ command: String, stdin: Data?, onOutput: @escaping @Sendable (Data) -> Void) async throws {
        let status = try await run(command, stdin: stdin) { onOutput($0.data) }
        guard status.isSuccess else { throw SSHCommandError.nonZeroExit(status, output: ByteBuffer()) }
    }

    func execStreaming(_ command: String, onOutput: @escaping @Sendable (Data) -> Void) async throws {
        try await execStreaming(command, stdin: nil, onOutput: onOutput)
    }
}

/// 跑着的一条命令。输出只能有一个消费者，按需从连接上读（读得慢，服务端就发得慢，内存里不攒）；
/// 读到 `exit`（输出已经发完）就结束，之后 `exitStatus()` 才有结果，所以要拿退出状态必须先把 `output` 读完。
nonisolated final class ProviderExecCall: Sendable {
    private let socket: any ProviderSocket
    private let acceptsInput: Bool
    private let state = Mutex(State())

    private nonisolated struct State {
        var notice: ProviderStreamNotice?
        var result: Result<SSHExitStatus, ProviderChannelError>?
        var waiters: [CheckedContinuation<Result<SSHExitStatus, ProviderChannelError>, Never>] = []
    }

    private init(socket: any ProviderSocket, acceptsInput: Bool) {
        self.socket = socket
        self.acceptsInput = acceptsInput
    }

    var output: AsyncThrowingStream<ProviderExecOutput, any Error> {
        AsyncThrowingStream(unfolding: { try await self.nextOutput() })
    }

    private nonisolated struct Start: Encodable {
        let t = "start"
        let `protocol` = ProviderProtocol.version
        var command: String
        var cwd: String?
        var stdin: Bool
        var sudo: Bool?
    }

    private nonisolated struct Signal: Encodable {
        let t = "signal"
        var name: String
    }

    static func start(on socket: any ProviderSocket, command: String, cwd: String?, stdin: Bool, sudo: Bool = false) async throws -> ProviderExecCall {
        do {
            try await socket.send(ProviderChannelJSON.text(Start(command: command, cwd: cwd, stdin: stdin, sudo: sudo ? true : nil)))
        } catch {
            socket.close()
            throw ProviderChannelNotReady(code: Self.closeCode(of: error), notice: nil)
        }
        var notice: ProviderStreamNotice?
        while true {
            let message: ProviderSocketMessage
            do {
                message = try await withTaskCancellationHandler {
                    try await socket.receive()
                } onCancel: {
                    // 命令可能已经起来了（`hello` 还在路上）：同样先叫它停。
                    terminate(socket)
                }
            } catch {
                socket.close()
                try Task.checkCancellation()
                throw ProviderChannelNotReady(code: Self.closeCode(of: error), notice: notice, mayHaveStarted: true)
            }
            guard case .text(let text) = message, let parsed = ProviderChannelText.parse(text) else { continue }
            if let received = parsed.notice { notice = received }
            if parsed.t == "hello" { break }
        }
        return ProviderExecCall(socket: socket, acceptsInput: stdin)
    }

    private static func closeCode(of error: any Error) -> Int? {
        if case ProviderSocketError.closed(let code) = error { return code }
        return nil
    }

    /// 下一块输出；读到 `exit` 返回 nil。没有 `exit` 就断了：命令的结果不知道，按连接断了（或服务端说的原因）抛。
    private func nextOutput() async throws -> ProviderExecOutput? {
        while state.withLock({ $0.result == nil }) {
            let message: ProviderSocketMessage
            do {
                message = try await socket.receive()
            } catch {
                let notice = state.withLock { $0.notice }
                let failure = Self.failure(closeCode: Self.closeCode(of: error), notice: notice)
                finish(.failure(failure))
                throw failure
            }
            switch message {
            case .binary(let data):
                guard let source = data.first else { continue }
                let body = Data(data.dropFirst())
                switch source {
                case 1: return .stdout(body)
                case 2: return .stderr(body)
                default: continue
                }
            case .text(let text):
                guard let parsed = ProviderChannelText.parse(text) else { continue }
                switch parsed.t {
                case "exit":
                    if let name = parsed.signal {
                        finish(.success(.signaled(SSHExitSignal(name: name, coreDumped: false, message: ""))))
                    } else if let code = parsed.code {
                        finish(.success(.exited(code)))
                    } else {
                        finish(.success(.unknown))
                    }
                case "unavailable":
                    let notice = parsed.notice
                    state.withLock { $0.notice = notice }
                default:
                    continue
                }
            }
        }
        return nil
    }

    /// 结果定下来了：放掉连接（输出已经发完，服务端随后自己也关），叫醒等退出状态的。
    private func finish(_ result: Result<SSHExitStatus, ProviderChannelError>) {
        let waiting = state.withLock { state -> [CheckedContinuation<Result<SSHExitStatus, ProviderChannelError>, Never>] in
            guard state.result == nil else { return [] }
            state.result = result
            defer { state.waiters = [] }
            return state.waiters
        }
        socket.close()
        waiting.forEach { $0.resume(returning: result) }
    }

    private static func failure(closeCode: Int?, notice: ProviderStreamNotice?) -> ProviderChannelError {
        switch ProviderChannelVerdict.after(.exec, closeCode: closeCode, notice: notice, credentialRetried: true,
                                            afterStart: true) {
        case .startFailed: return .startFailed(.exec, detail: notice?.message)
        case .then(.stop(let reason)): return .stopped(reason, detail: notice?.message)
        default: return .disconnected
        }
    }

    /// 写标准输入。起命令时没说要（`stdin: false`）就不能写。
    func write(_ data: Data) async throws {
        guard acceptsInput else { throw SSHCommandExecutor.InputUnsupported() }
        var start = data.startIndex
        while start < data.endIndex {
            let end = data.index(start, offsetBy: ProviderExec.maxMessageBytes, limitedBy: data.endIndex) ?? data.endIndex
            try await send(.binary(Data(data[start..<end])))
            start = end
        }
    }

    /// 标准输入到头了。
    func closeInput() async throws {
        guard acceptsInput else { return }
        try await send(.text(ProviderChannelJSON.bare("eof")))
    }

    func signal(_ signal: ProviderExecSignal) async throws {
        try await send(.text(ProviderChannelJSON.text(Signal(name: signal.rawValue))))
    }

    private func send(_ message: ProviderSocketMessage) async throws {
        do {
            switch message {
            case .text(let text): try await socket.send(text)
            case .binary(let data): try await socket.send(data)
            }
        } catch {
            throw ProviderChannelError.disconnected
        }
    }

    /// 不等了：给进程组发 TERM，断开（服务端随后对还在的发 HUP，5 秒后 KILL）。可以在任何线程调。
    func cancel() {
        // 发完 TERM 再把结果定成「断开」：读输出的那一侧被取消之后不会再读到连接结束（`output` 的迭代一被取消
        // 就返回 nil），不在这里定下来，`exitStatus()` 就永远等着。
        let socket = self.socket
        Task {
            try? await socket.send(ProviderChannelJSON.text(Signal(name: ProviderExecSignal.term.rawValue)))
            self.finish(.failure(.disconnected))
        }
    }

    private static func terminate(_ socket: any ProviderSocket) {
        Task {
            try? await socket.send(ProviderChannelJSON.text(Signal(name: ProviderExecSignal.term.rawValue)))
            socket.close()
        }
    }

    /// 读完 `output` 之后的结果；还没读完就等。
    func exitStatus() async throws -> SSHExitStatus {
        let result = await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Result<SSHExitStatus, ProviderChannelError>? in
                if let result = state.result { return result }
                state.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
        return try result.get()
    }
}
