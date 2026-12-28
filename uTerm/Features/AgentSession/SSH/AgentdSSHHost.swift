import Foundation
import NIOCore
import Observation
import SwiftData
import Synchronization
import USSHKit

/// 一台 SSH 主机上的 `agentd`（`docs/agent-ssh.md`）。整个 App 每台主机一份，几个 Code 标签页看的是同一批会话。
///
/// 往主机上放东西之前一定问过用户（`RemoteInstallConsentCenter`）；没同意、放不了的，只能看记录。连接断了会话接着跑，
/// `AgentdHost` 自己重连接回。
@MainActor
@Observable
final class AgentdSSHHost {
    enum Availability: Equatable {
        /// 还没看过，或者这次没连上。
        case unknown
        /// 能用，要先装：等用户点了继续、新开再问。
        case notInstalled
        case preparing
        case available
        case declined
        /// 这台主机用不了（带给人看的原因）。
        case unsupported(String)
    }

    /// 和外面打交道的几样；测试换成假的。
    struct Environment {
        var connect: @MainActor () async throws -> any AgentdSSHConnection
        var consent: RemoteInstallConsentCenter
        /// 问的是哪台主机。
        var host: @MainActor () -> RemoteInstallHost
        var manifest: AgentdHostPackage.Manifest?
        var binary: @Sendable (_ platform: String) -> Data?
    }

    private(set) var availability = Availability.unknown
    @ObservationIgnored private(set) var host: AgentdHost!
    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private var users: Set<ObjectIdentifier> = []
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var isAsking = false

    init(environment: Environment, writers: AgentSessionWriters = AgentSessionWriters(), retryDelays: [Duration] = [1, 3, 10, 30, 60, 120, 300].map { .seconds($0) }) {
        self.environment = environment
        host = AgentdHost(writers: writers, retryDelays: retryDelays, bundledBuild: environment.manifest?.build, connect: { [weak self] in
            guard let self else { throw AgentdWire.Failure.disconnected }
            return try await self.open()
        })
    }

    var isAvailable: Bool { availability == .available }
    /// 装了才能用，还没问过用户。
    var needsInstall: Bool { availability == .notInstalled }

    /// 为什么跑不了会话；能用、还不知道为 nil。
    var note: String? {
        switch availability {
        case .unknown, .available, .notInstalled: nil
        case .preparing: String(localized: "正在这台主机上准备执行程序…", comment: "SSH 主机的 Code：第一次用，正在传文件")
        case .declined: String(localized: "没有在这台主机上安装执行程序，不能在 Code 里聊天。可以在这台主机的设置里改。")
        case .unsupported(let reason): reason
        }
    }

    /// 哪台主机（同「往主机上放东西」记的那个）。
    var key: String { environment.host().key }

    // MARK: 用着它的标签页

    /// 一个标签页开始用：装着就接上，没装只看一眼。
    func start(for user: AnyObject) async {
        users.insert(ObjectIdentifier(user))
        await prepare(asking: false)
    }

    /// 最后一个标签页走了：断开这条连接。会话留在主机上。
    func stop(for user: AnyObject) {
        users.remove(ObjectIdentifier(user))
        if users.isEmpty { host.disconnect() }
    }

    /// 用户要继续、新开一个会话：这时才问要不要装。
    func offerInstall() async { await prepare(asking: true) }

    /// 手机经这台 Mac 用这台主机、还没装：在这台 Mac 上弹出来问（`RemoteInstallConsentAlert`）。不等回答：人可能不在 Mac 跟前，
    /// 手机那边先回一句说明。同意了接着装好，手机再试一次就能用；问着的时候再来不重复问。先问后连：回答可能很久才来，
    /// 不让一条连接一直等着。
    func offerInstallInBackground() {
        guard needsInstall, !isAsking else { return }
        isAsking = true
        Task {
            let answer = await environment.consent.decide(.agentRunner, on: environment.host())
            isAsking = false
            if answer != nil { await prepare(asking: false) }
        }
    }

    private func prepare(asking: Bool) async {
        if let preparing { await preparing.value }
        let task = Task { await run(asking: asking) }
        preparing = task
        await task.value
        preparing = nil
    }

