import Foundation
import Observation
import SwiftData

/// 内嵌的 Tolo 用着哪些 SSH 主机（`docs/tolo-ssh.md`）。试验功能：只在试验包里有，缺省关着。
@MainActor
@Observable
final class ToloSSHHosts {
    /// 记在本机的一台：没有任何密钥。
    struct Record: Codable, Equatable {
        /// 主机的名字：从 uTerm 里删掉之后还要认得出是哪台。
        var name = ""
        /// 在本机的 Tolo 里登记成了哪台电脑。
        var computer: String?
        /// 打开 Tolo 时自动接上：用户没有断开过。
        var isWanted = false
        /// 主机删了、只在本机撤销的：后端那边还没撤成，下次接着撤。
        var isRevoked = false
    }

    struct Environment {
        var server: ToloServerClient
        var connect: @MainActor (_ server: UUID) async throws -> any MarkedSSHConnection
        var consent: RemoteInstallConsentCenter
        var target: @MainActor (_ server: UUID) -> RemoteInstallHost
        var manifest: ToloHostPackage.Manifest?
        var binary: @Sendable (_ architecture: String) async -> Data?
        var openRuntime: @MainActor () async throws -> AgentdSocket
        var defaults: UserDefaults
        /// 不再用后端了。
        var idle: @MainActor () -> Void
        var retryDelays: [Duration] = [1, 3, 10, 30, 60].map { .seconds($0) }
    }

    /// 这个包里有没有这项功能：带着主机用的连接器，而且不是正式版。
    static let isOffered = ToloHost.isBundled && AppIdentity.base != AppIdentity.officialBase && ToloHostPackage.manifest() != nil
    static let shared = ToloSSHHosts(environment: .live)
    /// 主机在哪个库里（App 启动时装）。
    static var container: ModelContainer?

    private(set) var records: [UUID: Record]
    private(set) var hosts: [UUID: ToloSSHHost] = [:]
    @ObservationIgnored private let environment: Environment

