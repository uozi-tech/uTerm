import Foundation
import Synchronization
import Crypto
import NIOCore
import USSHKit

/// `TerminalBackend` 的 SSH 实现 —— 基于 USSHCore（经 USSHKit）。
///
/// 直连路径（本任务）：连接 `profile.host:profile.port`，开启交互式 PTY shell，
/// 把 stdout/stderr 泵入 `outputItems`，shell 结束时在 `exitStream` 产出一个元素。
///
/// 跳板机路径（Task 9）：`profile.jumpHost != nil` 时先连跳板机，再用
/// `jump(to:)` 在跳板机连接上开 `direct-tcpip` 通道并完成第二次握手得到目标客户端，
/// 在目标上开 PTY shell。teardown 先关目标、再关跳板机。`jumpHost` 已配置但缺少
/// `jumpHostAuth` 时抛 `jumpHostFailed`，绝不静默回退到直连。
///
/// ## withPTY 作用域闭包的接线方式
/// `withPTY` 在闭包返回时就关闭通道，所以会话期间必须把闭包"挂起"。做法：在一个独立
/// `Task`（`sessionTask`）里调用 `withPTY`，闭包内：
///   1. 把 shell 句柄写入 `SessionState`（线程安全盒子），并启动单一 drain 任务，
///      使 `write`/`resize` 生效；
///   2. 用 `TaskGroup` 跑两个子任务：一个泵出站输出，一个 `await` close 信号；
///   3. `group.next()` 在任一子任务结束时返回 —— 远端 shell 退出（输出泵结束）
///      或本地 `close()`（close 信号 resume）都会让闭包退出，从而关闭通道。
/// `SessionState` 用 `Mutex` 保护，因此可以安全地从 `withPTY` 的非隔离闭包里访问。
///
/// ## stdin 字节顺序保证（C1）
/// 所有 stdin 写入与 resize 都进入 `SessionState` 的单一有序 FIFO 队列，由唯一一个
/// drain 任务串行消费 —— 每个操作 `await` 完成后才处理下一个。writer 就绪前积压的
/// 操作与就绪后的新操作进同一队列，因此从"调用 write/resize"到"writer.write"
/// 只有一条有序路径，绝不会乱序。
actor SSHConnection: TerminalImageReceiving, TerminalVideoReceiving, TerminalTrueColorConfiguring {

    enum SSHConnectionError: Error, LocalizedError {
        case notConnected
        case alreadyClosed
        case connectFailed(String)
        /// 服务端拒绝了凭据。单独成一种，命令行据此报 `auth_failed`，不靠匹配消息文字。
        case authenticationFailed(String)
        /// 握手没成（协议错误、与服务器没有共同支持的算法）：配置问题，重连不会好。显示同 `connectFailed`。
        case handshakeFailed(String)
        /// 主机密钥被拒绝（用户拒绝、严格模式下不认识、等确认超时）。显示同以前的
        /// `connectFailed("主机密钥被拒绝：…")`；单列是为了重连逻辑不在它上面打转。
        case hostKeyRejected(String)
        /// 经跳板机没连上。`cause` 说是哪一跳、哪一类的问题：不是网络问题时（认证、主机密钥、握手）和直连一样
        /// 「重试也不会好」，重连逻辑不在它上面打转。
        case jumpHostFailed(String, cause: JumpHostFailureCause = .unreachable)
        /// 这一跳以前用现代算法连上过，这次只肯用 SHA-1 时代的旧算法，用户（或不能问用户的调用方）没有同意
        /// （`LegacyAlgorithmGate`）。经跳板机时哪一跳都归到这里（`refusal.isJumpHost` 说是哪一跳）。
        /// 是用户自己的决定，重连也只会再问一遍，所以和认证失败一样「重试也不会好」。
        case weakAlgorithmsDeclined(LegacyAlgorithmRefusal)

        var errorDescription: String? {
            switch self {
            case .notConnected:
                return String(localized: "SSH 连接尚未建立")
            case .alreadyClosed:
                return String(localized: "SSH 连接已关闭，无法再次连接")
            case .connectFailed(let message), .handshakeFailed(let message):
                return String(localized: "SSH 连接失败：\(message)")
            case .hostKeyRejected(let message):
                return String(localized: "SSH 连接失败：\(String(localized: "主机密钥被拒绝：\(message)"))")
            case .authenticationFailed(let message):
                return String(localized: "SSH 连接失败：认证失败：\(message)")
            case .jumpHostFailed(let message, _):
                return String(localized: "跳板机连接失败：\(message)")
            case .weakAlgorithmsDeclined(let refusal):
                return refusal.message
            }
        }
    }

    // MARK: - TerminalBackend

    nonisolated var outputItems: AsyncStream<TerminalOutputItem> { output.items }
    nonisolated let exitStream: AsyncStream<Void>

    private nonisolated let output = TerminalByteOutput()
    private let exitContinuation: AsyncStream<Void>.Continuation

    // MARK: - 配置

    /// `ServerProfile` 的不可变值快照。`ServerProfile` 是 SwiftData `@Model`，
    /// 非 `Sendable`；`TerminalPaneView`（`@MainActor` 的 `View`）持有的
    /// `profile` 因此是主 actor 隔离的，不能直接"sending"进 actor。
    /// 调用方在自身隔离域内用此快照摘取本类需要的标量字段 —— 快照是
    /// `Sendable` 值类型，可安全跨入 `SSHConnection` actor。
    struct ProfileSnapshot: Sendable {
        let host: String
        let port: Int
        let jumpHost: JumpHostSnapshot?
        /// 前置 VPN（连第一跳之前先建的 IPsec 隧道）。
        let vpn: VPNSnapshot?

        struct JumpHostSnapshot: Sendable {
            let host: String
            let port: Int
        }

        /// 从 `ServerProfile` 模型摘取快照。在调用方所属隔离域内同步执行。
        init(_ profile: ServerProfile) {
            self.host = profile.host
            self.port = profile.port
            self.jumpHost = profile.jumpHost.map {
                JumpHostSnapshot(host: $0.host, port: $0.port)
            }
            self.vpn = VPNSnapshot.forHost(profile)
        }

        /// 直接用标量字段构造快照。给「编辑表单测试连接」用 —— 此时用户尚未保存，
        /// 没有可摘取的 `ServerProfile`，需用表单当前输入的 host/port/跳板机直接建快照。
        init(host: String, port: Int, jumpHost: JumpHostSnapshot?, vpn: VPNSnapshot? = nil) {
            self.host = host
            self.port = port
            self.jumpHost = jumpHost
            self.vpn = vpn
        }
    }

    private let profile: ProfileSnapshot
    private let auth: ResolvedAuth
    private let jumpHostAuth: ResolvedAuth?

    /// 主机密钥 TOFU 校验：known-hosts 存储 / 决策 actor，以及征询用户的注入闭包。
    /// 两者均 `Sendable`，可安全跨入本 actor，并被 `HostKeyValidationDelegate` 捕获。
    private let hostKeyVerifier: HostKeyVerifier
    private let hostKeyApprover: @Sendable (HostKeyChallenge) async -> Bool

    // MARK: - 运行时状态

    /// 跨 actor / withPTY 闭包共享的会话状态盒子（自带 `Mutex`，`Sendable`）。
    private let state = SessionState()
    /// 会话任务。它在内部以强引用本地副本持有目标 / 跳板机 `SSHClient`，
    /// 并独占负责其 teardown（先关目标、再关跳板机）—— 因此 actor 本身
    /// 不再单独存储 `SSHClient`：那会让非 `Sendable` 的 `SSHClient` 既被
    /// actor 隔离持有、又被并发的 `sessionTask` 捕获，触发 Swift 6 数据竞争
    /// 诊断。会话任务的强本地副本已保证客户端在整个会话期间存活（I1）。
    private var sessionTask: Task<Void, Never>?
    private var isClosed = false
    /// 连接成功后保留的客户端束引用，供存活探测（`verifyConnectionAlive`）在
    /// 既有连接上开一次性 exec channel。teardown 仍由 `sessionTask` 的强本地
    /// 副本独占负责 —— 此引用只用于探测与探测判死后的强制关闭（幂等）。
    private var connectedClient: ConnectedClient?
    /// 认出来的本会话 pty（`pts/3`）。一个通道的 pty 终身不变，认一次就够。
    private var identifiedTTY: String?

    /// `connect` 前 `resize` 被调用时记下，用作 PTY 初始尺寸。
    /// connect 之后的 resize 走有序发送路径（C1/M2），不再读这两个字段。
    private var pendingCols: UInt16 = 80
    private var pendingRows: UInt16 = 24
    private var didConnect = false

    // MARK: - PTY 环境变量

    /// 开 PTY 时随通道发出的 `env` 请求（在 pty-req / shell 之前发）。
    ///
    /// 不发 `LANG` 时远端登录 shell 落在 C/POSIX locale，`less`/`man` 这类按
    /// locale 判断可打印性的程序会把 UTF-8 字节逐个反显成 `<E5><BC><80>`，
    /// 中文全部不可读（终端这侧的解码是好的，字节也完整）。系统 `ssh` 不犯这个
    /// 错，是因为 `/etc/ssh/ssh_config` 默认带 `SendEnv LANG LC_*` —— 这里等价补上。
    ///
    /// 固定 `en_US.UTF-8` 而不跟随本机 locale：远端未生成 `zh_CN.UTF-8` 时
    /// setlocale 失败会回落 C —— 既没修好又多刷一行警告；`en_US.UTF-8` 在
    /// macOS 与主流发行版上都存在。只发 `LANG`（不发 `LC_ALL`），远端 rc 里
    /// 自己设的 `LC_*` 仍然优先。
    ///
    /// env 请求不要回应（USSHCore 一律这样发）：服务端没配 `AcceptEnv` 时默默忽略，不算失败。
    nonisolated private static let ptyEnvironment = RemoteTrueColor.terminalEnvironmentDictionary

    /// 构造器只接受 `Sendable` 的 `ProfileSnapshot` —— 调用方须在自身隔离域内
    /// 先把非 `Sendable` 的 `@Model` `ServerProfile` 摘成快照（`ProfileSnapshot(_:)`），
    /// 再传入。这样无论从主 actor 还是别处构造 `SSHConnection` 都不会跨隔离域
    /// 传递非 `Sendable` 模型，从而满足 Swift 6 的数据竞争检查。
    init(profile: ProfileSnapshot,
         auth: ResolvedAuth,
         jumpHostAuth: ResolvedAuth?,
         hostKeyVerifier: HostKeyVerifier,
         hostKeyApprover: @escaping @Sendable (HostKeyChallenge) async -> Bool) {
        self.profile = profile
        self.auth = auth
        self.jumpHostAuth = jumpHostAuth
        self.hostKeyVerifier = hostKeyVerifier
        self.hostKeyApprover = hostKeyApprover
        (exitStream, exitContinuation) = AsyncStream<Void>.makeStream()
    }

    /// 安全网（I1）：消费者未调用 `close()` 就丢弃连接时，取消会话任务并发出 close 信号，
    /// 使 `withPTY` 闭包返回、通道关闭，避免 `SSHClient` 与活动通道永久泄漏。
    /// 注意：仅取消 `sessionTask` 无法解开 `withPTY`（它阻塞在忽略取消的
    /// `withCheckedContinuation` 上），必须显式 `signalClose()`。
    deinit {
        sessionTask?.cancel()
        state.signalClose()
        output.finish()
        exitContinuation.finish()
    }

    // MARK: - connect

    func connect() async throws {
        guard !isClosed else { throw SSHConnectionError.alreadyClosed }
        didConnect = true

        // 目标客户端 + 跳板机连接（若有）由 `SSHClientFactory.connectShared` 给出：
        // 同一主机的终端 / SFTP 侧栏共用一条 SSH 连接，这里拿到的是其上的一份租约。
        // 它作为区域隔离的局部值持有，不写回 `self` —— 非 `Sendable` 的 `SSHClient`
        // 若同时被 actor 持有又被下面并发的 `sessionTask` 捕获，会触发 Swift 6 数据
        // 竞争诊断。这个强本地副本由 `sessionTask` 捕获，独占负责归还租约
        // （`connected.close()`；最后一个归还者断开传输），使清理不依赖 actor 存活（I1）。
        let connected: ConnectedClient
        do {
            connected = try await SSHClientFactory.connectShared(
                profile: profile,
                auth: auth,
                jumpHostAuth: jumpHostAuth,
                hostKeyVerifier: hostKeyVerifier,
                hostKeyApprover: hostKeyApprover)
        } catch {
            // I4：连接/认证/跳板机失败 —— 结束流、置 isClosed，让消费者干净终止。
            // 工厂在 `jump` 失败时已就地关闭跳板机连接；此处只做 actor 状态收尾。
            ConnectTimeline.current?.finish("failed")
            finishStreams()
            isClosed = true
            throw error
        }
        // 握手期间被 close() 了（用户在连接中页点了返回 / 关了标签）：close() 那时
        // sessionTask 还是 nil、什么也没收。这里不再开 PTY，把刚拿到的租约还掉。
        guard !isClosed else {
            ConnectTimeline.current?.finish("cancelled")
            await connected.close()
            finishStreams()
            throw SSHConnectionError.alreadyClosed
        }
        let targetClient = connected.target
        let cols = Int(pendingCols)
        let rows = Int(pendingRows)
        let state = self.state
        self.connectedClient = connected
        // 传输层关闭（FIN/RST 到达、或内核在断网后终于放弃重传）→ 立刻发 close
        // 信号：withPTY 闭包退出 → sessionTask 收尾 → exitStream 产元素 →
        // TerminalSession 翻到 .disconnected。不等 inbound 流自己察觉。
        // 正常 close() 路径会再触发一次 —— signalClose 幂等，无害。
        await connected.onDisconnect { state.signalClose() }
        // M1：输出泵直接捕获 Sendable 的输出口，逐块送出，不再每块都 hop 回 actor。
        let output = self.output

        // 在独立 Task 里把 withPTY 闭包挂起整个会话生命周期。
        sessionTask = Task { [weak self] in
            let request = SSHPseudoTerminal(term: "xterm-256color", columns: cols, rows: rows)
            do {
                try await targetClient.withPTY(request, environment: Self.ptyEnvironment) { inbound, outbound in
                    // 通道已开、pty-req / env / shell 已发出（不等回复）。
                    ConnectTimeline.current?.mark("channel")
                    // 1. 发布 stdin writer 并启动单一有序 drain 任务，使 write()/resize() 生效。
                    state.attach(writer: outbound)
                    // 2. 并发：泵出站输出 + 等待 close 信号。
                    let exitDrain = RemoteExitDrain()
                    await withTaskGroup(of: Void.self) { group in
                        group.addTask {
                            // 首字节 = shell 回复 + 远端 shell 启动到第一次输出（如 prompt）。
                            // 只看第一块，之后置 nil，热路径上不再碰 timeline。
                            var pendingTimeline = ConnectTimeline.current
                            do {
                                for try await chunk in inbound {
                                    if Task.isCancelled { break }
                                    if let timeline = pendingTimeline {
                                        timeline.mark("firstOutput")
                                        timeline.finish()
                                        pendingTimeline = nil
                                    }
                                    exitDrain.noteChunk()
                                    switch chunk {
                                    case .stdout(let buffer), .stderr(let buffer):
                                        let data = Data(buffer.readableBytesView)
                                        state.scanForTTYMarker(data)
                                        output.send(data)
                                    }
                                }
                            } catch {
                                // 通道 / 连接出错 —— 当作结束，下面照常收尾。
                            }
                        }
                        group.addTask {
                            await state.waitForClose()
                        }
                        group.addTask {
                            // shell 报了退出，但后台进程还占着伪终端（`sleep 1000 &` 再 `exit`）时通道不关、
                            // 输出也不结束：等输出安静下来（最多几秒）再收尾，见 `RemoteExitDrain`。
                            // 通道直接关了（正常退出）就不用它：输出泵自己结束。
                            await exitDrain.waitForQuietAfterExit(of: outbound)
                        }
                        // 任一子任务结束（shell 退出 或 本地 close）即返回。
                        await group.next()
                        // 等关闭信号的那个子任务不响应取消：shell 自己退出时要叫醒它，任务组才收得了尾、
                        // 会话才结束（以前漏了这一步，远端 `exit` 之后要等下一次按键写失败才翻到「已断开」）。
                        state.signalClose()
                        group.cancelAll()
                    }
                }
            } catch {
                // withPTY 建立失败或闭包抛错 —— 进入收尾。
            }
            // 没等到首字节就结束（开通道失败 / shell 立即退出）；已 finish 过则无操作。
            ConnectTimeline.current?.finish("ended before output")
            // drain 任务停止并 await 其完成，确保不再有 writer.write 在飞行中。
            await state.shutdownDrain()
            // 归还租约用强引用的本地副本（`connected`）完成，不经过 `self` ——
            // 即便 actor 已被消费者丢弃（deinit 后 `self == nil`），租约也会归还，
            // 最后一个使用方离开时传输照样断开，杜绝泄漏（I1）。
            await connected.close()
            // 触碰 actor 状态的收尾（exitStream 产元素、结束流、置 isClosed）
            // 仍走 `self?.` —— 若 `self` 已不在，deinit 已结束流。
            await self?.handleSessionEnded()
        }
    }

    // MARK: - write / resize / close

    func write(_ data: Data) async {
        state.enqueue(.write(data))
    }

    func resize(cols: UInt16, rows: UInt16) async {
        if didConnect {
            // M2：connect 之后，resize 必须走有序发送路径才能真正生效。
            state.enqueue(.resize(cols: Int(cols), rows: Int(rows)))
        } else {
            // connect 之前：记下作为 PTY 初始尺寸。
            pendingCols = cols
            pendingRows = rows
        }
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        // 结束 withPTY 闭包 -> 关闭通道。drain 任务的停止与 await 由 sessionTask
        // 内部的 `shutdownDrain()` 完成（C2）。
        state.signalClose()
        // 等 sessionTask 跑完：它内部已 await drain 任务结束 *并* 关闭了
        // 目标/跳板机客户端（唯一的客户端 teardown 点），因此 close() 返回时
        // 所有 stdin 写入要么已 flush、要么已确定性放弃，底层传输也已关闭。
        await sessionTask?.value
        sessionTask = nil
        connectedClient = nil
        finishStreams()
    }

    // MARK: - 存活探测

    /// 主动探测连接是否仍然存活（系统唤醒 / 网络恢复后由 `ConnectionWatchdog`
    /// 经 `TerminalSession` 调用）。
    ///
    /// 长时间待机断网形成的半死 TCP：对端没发过 FIN/RST，NIO 通道看起来仍
    /// active，inbound 永不结束、写入只进内核缓冲 —— 唯一可靠的判定是发一笔
    /// 需要对端应答的流量。这里在既有连接上开一次性 exec channel 跑 `true`
    /// （USSHCore 的 `ping` / keepalive 也能判，但 exec 同时证明了「还能开通道」）：
    /// - 任何应答都证明传输活着 —— 包括服务器拒绝开 channel（MaxSessions=1
    ///   之类的应用层失败），只有传输层错误才判死；
    /// - 超时 / 传输层错误 → 强制关闭底层通道（本地操作、立即完成），由此
    ///   级联：inbound 结束 → withPTY 返回 → exitStream → UI 置「连接已断开」。
    func verifyConnectionAlive() async -> Bool {
        await verifyConnectionAlive(timeout: .seconds(10))
    }

    /// 把图片传成远端 `/tmp` 下的一个文件，返回路径（由调用方粘进终端）。
    ///
    /// SFTP 开在这条终端连接上（另开一个通道），不另建连接，也不重新认证。
    nonisolated var programsCanReadMacClipboard: Bool { false }

    nonisolated var trueColorHostKey: String { "\(profile.host):\(profile.port)" }

    func trueColorStatus() async throws -> RemoteTrueColor.Status {
        RemoteTrueColor.parseProbe(try await runSetupCommand(RemoteTrueColor.probeCommand))
    }

    func enableTrueColor() async throws -> String {
        let output = try await runSetupCommand(RemoteTrueColor.enableCommand)
        guard let file = RemoteTrueColor.parseEnabledFile(output) else {
            throw RemoteTrueColorError.unexpectedOutput
        }
        return file
    }

    /// 跑一条短命令并取输出，带上和交互 shell 相同的环境变量，这样才能看出服务器放行了哪些。
    /// 登录 shell 的 rc 可能卡住，所以限时；超时后连接不受影响。
    private func runSetupCommand(_ command: String) async throws -> String {
        guard !isClosed, let connected = connectedClient else { throw RemoteTrueColorError.notConnected }
        return try await connected.runTerminalSetupCommand(command)
    }

    func deliverImage(_ image: TerminalImage) async throws -> TerminalImageDelivery {
        guard !isClosed, let connected = connectedClient else { throw TerminalImageError.notConnected }
        return try await connected.uploadTerminalImage(image)
    }

    /// 视频同上，按段从本机文件读着传。
    func deliverVideo(_ video: TerminalVideo) async throws -> String {
        guard !isClosed, let connected = connectedClient else { throw TerminalImageError.notConnected }
        return try await connected.uploadTerminalVideo(video)
    }

    func verifyConnectionAlive(timeout: Duration) async -> Bool {
        guard !isClosed, let connected = connectedClient else { return false }
        return await withTaskGroup(of: Bool?.self) { group in
            group.addTask {
                do {
                    _ = try await connected.exec("true")
                    return true
                } catch {
                    return !SSHTransportFailure.isTransportFailure(error)
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil   // nil = 超时
            }
            let first = await group.next() ?? nil
            if first != true {
                // 判死：先把底层通道关掉。这同时解除可能挂死的探测子任务
                // （exec 拿到「通道已关」错误后返回），TaskGroup 才能收尾。
                // 连接若与 SFTP / 其他 tab 共享，它们也会收到断开、各自重连。
                await connected.closeTransport()
            }
            group.cancelAll()
            return first == true
        }
    }

    // MARK: - 前台进程探测

    func foregroundActivity() async -> TerminalActivity {
        await foregroundActivity(timeout: .milliseconds(1500))
    }

    /// 在这条连接上另开 exec 通道读进程表。关标签的路上等着它，所以限时（`TerminalActivity.probed`）。
    func foregroundActivity(timeout: Duration) async -> TerminalActivity {
        guard !isClosed, let connected = connectedClient else { return .unknown }
        return await TerminalActivity.probed(timeout: timeout) {
            await self.probeForeground(on: connected)
        }
    }

    private func probeForeground(on connected: ConnectedClient) async -> TerminalActivity {
        guard let (table, shell) = await ownShell(on: connected) else { return .unknown }
        return table.activity(of: shell)
    }

    /// 读进程表，认出这个终端的 shell（连接上不止一个时靠 `resolveTTY`）。
    private func ownShell(on connected: ConnectedClient) async -> (RemoteProcessTable, RemoteProcessTable.Process)? {
        guard let output = try? await connected.collectOutput(of: RemoteProcessTable.command),
              let table = RemoteProcessTable(output: output) else { return nil }
        let shells = table.shells
        if shells.count == 1 { return (table, shells[0]) }
        guard let tty = await resolveTTY(among: shells.compactMap(\.tty), on: connected),
              let shell = shells.first(where: { $0.tty == tty }) else { return nil }
        return (table, shell)
    }

    /// 前台进程的当前目录与家目录：两次 exec（进程表、读 cwd），用户在等着点开的文件，所以限时。
    func foregroundDirectories() async -> RemoteForegroundDirectories? {
        guard !isClosed, let connected = connectedClient else { return nil }
        return await RemoteForegroundDirectories.probed(timeout: .seconds(3)) {
            await self.probeDirectories(on: connected)
        }
    }

    private func probeDirectories(on connected: ConnectedClient) async -> RemoteForegroundDirectories? {
        guard let (table, shell) = await ownShell(on: connected),
              let output = try? await connected.collectOutput(
                  of: RemoteForegroundDirectories.command(pid: table.foregroundPID(of: shell))) else { return nil }
        return RemoteForegroundDirectories(output: output)
    }

    /// 连接上不止一个 shell 时认出自己的 pty，做法见 `TTYMarkerScanner`。
    private func resolveTTY(among ttys: [String], on connected: ConnectedClient) async -> String? {
        if let identifiedTTY, ttys.contains(identifiedTTY) { return identifiedTTY }
        guard let command = TTYMarkerScanner.command(forTTYs: ttys) else { return nil }
        state.startTTYScan()
        defer { state.stopTTYScan() }
        _ = try? await connected.exec(command)
        // 标记走的是 shell 通道，和 exec 的结束没有先后保证。
        for _ in 0..<20 {
            if let tty = state.scannedTTY {
                identifiedTTY = tty
                return tty
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    // MARK: - 私有

    /// 会话 Task 自然结束（远端 shell 退出，或 withPTY 异常）时调用。
    /// 客户端关闭已由 `sessionTask` 用强引用本地副本完成（不依赖 `self`），
    /// 此处只做 actor 状态收尾。`close()` 路径下 `isClosed` 已为真，直接返回。
    private func handleSessionEnded() async {
        guard !isClosed else { return }
        isClosed = true
        // 此处不调用 state.signalClose()：withPTY 已经返回，信号无意义（I3）。
        // 客户端已由 sessionTask 的强本地副本关闭，actor 不再持有引用。
        connectedClient = nil
        finishStreams()
    }

    private func finishStreams() {
        exitContinuation.yield(())
        exitContinuation.finish()
        output.finish()
    }
}

/// 跳板机那一路失败的类别（哪一跳都算）：只有 `.unreachable`（网络、对端关了、超时）值得自动重试。
nonisolated extension SSHConnection.SSHConnectionError: SSHFailureClassifying {
    var isPermanentConnectFailure: Bool {
        switch self {
        case .authenticationFailed, .handshakeFailed, .hostKeyRejected, .weakAlgorithmsDeclined: return true
        case .jumpHostFailed(_, let cause): return cause != .unreachable
        case .notConnected, .alreadyClosed, .connectFailed: return false
        }
    }

    /// 认证 / 主机密钥 / 握手失败、没同意用旧算法时服务器在应答，传输是好的。其余（连不上、跳板机）看文案兜底。
    var transportFailureVerdict: Bool? {
        isPermanentConnectFailure ? false : nil
    }
}

nonisolated extension ConnectedClient {
    /// 跑一条命令并取全部输出。`exec` 的输出上限是 64 000 字节，进程多的机器上 `ps -A` 会超，所以走流式的。
    func collectOutput(of command: String) async throws -> String {
        let collected = Mutex(Data())
        try await execStreaming(command) { chunk in
            collected.withLock { $0.append(chunk) }
        }
        return collected.withLock { String(decoding: $0, as: UTF8.self) }
    }

    /// 跑一条短命令并取标准输出，带上和交互 shell 相同的环境变量，这样才能看出服务器放行了哪些。
    /// 登录 shell 的 rc 可能卡住，所以限时；超时后连接不受影响。
    func runTerminalSetupCommand(_ command: String) async throws -> String {
        let client = target
        let environment = RemoteTrueColor.terminalEnvironmentDictionary
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                var output = Data()
                let stream = try await client.executeCommandStream(command, environment: environment)
                for try await chunk in stream {
                    if case .stdout(let buffer) = chunk { output.append(contentsOf: buffer.readableBytesView) }
                }
                return String(decoding: output, as: UTF8.self)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw RemoteTrueColorError.timedOut
            }
            defer { group.cancelAll() }
            guard let output = try await group.next() else { throw RemoteTrueColorError.timedOut }
            return output
        }
    }

    /// 把图片传成这台机器 `/tmp` 下的一个文件。SFTP 开在这条连接上（另开一个通道），不另建连接，也不重新认证。
    /// 终端也在这条连接上，所以按节奏传（`SFTPUploadPacer`），不然慢网上传的时候按键发不出去。
    func uploadTerminalImage(_ image: TerminalImage) async throws -> TerminalImageDelivery {
        let path = image.temporaryRemotePath()
        try await uploadPrivateFile(to: path) { file in
            var buffer = ByteBuffer()
            buffer.writeBytes(image.data)
            try await SFTPPipeline.write(file, data: buffer, at: 0, paced: true) { written, total in
                PasteProgressReporter.report(.sending(written, of: total))
            }
        }
        return .file(path: path)
    }

    /// 把视频传成这台机器 `/tmp` 下的一个文件，返回路径。按段从本机文件读，不整份进内存。
    func uploadTerminalVideo(_ video: TerminalVideo) async throws -> String {
        let path = video.temporaryRemotePath()
        try await uploadPrivateFile(to: path) { file in
            try await SFTPPipeline.write(file, contentsOf: video.localURL, paced: true) { written, total in
                PasteProgressReporter.report(PasteProgress(.sending, fraction: total > 0 ? Double(written) / Double(total) : 1))
            }
        }
        return path
    }

    /// 在这条连接上开 SFTP，新建一个只有自己能读写的文件（/tmp 在共享服务器上大家都能读，截图、视频只给自己看），
    /// 交给 `write` 写内容，最后关文件、关 SFTP。
    private func uploadPrivateFile(to path: String,
                                   write: (USSHPipelineFile) async throws -> Void) async throws {
        let sftp = try await target.openSFTP()
        do {
            var attributes = SFTPFileAttributes()
            attributes.permissions = 0o600
            let file = try await sftp.openFile(path,
                                               flags: [.write, .create, .truncate],
                                               attributes: attributes)
            do {
                try await write(USSHPipelineFile(file))
                try await file.close()
            } catch {
                try? await file.close()
                throw error
            }
        } catch {
            await sftp.close()
            throw error
        }
        await sftp.close()
    }
}

// MARK: - SessionState

/// 跨 actor 与 `withPTY` 闭包共享的会话状态。自带 `Mutex`，是 `Sendable`。
///
/// 这是一个 **`nonisolated`** 的跨 actor 锁盒 —— 绝不能被推断为 `@MainActor`：
/// 它要同时被 `SSHConnection`（actor 隔离域）与 `withPTY` 的非隔离闭包、NIO 上下文
/// 触碰。`withPTY` 的 `perform` 闭包不在 actor 隔离域内执行，无法直接触碰 actor 状态；
/// 这个盒子作为安全的交汇点：actor 端入队写入/resize、写入 close 信号；闭包端发布
/// shell 句柄（`SSHShellHandle`）、启动 drain 任务、等待 close。
///
/// 全部可变字段收进 `Storage`，由 `Mutex<Storage>` 守护。每个临界区是一个同步、
/// 非逃逸的 `withLock` 闭包 —— 语义与原 `NSLock.lock()/unlock()` 区段完全一致，
/// 且临界区内不跨 `await`。`Mutex` 使 `SessionState` 天然 `Sendable`，无需 `@unchecked`。
///
/// ## stdin 有序性（C1）
/// 所有 `Op` 进同一个 FIFO `pendingOps`。writer 发布前入队的 Op 留在队列里，writer
/// 发布后 `attach` 启动唯一一个 drain 任务，从队头开始逐个 `await` 应用到 writer。
/// `enqueue` 用 `opSignal` 这个 `AsyncStream` 唤醒 drain 任务。因此从"调用
/// write/resize"到"writer.write/resize"只有一条有序路径，不会乱序、不会并发。
private nonisolated final class SessionState: Sendable {

    /// stdin 操作：写入字节或改窗口尺寸。FIFO 顺序应用。
    enum Op {
        case write(Data)
        case resize(cols: Int, rows: Int)
    }

    /// `Mutex` 守护的全部可变状态 —— 原先由 `NSLock` 保护的字段集合。
    private struct Storage {
        /// PTY 的 shell 句柄（写 stdin、改尺寸），由 withPTY 闭包发布。
        var writer: SSHShellHandle?
        /// 单一有序 stdin 操作 FIFO（C1）。writer 就绪前后入队的 Op 都在这里排队。
        var pendingOps: [Op] = []
        /// drain 任务被请求停止（close 或会话结束）。
        var drainStopped = false
        /// 单一 drain 任务句柄，由 `attach` 启动、`shutdownDrain` 取出 await。
        var drainTask: Task<Void, Never>?
        /// close 信号的等待方。
        var closeContinuation: CheckedContinuation<Void, Never>?
        var closeSignalled = false
        /// 正在认 pty 时才有值（见 `TTYMarkerScanner`）。平时输出路径上只多一次判空。
        var ttyScanner: TTYMarkerScanner?
        var scannedTTY: String?
    }

    private let mutex = Mutex(Storage())

    /// 唤醒 drain 任务的信号流；每入队一个 Op（或请求停止）就 yield 一次。
    private let opSignal: AsyncStream<Void>
    private let opSignalContinuation: AsyncStream<Void>.Continuation

    init() {
        (opSignal, opSignalContinuation) = AsyncStream<Void>.makeStream()
    }

    // MARK: 入队（actor 端调用）

    /// 把一个 stdin 操作放进有序 FIFO，并唤醒 drain 任务。
    /// drain 任务尚未启动（writer 未就绪）也无妨 —— Op 会留在队列里，
    /// `attach` 启动 drain 后立即被消费。
    func enqueue(_ op: Op) {
        let appended = mutex.withLock { storage -> Bool in
            guard !storage.drainStopped else { return false }
            storage.pendingOps.append(op)
            return true
        }
        guard appended else { return }
        opSignalContinuation.yield(())
    }

    // MARK: writer 发布 + drain 启动（withPTY 闭包端调用）

    /// 发布 writer 并启动唯一一个有序 drain 任务。
    func attach(writer: SSHShellHandle) {
        let alreadyStopped = mutex.withLock { storage -> Bool in
            storage.writer = writer
            return storage.drainStopped
        }

        // 若在 writer 就绪前就已请求停止（极端竞态），不启动 drain。
        guard !alreadyStopped else { return }

        let task = Task {
            await self.drainLoop(writer: writer)
        }
        mutex.withLock { storage in
            storage.drainTask = task
        }
    }

    /// 单一 drain 循环：从 FIFO 队头逐个取 Op，`await` 应用到 writer，再取下一个。
    /// 严格串行 —— 保证 stdin 字节 FIFO 顺序（C1）。
    private func drainLoop(writer: SSHShellHandle) async {
        for await _ in opSignal {
            // 每次信号尽量排空当前队列。
            while true {
                // 临界区内取出队头 Op（或判定应停止）；`await writer.write`
                // 在锁外执行 —— 与原 NSLock 版本一致，临界区不跨 await。
                let next: Op? = mutex.withLock { storage -> Op? in
                    if storage.pendingOps.isEmpty {
                        return nil
                    }
                    return storage.pendingOps.removeFirst()
                }
                guard let op = next else {
                    let stopped = mutex.withLock { $0.drainStopped }
                    if stopped { return }
                    break
                }

                do {
                    switch op {
                    case .write(let data):
                        try await writer.write(ByteBuffer(bytes: data))
                    case .resize(let cols, let rows):
                        try await writer.resize(columns: cols, rows: rows)
                    }
                } catch {
                    // 写入 / 改尺寸失败 = stdin 通道已坏（典型：断网后第一笔写
                    // 触发 EPIPE / 通道已关）。继续吞错会让用户对着假活终端打字
                    // —— 发 close 信号让 withPTY 闭包退出、会话立刻收尾，UI 翻
                    // 到「连接已断开 / 重新连接」。正常 close() 期间在飞的写入
                    // 撞上通道关闭也会走到这里 —— signalClose 幂等，无害。
                    signalClose()
                    return
                }
            }
        }
    }

    /// 请求 drain 任务停止并 await 其完成（C2）。
    /// 在 `sessionTask` 内、`withPTY` 返回后调用 —— 返回后保证不再有 writer.write 在飞行。
    func shutdownDrain() async {
        let task = mutex.withLock { storage -> Task<Void, Never>? in
            storage.drainStopped = true
            let task = storage.drainTask
            storage.drainTask = nil
            return task
        }
        // 结束信号流，让 drainLoop 的 `for await` 退出。
        opSignalContinuation.finish()
        await task?.value
    }

    // MARK: 认 pty（见 `TTYMarkerScanner`）

    func startTTYScan() {
        mutex.withLock { storage in
            storage.ttyScanner = TTYMarkerScanner()
            storage.scannedTTY = nil
        }
    }

    func stopTTYScan() {
        mutex.withLock { $0.ttyScanner = nil }
    }

    var scannedTTY: String? { mutex.withLock { $0.scannedTTY } }

    /// 输出泵每一块都过一遍，所以没在认 pty 时必须立刻返回。
    func scanForTTYMarker(_ chunk: Data) {
        mutex.withLock { storage in
            guard storage.ttyScanner != nil, let tty = storage.ttyScanner?.feed(chunk) else { return }
            storage.scannedTTY = tty
            storage.ttyScanner = nil
        }
    }

    // MARK: close 信号

    /// withPTY 闭包内调用 —— 挂起直到 `signalClose()`。
    func waitForClose() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // 临界区内判定是否已收到 close 信号；resume 在锁外执行 ——
            // 不在持锁时 resume continuation。
            let alreadySignalled = mutex.withLock { storage -> Bool in
                if storage.closeSignalled {
                    return true
                }
                storage.closeContinuation = continuation
                return false
            }
            if alreadySignalled {
                continuation.resume()
            }
        }
    }

    /// actor 端调用 —— 唤醒 `waitForClose()`，使 withPTY 闭包退出。幂等。
    func signalClose() {
        // 临界区内取出等待方；resume 在锁外执行。
        let continuation = mutex.withLock { storage -> CheckedContinuation<Void, Never>? in
            let continuation = storage.closeContinuation
            storage.closeContinuation = nil
            storage.closeSignalled = true
            return continuation
        }
        continuation?.resume()
    }
}