    private func run(asking: Bool) async {
        guard !host.isConnected else { return }
        guard let manifest = environment.manifest else {
            availability = .unsupported(String(localized: "这个版本没有带上主机用的执行程序，不能在 Code 里和这台主机聊天。"))
            return
        }
        let target = environment.host(), store = environment.consent.store
        do {
            let connection = try await environment.connect()
            defer { Task { await connection.close() } }
            guard let installed = AgentdHostPackage.parseInspection(try await connection.exec(AgentdHostPackage.inspectCommand)) else {
                availability = .unsupported(Self.cannotRun)
                return
            }
            let decision = store.decision(.agentRunner, on: target)
            if decision == false {
                if installed.build > 0 { _ = try? await connection.exec(AgentdHostPackage.uninstallCommand) }
                availability = .declined
                return
            }
            guard let platform = AgentdHostPackage.platform(forUname: installed.system) else {
                availability = .unsupported(String(localized: "目前只支持 x86-64 和 ARM64 的 Linux、macOS 主机（这台是 \(installed.system)）。",
                                                   comment: "SSH 主机的 Code；参数是 uname 的输出，比如 FreeBSD amd64"))
                return
            }
            var survives = installed.survivesLogout
            // 装着旧的：同意过才换。没问过的照用装着的那一份（多半是另一台设备装的）。
            if installed.build < manifest.build, installed.build == 0 || decision == true {
                if decision == nil {
                    guard asking else {
                        availability = .notInstalled
                        return
                    }
                    switch await environment.consent.decide(.agentRunner, on: target) {
                    case true?: break
                    case false?:
                        availability = .declined
                        return
                    // 没问到（窗口没了）：下次再问。
                    case nil:
                        availability = .notInstalled
                        return
                    }
                }
                availability = .preparing
                switch await install(platform, manifest: manifest, on: connection) {
                case .success(let probe): survives = probe.survivesLogout
                case .failure(let problem):
                    availability = .unsupported(problem.message)
                    return
                }
            }
            guard let survives else {
                availability = .unsupported(Self.cannotRun)
                return
            }
            guard survives != "no" else {
                availability = .unsupported(String(localized: "这台主机在退出登录后会结束所有程序，断线时任务留不住，所以不能在 Code 里聊天。管理员可以运行 loginctl enable-linger 允许保留。",
                                                   comment: "SSH 主机的 Code：systemd 的 KillUserProcesses 打开着"))
                return
            }
            availability = .available
            await host.start()
        } catch {
            // 连不上：历史列表那边会说。这里下次再看。
            if availability == .preparing { availability = .unknown }
        }
    }

    private struct Problem: Error { var message: String }

    private static var cannotRun: String {
        String(localized: "执行程序在这台主机上运行不了（主目录可能不允许运行程序，或空间不足）。")
    }

    private func install(_ platform: String, manifest: AgentdHostPackage.Manifest,
                         on connection: any AgentdSSHConnection) async -> Result<AgentdHostPackage.Probe, Problem> {
        let binary = environment.binary
        guard let file = manifest.files[platform], let data = await Task.detached(operation: { binary(platform) }).value else {
            return .failure(Problem(message: String(localized: "这个版本没有带上主机用的执行程序，不能在 Code 里和这台主机聊天。")))
        }
        let command = AgentdHostPackage.installCommand(build: manifest.build, size: data.count, sha256: file.sha256)
        guard let output = try? await connection.upload(data, command: command), let probe = AgentdHostPackage.parseProbe(output),
              probe.sha256 == file.sha256, probe.agentd == manifest.build else { return .failure(Problem(message: Self.cannotRun)) }
        return .success(probe)
    }

    /// 给 `AgentdHost` 的一条，也给经这台 Mac 用它的设备（`AgentdRelay`）：exec 通道里跑 `attach`，两头对接。
    func open() async throws -> AgentdSocket {
        let connection = try await environment.connect()
        do { return try await connection.attach(AgentdHostPackage.attachCommand) } catch {
            await connection.close()
            throw error
        }
    }

    /// 主机上有没有别的编码工具进程正用着这个会话。查不了时会话自己也起不来，会报那边的错。
    func use(of target: AgentSessionUse.Target) async -> AgentSessionUse {
        guard let command = AgentSessionUseProbe.command(sessionID: target.sessionID),
              let connection = try? await environment.connect() else { return .free }
        defer { Task { await connection.close() } }
        return AgentSessionUseProbe.use(of: target, in: (try? await connection.exec(command)) ?? "")
    }
}

extension AgentdSSHHost {
    private static var hosts: [UUID: AgentdSSHHost] = [:]
    /// 第一次用到一台主机时（App 启动时接上：它的会话有事要发通知）。
    static var didMake: (AgentdSSHHost, UUID) -> Void = { _, _ in }

