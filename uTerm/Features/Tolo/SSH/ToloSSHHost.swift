import Foundation
import Observation

/// 一台 SSH 主机上的 Tolo 连接器（`docs/tolo-ssh.md`）：检查、问用户、装、配对、起，再把通道接到这台 Mac 上的后端。
///
/// 主机上的会话不随连接走：线断了照做，接回来补上。审批只在接着的时候送得到，断着时停在原处，不会自动批准。
@MainActor
@Observable
final class ToloSSHHost {
    enum Phase: Equatable {
        case idle
        /// 用户没同意往主机上放。
        case declined
        case unsupported(ToloHostPackage.Problem)
        case checking, installing, connecting
        case connected
        /// 断了，自己在重连。
        case reconnecting
        case failed(String)
    }

    /// 和外面打交道的几样；测试换成假的。连接、主机密钥、跳板机、登录方式都是 uTerm 现有的那一套。
    struct Environment {
        var connect: @MainActor () async throws -> any MarkedSSHConnection
        /// 问用户能不能往这台主机上放；nil = 这次没问到。
        var consent: @MainActor () async -> Bool?
        var package: @Sendable (_ architecture: String) -> ToloHostPackage.Package?
        var binary: @Sendable (_ architecture: String) async -> Data?
        /// 本机的后端还认不认这台：用户可能在 Tolo 里删掉了它。
        var isRegistered: @MainActor () async throws -> Bool
        /// 在本机的后端登记一台电脑，回它的配置。
        var pair: @MainActor () async throws -> ToloHostPackage.Configuration
        /// 从本机的后端撤掉它：令牌作废。
        var unpair: @MainActor () async throws -> Void
        /// 接到本机后端的 `runtime.sock`。
        var openRuntime: @MainActor () async throws -> AgentdSocket
        var retryDelays: [Duration] = [1, 3, 10, 30, 60].map { .seconds($0) }
    }

    private(set) var phase = Phase.idle
    /// 主机上的比包里的旧，等它没有会话在做时再换。
    private(set) var isUpdateWaiting = false
    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private var running: Task<Void, Never>?

    init(environment: Environment) { self.environment = environment }

    #if DEBUG
    /// 界面画廊用：停在某个状态上。
    func pose(_ phase: Phase, isUpdateWaiting: Bool = false) { (self.phase, self.isUpdateWaiting) = (phase, isUpdateWaiting) }
    #endif

    // MARK: 接上、断开

    /// 用户要用这台主机。装过、同意过的直接接上。
    func start() {
        guard running == nil else { return }
        running = Task { [weak self] in
            await self?.run()
            self?.running = nil
        }
    }

    /// 断开通道；主机上的会话照做。
    func disconnect() async {
        await cancel()
        phase = .idle
    }

    /// 接着，或者正在接。
    var isActive: Bool { running != nil }

    private func cancel() async {
        running?.cancel()
        await running?.value
    }