    init(environment: Environment) {
        self.environment = environment
        let saved = environment.defaults.data(forKey: DefaultsKey.toloSSHHosts).flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) } ?? [:]
        records = Dictionary(uniqueKeysWithValues: saved.compactMap { key, record in UUID(uuidString: key).map { ($0, record) } })
    }

    // MARK: 一台主机

    /// 用着、用过的；没用过为 nil。
    func host(_ id: UUID) -> ToloSSHHost? { hosts[id] }
    func isKnown(_ id: UUID) -> Bool { records[id].map { !$0.isRevoked } ?? false }
    func name(_ id: UUID) -> String { records[id]?.name ?? "" }
    /// 接着的、正在接的。
    var isInUse: Bool { hosts.values.contains { $0.isActive } }

    /// 用户点了「在 Tolo 中使用」。
    func use(_ id: UUID) {
        let target = environment.target(id)
        change(id) { $0.isWanted = true; $0.isRevoked = false; $0.name = target.name }
        // 上次没同意、现在又点了要用：重新问一次。
        if environment.consent.store.decision(.toloConnector, on: target) == false { environment.consent.store.forget(.toloConnector, on: target) }
        start(id)
    }

    private func start(_ id: UUID) {
        let host = hosts[id] ?? make(id)
        hosts[id] = host
        host.start()
    }

    /// 断开；主机上的会话照做。
    func disconnect(_ id: UUID) async {
        change(id) { $0.isWanted = false }
        await hosts[id]?.disconnect()
        idleIfUnused()
    }

    /// 从主机上移除，再作废它的登记。`revokeOnly`：主机连不上时只作废登记，主机上的文件留着，但再也用不了。
    func remove(_ id: UUID, revokeOnly: Bool) async throws {
        let host = hosts[id] ?? make(id)
        hosts[id] = host
        change(id) { $0.isWanted = false }
        try await host.remove(revokeOnly: revokeOnly)
        forget(id)
        // 下次再用，重新说明、重新问。
        environment.consent.store.forget(.toloConnector, on: environment.target(id))
        idleIfUnused()
    }

    /// 打开 Tolo 时：没断开过的接回来，没撤成的接着撤。
    func resume() {
        guard isOn else { return }
        for (id, record) in records {
            if record.isRevoked { Task { await revoke(id) } } else if record.isWanted, hosts[id]?.isActive != true { start(id) }
        }
    }

    /// 主机从 uTerm 里删了：断开，作废登记。主机上的文件留着，但再也用不了。
    func serverDeleted(_ id: UUID) {
        guard records[id] != nil else { return }
        change(id) { $0.isWanted = false; $0.isRevoked = true }
        Task {
            await hosts[id]?.disconnect()
            await revoke(id)
        }
    }

    private func revoke(_ id: UUID) async {
        guard let record = records[id], record.isRevoked else { return }
        if let computer = record.computer { guard (try? await environment.server.unregister(computer)) != nil else { return } }
        forget(id)
        idleIfUnused()
    }

    /// 设置里关掉：都断开，登记留着。
    func turnedOff() {
        for host in hosts.values where host.isActive { Task { await host.disconnect(); idleIfUnused() } }
    }

    var isOn: Bool { environment.defaults.bool(forKey: DefaultsKey.toloUsesSSHHosts) }

    private func idleIfUnused() { if !isInUse { environment.idle() } }

    #if DEBUG
    func pose(_ id: UUID, name: String, _ phase: ToloSSHHost.Phase, isUpdateWaiting: Bool = false) {
        records[id] = Record(name: name)
        hosts[id] = make(id)
        hosts[id]?.pose(phase, isUpdateWaiting: isUpdateWaiting)
    }
    #endif

    // MARK: 记账

    private func forget(_ id: UUID) {
        hosts[id] = nil
        records[id] = nil
        save()
    }

    private func change(_ id: UUID, _ change: (inout Record) -> Void) {
        change(&records[id, default: Record()])
        save()
    }

    private func save() {
        let saved = Dictionary(uniqueKeysWithValues: records.map { ($0.key.uuidString, $0.value) })
        environment.defaults.set(try? JSONEncoder().encode(saved), forKey: DefaultsKey.toloSSHHosts)
    }

    private func make(_ id: UUID) -> ToloSSHHost {
        let environment = environment
        return ToloSSHHost(environment: .init(
            connect: { try await environment.connect(id) },
            consent: { await environment.consent.decide(.toloConnector, on: environment.target(id)) },
            package: { environment.manifest?.package($0) }, binary: environment.binary,
            isRegistered: { [weak self] in
                guard let computer = self?.records[id]?.computer else { return false }
                return try await environment.server.isRegistered(computer)
            },
            pair: { [weak self] in
                // 名字用不带说明的主机名：在 Tolo 里就靠它认。
                let made = try await environment.server.register(name: environment.target(id).name)
                self?.change(id) { $0.computer = made.id }
                return made.configuration
            },
            unpair: { [weak self] in
                guard let computer = self?.records[id]?.computer else { return }
                try await environment.server.unregister(computer)
                self?.change(id) { $0.computer = nil }
            },
            openRuntime: environment.openRuntime, retryDelays: environment.retryDelays))
    }
}

extension ToloSSHHosts.Environment {
    @MainActor static var live: Self {
        let client = LocalShellService.shared.client, manifest = ToloHostPackage.manifest()
        func profile(_ id: UUID) -> ServerProfile? {
            var descriptor = FetchDescriptor<ServerProfile>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 1
            return try? ToloSSHHosts.container?.mainContext.fetch(descriptor).first
        }
        return .init(
            server: ToloServerClient(connect: { try await client.openTolo() }),
            connect: { id in
                guard let container = ToloSSHHosts.container, let profile = profile(id) else {
                    throw ToloSSHHost.Problem(message: String(localized: "找不到这台主机，它可能已被删除。"))
                }
                // 不在这里问要不要信任：没信任过、和信任过的不一样，都停下，让用户到终端里去核对。
                let gate = ClaudeHistoryHostKeyGate()
                do { return try await SFTPSession.connect(profile: profile, container: container, approver: gate.approver, approvesInteractively: false) } catch {
                    guard gate.wasChallenged else { throw ToloFailure(what: gate.failureMessage(for: error)) }
                    throw ToloSSHHost.Problem(message: String(localized: "这台主机的密钥还没有被信任，或者和已信任的不一致，已停止连接。请先在终端里连接这台主机，核对它的密钥。"))
                }
            },
            consent: .shared,
            target: { id in .server(id, name: profile(id)?.installPromptName ?? String(localized: "该主机")) },
            manifest: manifest,
            binary: { architecture in
                guard let manifest else { return nil }
                return await Task.detached { ToloHostPackage.binary(architecture, manifest: manifest) }.value
            },
            openRuntime: { AgentdSocket(try await client.openToloRuntime()) },
            defaults: .standard,
            idle: { ToloHost.shared.leaveIfUnused() })
    }
}
