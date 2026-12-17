import Foundation
import Synchronization

/// Provider 终端通道（协议第 10 节）上的终端后端。行为对齐 `PersistentSSHConnection`：
/// - 连接断了不结束终端：自己重连，按已收到的位置（`start.from`）接回，断开期间的输出按历史补上（`ProviderTerminalStream`）。
///   终端那头什么都不用做，字节流是连续的；中间缺了一段时先复位屏幕（`TerminalReset`）再接着显示。
/// - 终端结束（`exit`、4404 `terminal_gone`、断开即结束的终端断开了）才算结束（`exitStream`）；同一个终端在别处接上
///   （4409 `superseded`）也结束这一个后端，但不自动重连、不当作终端没了。
/// - 按规则停下的（凭据续过仍被拒、路数满了、目标没了……）不自动再试，经 `attention` 交给界面，`retryAfterAttention()` 接着接回。
/// - 关标签、退出 App（`close()`）都发 `terminate` 结束终端：两端都没有跨启动接回 Provider 终端的入口。
///
/// 只断开、不结束的接回只认账户与设备（10.3），所以 App 重新打开后用同一个 `terminal` 编号再建一个后端就接回来了；
/// 这时影子终端是空的，服务端补发它还留着的那段，全部按历史交。
actor ProviderTerminalBackend: ReconnectingTerminalBackend, HostSessionOwning {
    nonisolated struct Options: Equatable, Sendable {
        /// nil = 服务端的默认（`xterm-256color`）。
        var term: String?
        var cwd: String?
        /// nil = 账户的登录 shell。
        var command: String?
        /// 与 SSH 的 PTY 发同一份，程序靠它知道终端支持真彩（`RemoteTrueColor`）。
        var environment: [String: String] = RemoteTrueColor.terminalEnvironmentDictionary
        /// 窗口还没报过尺寸（`resize`）时 PTY 起步的行列数。要和本端影子终端此刻的一样：对面按另一个宽度折行，
        /// 回显和屏幕就对不上（`TrackedRunEchoRewrite` 找不到要改写的那一行）。iOS 的影子终端是 80 × 24。
        var cols: UInt16 = 80
        var rows: UInt16 = 24

        init(term: String? = nil, cwd: String? = nil, command: String? = nil,
             environment: [String: String] = RemoteTrueColor.terminalEnvironmentDictionary) {
            self.term = term
            self.cwd = cwd
            self.command = command
            self.environment = environment
        }
    }

    // MARK: - TerminalBackend

    nonisolated let outputItems: AsyncStream<TerminalOutputItem>
    nonisolated let exitStream: AsyncStream<Void>
    nonisolated let reconnecting: AsyncStream<Bool>
    nonisolated let attention: AsyncStream<String?>
    nonisolated let reconnectFailure: AsyncStream<String?>

    private let items: AsyncStream<TerminalOutputItem>.Continuation
    private let exits: AsyncStream<Void>.Continuation
    private let reconnectingContinuation: AsyncStream<Bool>.Continuation
    private let attentionContinuation: AsyncStream<String?>.Continuation
    private let reconnectFailureContinuation: AsyncStream<String?>.Continuation

    /// 终端在服务端结束了（`exit`、`terminal_gone`、断开即结束的断开了）。之后再开就是新终端。
    nonisolated var hostSessionHasEnded: Bool { flags.withLock { $0.ended } }
    nonisolated var hasAttachedToHostSession: Bool { flags.withLock { $0.attached } }
    /// 服务端给这个终端的编号（`hello.terminal`），以后凭它接回。还没接上过、也没有指定过时为 nil。
    nonisolated var terminal: String? { flags.withLock { $0.terminal } }

    private nonisolated struct Flags {
        var ended = false
        var attached = false
        var terminal: String?
    }

    private nonisolated let flags: Mutex<Flags>

    // MARK: - 配置与状态

    /// 一条二进制消息至多这么大（10 节）。键盘输入按它切。
    static let maxMessageBytes = 64 * 1024
    /// 第一次接入之前，暂时性的失败（连不上、5xx）至多等这么多次：界面还停在「正在连接」，不能一直退避下去。
    static let firstAttachWaits = 4
    /// 握手之后这么久没有等到 `hello` 就当这条连接不通。
    static let helloTimeout: TimeInterval = 15
    /// `close()` 发了 `terminate` 之后，至多等服务端这么久自己关。
    static let terminateGrace: TimeInterval = 3

    private nonisolated enum Phase {
        case idle, connecting, attached, reconnecting, ended
    }

    /// 一条连接是怎么没的。
    private nonisolated enum Ending {
        /// `afterStart`：在发出 `start` 之后没的（不是握手被拒、开通道失败）。
        case closed(code: Int?, notice: ProviderStreamNotice?, afterStart: Bool)
        case exited
        case request(ProviderError)
    }

    /// 一次连接没了之后接下来做什么。
    private nonisolated enum Next {
        case retry
        /// 终端结束了。
        case ended
        case superseded
        /// 按规则停下，不自动再试。
        case stop(ProviderChannelError)
        /// 本端关掉了。
        case closed
    }

    private let opener: any ProviderChannelOpener
    private let options: Options
    /// 退避用的「等一阵」，测试换成不等的。
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private var phase = Phase.idle
    private var isClosed = false
    private var didFinishStreams = false
    private var socket: (any ProviderSocket)?
    private var stream = ProviderTerminalStream()
    private var detachSeconds: Int?
    private var cols: UInt16
    private var rows: UInt16
    private var busy: Bool?
    private var cwd: String?
    private var home: String?
    private var supervisor: Task<Void, Never>?
    private var waiting: Task<Void, Never>?
    private var attentionWaiter: CheckedContinuation<Void, Never>?
    private var isRechecking = false
    private var backoff = ProviderBackoff()
    private var credentialRetried = false
    private var internalErrors = 0

    /// - Parameter terminal: 接回一个已有的终端；nil = 开一个新的。
    init(opener: any ProviderChannelOpener, terminal: String? = nil, options: Options = Options(),
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.opener = opener
        self.options = options
        cols = options.cols
        rows = options.rows
        self.sleep = sleep
        flags = Mutex(Flags(terminal: terminal))
        (outputItems, items) = AsyncStream.makeStream(of: TerminalOutputItem.self)
        (exitStream, exits) = AsyncStream.makeStream(of: Void.self)
        (reconnecting, reconnectingContinuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        (attention, attentionContinuation) = AsyncStream.makeStream(of: String?.self, bufferingPolicy: .bufferingNewest(1))
        (reconnectFailure, reconnectFailureContinuation) = AsyncStream.makeStream(of: String?.self,
                                                                                  bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: - connect

    /// 第一次接上（等到 `hello`）才返回。停下的、终端已经没了的直接抛；暂时性的失败退避几次再抛。
    func connect() async throws {
        guard phase == .idle, !isClosed else { throw ProviderChannelError.disconnected }
        phase = .connecting
        var lastError = ProviderChannelError.disconnected
        var waits = 0
        while true {
            let ending: Ending
            switch await attach() {
            case .attached(let socket):
                supervisor = Task { await self.supervise(socket) }
                return
            case .failed(let failed):
                ending = failed
            }
            if case .request(let error) = ending { lastError = .from(error) }
            let next: Next
            if isClosed {
                next = .closed
            } else if waits >= Self.firstAttachWaits, Self.waitsBeforeRetry(ending) {
                next = .stop(lastError)
            } else {
                if Self.waitsBeforeRetry(ending) { waits += 1 }
                next = await recover(from: ending, wasAttached: false)
            }
            switch next {
            case .retry:
                continue
            case .ended:
                flags.withLock { $0.ended = true }
                finishStreams()
                throw ProviderChannelError.terminalGone
            case .superseded:
                finishStreams()
                throw ProviderChannelError.superseded
            case .stop(let error):
                finishStreams()
                throw error
            case .closed:
                finishStreams()
                throw ProviderChannelError.disconnected
            }
        }
    }

    /// 这一种结束之后是不是要先等一阵（退避）再连。只有这种才算进第一次接入的次数里。
    private nonisolated static func waitsBeforeRetry(_ ending: Ending) -> Bool {
        switch ending {
        case .exited: return false
        case .request(let error): return error.isTransient
        case .closed(let code, let notice, let afterStart):
            if case .then(let reconnect) = ProviderChannelVerdict.after(.terminal, closeCode: code, notice: notice,
                                                                         credentialRetried: false, afterStart: afterStart) {
                return reconnect == .backoff || reconnect == .backoffLimited
            }
            return false
        }
    }

    // MARK: - 一条连接

    private nonisolated enum Attempt {
        case attached(any ProviderSocket)
        case failed(Ending)
    }

    private nonisolated struct Start: Encodable {
        let t = "start"
        let `protocol` = ProviderProtocol.version
        var cols: Int
        var rows: Int
        var term: String?
        var terminal: String?
        var from: UInt64?
        var cwd: String?
        var command: String?
        var env: [String: String]?
    }

    /// 开一条连接，发 `start`，等到 `hello`。
    private func attach() async -> Attempt {
        let socket: any ProviderSocket
        do {
            socket = try await opener.open(.terminal)
        } catch {
            switch ProviderChannelVerdict.closeCode(forOpenFailure: error) {
            case .success(let code): return .failed(.closed(code: code, notice: nil, afterStart: false))
            case .failure(let error): return .failed(.request(error))
            }
        }
        guard !isClosed else {
            socket.close()
            return .failed(.closed(code: nil, notice: nil, afterStart: false))
        }
        self.socket = socket
        let reattaching = terminal
        var start = Start(cols: Int(cols), rows: Int(rows), term: options.term, terminal: reattaching, from: stream.from)
        if reattaching == nil {
            start.cwd = options.cwd
            start.command = options.command
            start.env = options.environment.isEmpty ? nil : options.environment
        }
        // 时限用真的时钟（注入的 `sleep` 只管退避）。
        let timeout = Task {
            guard (try? await Task.sleep(for: .seconds(Self.helloTimeout))) != nil else { return }
            socket.close()
        }
        defer { timeout.cancel() }
        do {
            try await socket.send(ProviderChannelJSON.text(start))
        } catch {
            return .failed(release(socket, ending: Self.ending(of: error, notice: nil)))
        }
        var notice: ProviderStreamNotice?
        while true {
            let message: ProviderSocketMessage
            do {
                message = try await socket.receive()
            } catch {
                return .failed(release(socket, ending: Self.ending(of: error, notice: notice)))
            }
            // `hello` 之前不该有输出；有也不知道它的编号，丢掉。
            guard case .text(let text) = message, let parsed = ProviderChannelText.parse(text) else { continue }
            if let received = parsed.notice { notice = received }
            if parsed.t == "hello" {
                didAttach(parsed)
                return .attached(socket)
            }
        }
    }

    /// 同一时刻只有一条连接，用完就放掉。
    private func release(_ socket: any ProviderSocket, ending: Ending) -> Ending {
        socket.close()
        self.socket = nil
        return ending
    }

    private nonisolated static func ending(of error: any Error, notice: ProviderStreamNotice?) -> Ending {
        if case ProviderSocketError.closed(let code) = error { return .closed(code: code, notice: notice, afterStart: true) }
        return .closed(code: nil, notice: notice, afterStart: true)
    }

    private func didAttach(_ hello: ProviderChannelText) {
        let wasReconnecting = phase == .reconnecting
        phase = .attached
        detachSeconds = hello.detachSeconds
        flags.withLock {
            $0.attached = true
            if let terminal = hello.terminal, !terminal.isEmpty { $0.terminal = terminal }
        }
        backoff.reset()
        credentialRetried = false
        internalErrors = 0
        let offset = hello.offset ?? 0
        switch stream.begin(offset: offset, end: hello.end ?? offset) {
        case .continuous:
            break
        case .gap:
            // 离开期间的输出超过了服务端留着的那段：中间缺了一块。先复位屏幕再接着显示，并说一声。
            let notice = String(localized: "断开期间输出过多，较早内容已丢弃")
            items.yield(.history(TerminalReset.bytes + Data("\u{1b}[2m[\(notice)]\u{1b}[0m\r\n".utf8)))
        case .rewound:
            // 服务端从前面一点重新给：复位之后整段重新画一遍，什么都没丢。
            items.yield(.history(TerminalReset.bytes))
        }
        if wasReconnecting {
            reconnectingContinuation.yield(false)
            reconnectFailureContinuation.yield(nil)
        }
    }

    /// 收这条连接上的消息，直到它没了。
    private func serve(_ socket: any ProviderSocket) async -> Ending {
        var notice: ProviderStreamNotice?
        var exited = false
        while true {
            let message: ProviderSocketMessage
            do {
                message = try await socket.receive()
            } catch {
                let ending = exited ? .exited : Self.ending(of: error, notice: notice)
                return release(socket, ending: ending)
            }
            switch message {
            case .binary(let data):
                let split = stream.take(data)
                if !split.history.isEmpty { items.yield(.history(split.history)) }
                if !split.live.isEmpty { items.yield(.bytes(split.live)) }
            case .text(let text):
                guard let parsed = ProviderChannelText.parse(text) else { continue }
                switch parsed.t {
                case "state":
                    if let value = parsed.busy { busy = value }
                    if let value = parsed.cwd { cwd = value }
                    if let value = parsed.home { home = value }
                case "exit":
                    exited = true
                case "unavailable":
                    notice = parsed.notice
                default:
                    break
                }
            }
        }
    }

    // MARK: - 断了以后

    /// 一条连接接一条连接地跑，直到终端结束或这个后端被关掉。
    private func supervise(_ first: any ProviderSocket) async {
        var ending = await serve(first)
        var wasAttached = true
        while true {
            if !isClosed, phase == .attached {
                phase = .reconnecting
                reconnectingContinuation.yield(true)
            }
            switch await recover(from: ending, wasAttached: wasAttached) {
            case .retry:
                break
            case .ended:
                flags.withLock { $0.ended = true }
                return finishStreams()
            case .superseded, .closed:
                return finishStreams()
            case .stop(let error):
                // 终端可能还在服务端（`detachSeconds` 之内）：停下等用户，不结束。
                reconnectFailureContinuation.yield(nil)
                await waitForUser(error.localizedDescription)
                guard !isClosed else { return finishStreams() }
            }
            switch await attach() {
            case .attached(let socket):
                ending = await serve(socket)
                wasAttached = true
            case .failed(let failed):
                ending = failed
                wasAttached = false
                if !isClosed { reconnectFailureContinuation.yield(Self.describe(failed)) }
            }
        }
    }

    /// 按协议的规则决定接下来做什么；要续凭据、要等的，在这里做完再返回。
    private func recover(from ending: Ending, wasAttached: Bool) async -> Next {
        guard !isClosed else { return .closed }
        let verdict: ProviderChannelVerdict
        var detail: String?
        var closeCode: Int?
        switch ending {
        case .exited:
            return .ended
        case .request(let error):
            guard error.isTransient else { return .stop(.from(error)) }
            verdict = .then(.backoff)
        case .closed(let code, let notice, let afterStart):
            // 断开即结束（`detachSeconds` 为 0）：这条连接一断，服务端就结束了终端。
            if wasAttached, detachSeconds == 0 { return .ended }
            verdict = .after(.terminal, closeCode: code, notice: notice, credentialRetried: credentialRetried,
                             afterStart: afterStart)
            detail = notice?.message
            closeCode = code
        }
        switch verdict {
        case .terminalGone:
            return .ended
        case .startFailed:
            return .stop(.startFailed(.terminal, detail: detail))
        case .superseded:
            return .superseded
        case .then(let reconnect):
            switch reconnect {
            case .stop(let reason):
                return .stop(.stopped(reason, detail: detail))
            case .now:
                return .retry
            case .afterRenew:
                credentialRetried = closeCode == 4401
                do {
                    try await opener.renewCredential()
                } catch let error as ProviderError where !error.isTransient {
                    return .stop(.from(error))
                } catch {
                    await wait(backoff.next())
                }
                return isClosed ? .closed : .retry
            case .backoffLimited:
                internalErrors += 1
                if internalErrors >= 3 { return .stop(.stopped(.failed, detail: detail)) }
                await wait(backoff.next())
                return isClosed ? .closed : .retry
            case .backoff, .whenResumed, .withoutCurrentCodec:
                await wait(backoff.next())
                return isClosed ? .closed : .retry
            }
        }
    }

    private nonisolated static func describe(_ ending: Ending) -> String {
        switch ending {
        case .request(let error): return ProviderChannelError.from(error).localizedDescription
        case .closed(_, let notice?, _) where !(notice.message ?? "").isEmpty: return notice.message ?? ""
        case .closed, .exited: return ProviderChannelError.disconnected.localizedDescription
        }
    }

    /// 等一阵再试。`close()`、回前台、网络刚变时提前叫醒。
    private func wait(_ delay: TimeInterval) async {
        let task = Task { [sleep] in _ = try? await sleep(delay) }
        waiting = task
        await task.value
        waiting = nil
    }

    private func waitForUser(_ reason: String) async {
        attentionContinuation.yield(reason)
        await withCheckedContinuation { attentionWaiter = $0 }
        attentionContinuation.yield(nil)
        backoff.reset()
        credentialRetried = false
        internalErrors = 0
    }

    func retryAfterAttention() async {
        attentionWaiter?.resume()
        attentionWaiter = nil
    }

    private func finishStreams() {
        guard !didFinishStreams else { return }
        didFinishStreams = true
        phase = .ended
        exits.yield(())
        exits.finish()
        items.finish()
        reconnectingContinuation.finish()
        attentionContinuation.finish()
        reconnectFailureContinuation.finish()
    }

    // MARK: - write / resize / close

    /// 断开期间的按键不留着补发（10.3）：断线时打的字过一阵突然在目标上执行，比丢掉更糟。
    func write(_ data: Data) async {
        guard phase == .attached, let socket else { return }
        var start = data.startIndex
        while start < data.endIndex {
            let end = data.index(start, offsetBy: Self.maxMessageBytes, limitedBy: data.endIndex) ?? data.endIndex
            guard (try? await socket.send(Data(data[start..<end]))) != nil else { return }
            start = end
        }
    }

    private nonisolated struct Resize: Encodable {
        let t = "resize"
        var cols: Int
        var rows: Int
    }

    func resize(cols: UInt16, rows: UInt16) async {
        self.cols = min(max(cols, 1), 4096)
        self.rows = min(max(rows, 1), 4096)
        guard phase == .attached, let socket else { return }
        try? await socket.send(ProviderChannelJSON.text(Resize(cols: Int(self.cols), rows: Int(self.rows))))
    }

    /// 关标签：结束服务端的终端。连不上的时候另开一条连接去结束它，成不成都不等。
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        wakeEverything()
        if phase == .attached, let socket {
            try? await socket.send(ProviderChannelJSON.bare("terminate"))
            // 服务端结束终端后发 `exit` 再关；等不到（连接其实已经半死）就自己关。
            let closer = Task {
                guard (try? await Task.sleep(for: .seconds(Self.terminateGrace))) != nil else { return }
                socket.close()
            }
            await supervisor?.value
            closer.cancel()
        } else {
            socket?.close()
            if let terminal { endInBackground(terminal) }
            await supervisor?.value
        }
        finishStreams()
    }

    private func wakeEverything() {
        waiting?.cancel()
        attentionWaiter?.resume()
        attentionWaiter = nil
    }

    /// 关标签时没接着：另开一条连接接上这个终端，再叫它结束。
    private nonisolated func endInBackground(_ terminal: String) {
        let opener = opener
        Task.detached {
            _ = await BoundedTask.run(timeout: .seconds(30)) {
                guard let socket = try? await opener.open(.terminal) else { return }
                defer { socket.close() }
                let start = Start(cols: 80, rows: 24, terminal: terminal)
                guard (try? await socket.send(ProviderChannelJSON.text(start))) != nil,
                      (try? await socket.send(ProviderChannelJSON.bare("terminate"))) != nil else { return }
                // 等服务端关：读到出错为止（补发的输出丢掉）。
                while (try? await socket.receive()) != nil {}
            }
        }
    }

    // MARK: - 存活探测

    /// 看门狗（唤醒、网络恢复）调。判死就关掉连接，重连由 `supervise` 接手；正在等重连的话马上再试。
    func verifyConnectionAlive() async -> Bool {
        guard !isClosed else { return false }
        guard phase == .attached, let socket else {
            waiting?.cancel()
            return true
        }
        return await probe(socket, timeout: .seconds(5))
    }

    /// 回前台、网络刚变：原来那块网卡没了就直接断开重连；否则 2 秒探一次。判错了只是多重连一次。
    func recheckAfterDisruption(lostInterface: Bool) async {
        guard !isClosed else { return }
        guard phase == .attached, let socket else {
            backoff.reset()
            waiting?.cancel()
            return
        }
        if lostInterface {
            socket.close()
            return
        }
        guard !isRechecking else { return }
        isRechecking = true
        _ = await probe(socket, timeout: .seconds(2))
        isRechecking = false
    }

    private func probe(_ socket: any ProviderSocket, timeout: Duration) async -> Bool {
        let alive = await BoundedTask.run(timeout: timeout) { (try? await socket.ping()) != nil }
        if alive != true { socket.close() }
        return alive == true
    }

    // MARK: - 前台进程

    /// 服务端的 `state`（10.2，可以不实现）：没报过就判断不了。
    func foregroundActivity() async -> TerminalActivity {
        switch busy {
        case true?: return .running(nil)
        case false?: return .idle
        case nil: return .unknown
        }
    }

    func foregroundDirectories() async -> RemoteForegroundDirectories? {
        guard cwd != nil || home != nil else { return nil }
        return RemoteForegroundDirectories(workingDirectory: cwd, home: home)
    }
}