    private func run() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                let connection = try await environment.connect()
                let ready: Bool
                do { ready = try await prepare(connection) } catch {
                    await connection.close()
                    throw error
                }
                guard ready else { return await connection.close() }
                try Task.checkCancellation()
                try await join(connection) { failures = 0 }
            } catch let problem as Problem {
                // 重试也没用的：说明原因，等用户。
                return phase = .failed(problem.message)
            } catch {
                if failures >= environment.retryDelays.count { return phase = Task.isCancelled ? .idle : .failed(error.localizedDescription) }
            }
            guard !Task.isCancelled else { return }
            phase = .reconnecting
            try? await Task.sleep(for: environment.retryDelays[min(failures, environment.retryDelays.count - 1)])
            failures += 1
        }
    }

    /// 重试也没用的：说明原因，等用户。主机密钥变了也是这个，不能一直去敲门。
    struct Problem: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// 到连接器在跑为止。回 false = 停在这里（没同意、用不了），`phase` 里有原因。
    private func prepare(_ connection: any MarkedSSHConnection) async throws -> Bool {
        if phase != .reconnecting { phase = .checking }
        guard var host = ToloHostPackage.parseInspection(try await connection.exec(ToloHostPackage.inspectCommand)) else {
            throw Problem(message: String(localized: "Tolo 连接器在这台主机上装不了（可能是空间不足、文件没有传完整，或主目录不允许写入、运行程序）"))
        }
        if let problem = host.problem { return stop(.unsupported(problem)) }
        guard let architecture = host.architecture, let package = environment.package(architecture) else {
            throw Problem(message: String(localized: "这个版本没有带上主机用的 Tolo 连接器"))
        }
        // 每次都按记住的回答来：用户后来在主机设置里改成拒绝的，就不再用。
        switch await environment.consent() {
        case true?: break
        case false?: return stop(.declined)
        case nil: return stop(.idle)
        }
        // 本机不认它的令牌了：主机上那一个再跑也没用，停下重新配对。
        if host.isPaired, !(try await environment.isRegistered()) {
            if host.isRunning, !ToloHostPackage.succeeded(try await connection.exec(ToloHostPackage.stopCommand), "tolo-stopped") { throw Problem(message: Self.cannotStop) }
            (host.isPaired, host.isRunning) = (false, false)
        }
        isUpdateWaiting = host.version != nil && host.version != package.version && host.isRunning
        if host.version != package.version, !host.isRunning {
            phase = .installing
            guard let data = await environment.binary(architecture), data.count == package.size else {
                throw Problem(message: String(localized: "这个版本没有带上主机用的 Tolo 连接器"))
            }
            guard ToloHostPackage.succeeded(try await connection.upload(data, command: ToloHostPackage.installCommand(package)), "tolo-installed") else {
                throw Problem(message: String(localized: "Tolo 连接器在这台主机上装不了（可能是空间不足、文件没有传完整，或主目录不允许写入、运行程序）"))
            }
        }
        if !host.isPaired {
            phase = .connecting
            let configuration = try await environment.pair()
            let written = try? await connection.upload(try JSONEncoder().encode(configuration), command: ToloHostPackage.pairCommand)
            guard let written, ToloHostPackage.succeeded(written, "tolo-paired") else {
                // 主机上没写成：刚登记的那台电脑没人用，撤掉。
                try? await environment.unpair()
                throw Problem(message: String(localized: "Tolo 连接器在这台主机上装不了（可能是空间不足、文件没有传完整，或主目录不允许写入、运行程序）"))
            }
            host.isPaired = true
        }
        if !host.isRunning, !ToloHostPackage.succeeded(try await connection.exec(ToloHostPackage.startCommand), "tolo-running") {
            throw Problem(message: String(localized: "Tolo 连接器在这台主机上没有启动，详情见主机上的 ~/.tolo-connect/connector.log"))
        }
        return true
    }

    private static var cannotStop: String { String(localized: "没能停止或移除这台主机上的 Tolo 连接器，可以重试") }

    private func stop(_ phase: Phase) -> Bool {
        self.phase = phase
        return false
    }

    /// 两头原样对接，直到哪一头断开。
    private func join(_ connection: any MarkedSSHConnection, connected: () -> Void) async throws {
        if phase != .reconnecting { phase = .connecting }
        let remote: AgentdSocket
        do { remote = try await connection.attach(ToloHostPackage.channelCommand, after: ToloHostPackage.marker) } catch {
            await connection.close()
            throw error
        }
        defer { remote.close() } // 关了它，SSH 连接随之归还。
        let local = try await environment.openRuntime()
        defer { local.close() }
        try Task.checkCancellation()
        phase = .connected
        connected()
        await ToloChannelJoint.run(remote, local)
    }

    // MARK: 停用

    /// 从主机上移除：停下连接器、删文件，再撤掉令牌。主机连不上时仍可以只撤令牌（`revokeOnly`），主机上的文件留着但再也用不了。
    func remove(revokeOnly: Bool = false) async throws {
        await cancel()
        if !revokeOnly {
            let connection = try await environment.connect()
            defer { Task { await connection.close() } }
            guard ToloHostPackage.succeeded(try await connection.exec(ToloHostPackage.stopCommand), "tolo-stopped") else {
                throw Problem(message: Self.cannotStop)
            }
            guard ToloHostPackage.succeeded(try await connection.exec(ToloHostPackage.removeCommand), "tolo-removed") else {
                throw Problem(message: Self.cannotStop)
            }
        }
        try await environment.unpair()
        phase = .idle
    }

    /// 用户同意现在就换：停下（正在做的会中断），换上包里的，再接上。
    func updateNow() async throws {
        await cancel()
        let connection = try await environment.connect()
        let output = try await connection.exec(ToloHostPackage.stopCommand)
        await connection.close()
        guard ToloHostPackage.succeeded(output, "tolo-stopped") else { throw Problem(message: Self.cannotStop) }
        start()
    }
}

/// 两条字节流对接。内容是连接器自己的协议，这里不看。
nonisolated enum ToloChannelJoint {
    static func run(_ one: AgentdSocket, _ two: AgentdSocket) async {
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await pump(one, two) }
                group.addTask { await pump(two, one) }
                // 哪一头先断，整条就断。`read` 不响应取消：关掉它才回得来。
                await group.next()
                one.close()
                two.close()
            }
        } onCancel: {
            one.close()
            two.close()
        }
    }

    /// 写完一段再读下一段：对方收得慢时这边也停下，不在内存里攒。
    private static func pump(_ source: AgentdSocket, _ target: AgentdSocket) async {
        while let bytes = await source.read() { guard await target.write(bytes) else { return } }
    }
}