    /// 已保存的主机的那一份。包里没带主机用的执行程序、测试宿主里为 nil。
    static func shared(serverID: UUID, container: ModelContainer) -> AgentdSSHHost? {
        if let existing = hosts[serverID] { return existing }
        guard !TestHostEnvironment.isActive, let manifest = AgentdHostPackage.manifest() else { return nil }
        func profile() throws -> ServerProfile {
            var descriptor = FetchDescriptor<ServerProfile>(predicate: #Predicate { $0.id == serverID })
            descriptor.fetchLimit = 1
            guard let found = try container.mainContext.fetch(descriptor).first else {
                throw AgentdAttachFailure(message: String(localized: "找不到这台主机，它可能已被删除。"))
            }
            return found
        }
        let made = AgentdSSHHost(environment: Environment(
            connect: {
                let gate = ClaudeHistoryHostKeyGate()
                do {
                    return try await SFTPSession.connect(profile: try profile(), container: container, approver: gate.approver,
                                                         approvesInteractively: false)
                } catch { throw AgentdAttachFailure(message: gate.failureMessage(for: error)) }
            },
            consent: .shared,
            host: { .server(serverID, name: (try? profile().installPromptName) ?? String(localized: "该主机")) },
            manifest: manifest,
            binary: { AgentdHostPackage.binary($0, manifest: manifest) }), writers: .server(serverID))
        made.host.onNativeSession = { AgentChatLedger.record($0) }
        didMake(made, serverID)
        hosts[serverID] = made
        return made
    }
}

/// 一条 SSH 连接上用得到的几样。
nonisolated protocol AgentdSSHConnection: Sendable {
    func exec(_ command: String) async throws -> String
    /// 标准输入送 `data`，返回标准输出。
    func upload(_ data: Data, command: String) async throws -> String
    /// 开一条通道跑 `command`，返回接着它标准输入输出的一头。那一头关了，连接随之归还。
    func attach(_ command: String) async throws -> AgentdSocket
    func close() async
}

nonisolated struct AgentdAttachFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 通道里跑的不是 `agentd`：从命令打印的一行标记之后开始要，前面的都是登录 shell 的欢迎语。
nonisolated protocol MarkedSSHConnection: AgentdSSHConnection {
    func attach(_ command: String, after marker: String) async throws -> AgentdSocket
}

nonisolated extension ConnectedClient: MarkedSSHConnection {
    func upload(_ data: Data, command: String) async throws -> String {
        let collected = Mutex(Data())
        // 成不成看输出：命令非零退出时也要拿到它说了什么。
        try? await target.withExec(command) { inbound, writer in
            var sent = 0
            while sent < data.count {
                let end = min(sent + 64 * 1024, data.count)
                try await writer.write(ByteBuffer(bytes: data[sent..<end]))
                sent = end
            }
            try await writer.sendEOF()
            for try await chunk in inbound {
                if case .stdout(let buffer) = chunk { collected.withLock { $0.append(contentsOf: buffer.readableBytesView) } }
            }
        }
        return collected.withLock { String(decoding: $0, as: UTF8.self) }
    }

    func attach(_ command: String) async throws -> AgentdSocket { try await attach(command, AgentdPreamble()) }

    func attach(_ command: String, after marker: String) async throws -> AgentdSocket { try await attach(command, AgentdPreamble(after: marker)) }

    private func attach(_ command: String, _ start: AgentdPreamble) async throws -> AgentdSocket {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw AgentdWire.Failure.disconnected }
        let mine = AgentdSocket(FileHandle(fileDescriptor: pair[1], closeOnDealloc: true))
        let theirs = AgentdSocket(FileHandle(fileDescriptor: pair[0], closeOnDealloc: true))
        let (started, continuation) = AsyncStream<String?>.makeStream()
        Task {
            let problem = Mutex("")
            try? await target.withExec(command) { inbound, writer in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        while let chunk = await mine.read() {
                            guard (try? await writer.write(ByteBuffer(bytes: chunk))) != nil else { return }
                        }
                    }
                    group.addTask {
                        var preamble = start
                        do {
                            for try await chunk in inbound {
                                switch chunk {
                                case .stdout(let buffer):
                                    guard let bytes = preamble.append(Data(buffer.readableBytesView)) else { continue }
                                    continuation.yield(nil)
                                    mine.sendRaw(bytes)
                                case .stderr(let buffer):
                                    problem.withLock { $0 = String(($0 + String(buffer: buffer)).suffix(2000)) }
                                }
                            }
                        } catch {}
                    }
                    // 哪一头先结束，整条就结束。`read` 不响应取消：关掉它才回得来。
                    await group.next()
                    group.cancelAll()
                    mine.close()
                }
            }
            mine.close()
            continuation.yield(problem.withLock { $0 })
            continuation.finish()
            await close()
        }
        for await failure in started {
            guard let failure else { return theirs }
            let text = failure.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            let message = await AgentSessionText.startFailed
            throw AgentdAttachFailure(message: text.isEmpty ? message : message + "\n" + text)
        }
        throw AgentdWire.Failure.disconnected
    }
}

/// 登录 shell 的启动文件可能先打印别的（欢迎语）：从 `agentd` 的第一行开始要。
nonisolated struct AgentdPreamble {
    private var pending: Data? = Data()
    private var marker = Data(#"{"protocolVersion""#.utf8)
    private var dropsMarker = false
    private static let limit = 64 * 1024

    init() {}

    /// 从 `marker` 单独占的一行之后开始。
    init(after marker: String) { (self.marker, dropsMarker) = (Data((marker + "\n").utf8), true) }

    /// 该往下交的；还没等到第一行为 nil。
    mutating func append(_ chunk: Data) -> Data? {
        guard var collected = pending else { return chunk }
        collected.append(chunk)
        guard let range = collected.range(of: marker) else {
            pending = Data(collected.suffix(Self.limit))
            return nil
        }
        pending = nil
        return Data(collected[(dropsMarker ? range.upperBound : range.lowerBound)...])
    }
}
