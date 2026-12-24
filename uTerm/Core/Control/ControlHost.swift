import Foundation

/// 命令行里的一台主机：用户保存的 SSH 主机，或 Provider 列出的一个目标（终端、文件、命令都经 Provider 的通道）。
///
/// 对调用方是透明的：两种都用同一个 `-H` 指定（名字的三级匹配、歧义、UUID 直达规则一样，见 `HostResolver`），
/// `run` / `sftp` / `terminal` 的请求与输出形状一样，`run --sudo` 也一样（授权与密码在 Provider 页里设）。只有 SSH 才有的
/// 东西（主机密钥、端口转发、跳板机、部署中继）对 Provider 目标回一句清楚的「不支持」。
enum ControlHost {
    case ssh(ServerProfile)
    case provider(ControlProviderHost)

    var id: UUID {
        switch self {
        case .ssh(let profile): profile.id
        case .provider(let target): target.id
        }
    }

    var name: String {
        switch self {
        case .ssh(let profile): profile.name
        case .provider(let target): target.name
        }
    }
}

/// Provider 的一个目标，命令行看到的样子。只收有终端、文件、命令之一的目标（`ControlProviderHost.cliFeatures`）。
struct ControlProviderHost {
    let row: ProviderDirectory.Row
    /// 此刻可不可用（目录连不上时一律不可用）。
    let availability: ProviderTarget.Availability

    /// 命令行用得上的通道，顺序同协议。
    nonisolated static let cliFeatures: [ProviderFeature] = [.terminal, .files, .exec]

    var id: UUID { row.hostID }
    var name: String { row.target.name }
    var target: ProviderTarget { row.target }
    var account: ProviderAccount { row.account }

    func has(_ feature: ProviderFeature) -> Bool { target.has(feature) }

    var features: [String] { Self.cliFeatures.filter(has).map(\.rawValue) }

    /// 这个账户还授权着，目标也可用。
    var isUsable: Bool { account.isAuthorized && availability.isReady }

    /// 不能用的原因（能用时为 nil）。
    var unavailableReason: String? {
        guard account.isAuthorized else {
            return String(localized: "Provider「\(account.name)」的授权已失效，要用户在 uTerm 的 Provider 页里重新授权")
        }
        guard !availability.isReady else { return nil }
        let text = ProviderCopy.availability(availability)
        guard let reason = availability.reason, !reason.isEmpty else { return text }
        return String(localized: "\(text)：\(reason)", comment: "状态：原因")
    }
}

/// 一次解析用的全部候选：SSH 主机在前（与界面同序），Provider 的目标在后（按账户添加的先后、目录里的顺序）。
struct ControlHostCatalog {
    let profiles: [ServerProfile]
    let providers: [ControlProviderHost]

    var hosts: [ControlHost] { profiles.map(ControlHost.ssh) + providers.map(ControlHost.provider) }
}

/// 只有 SSH 主机才有的东西。对 Provider 目标用它说清楚，不装作能用。
enum ControlSSHOnly {
    case hostKey, forward, relay, jumpHost

    func failure(_ target: ControlProviderHost) -> ControlFailure {
        let name = target.name
        let provider = target.account.name
        switch self {
        case .hostKey:
            return ControlFailure(code: .invalid_request, message: String(localized: "「\(name)」是 Provider「\(provider)」的目标，没有 SSH 主机密钥：连接由 Provider 的授权保护，不需要也不能 trust。直接 run / sftp 即可。"))
        case .forward:
            return ControlFailure(code: .invalid_request, message: String(localized: "「\(name)」是 Provider「\(provider)」的目标，命令行暂不支持对它做端口转发。"))
        case .relay:
            return ControlFailure(code: .invalid_request, message: String(localized: "「\(name)」是 Provider「\(provider)」的目标，暂不支持在它上面部署中继。"))
        case .jumpHost:
            return ControlFailure(code: .invalid_request, message: String(localized: "「\(name)」是 Provider「\(provider)」的目标，不能当跳板机。"))
        }
    }
}

extension ControlHandler {

    // MARK: - 候选

    /// Provider 的目标里命令行能用的那些（有终端、文件、命令之一）。没添加 Provider、或测试里没给时为空。
    func providerHosts(_ deps: Dependencies) -> [ControlProviderHost] {
        guard let directory = deps.providers?.directory else { return [] }
        return directory.sections.flatMap(\.rows).compactMap { row in
            guard ControlProviderHost.cliFeatures.contains(where: row.target.has) else { return nil }
            return ControlProviderHost(row: row, availability: directory.availability(of: row))
        }
    }

    func hostCatalog(_ deps: Dependencies) -> ControlHostCatalog {
        ControlHostCatalog(profiles: sortedProfiles(deps), providers: providerHosts(deps))
    }

    /// 取一次目录（协议第 4 节的限流：至多每 60 秒一次，由 `ProviderDirectory.refresh` 守着），最多等 `limit`：
    /// Provider 连不上时不能让 `hosts` 一直卡着，等不到就用手上的那份，取目录在后台接着做完。
    func refreshProviderCatalogs(_ deps: Dependencies, within limit: Duration = .seconds(5)) async {
        guard let directory = deps.providers?.directory, !directory.accounts.isEmpty else { return }
        let state = RefreshState()
        Task {
            await directory.refresh()
            state.done = true
        }
        let deadline = ContinuousClock.now + limit
        while !state.done, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private final class RefreshState {
        var done = false
    }

    // MARK: - 快照

    func hostSnapshot(_ host: ControlHost, held: Set<UUID>, _ deps: Dependencies) -> ControlHostSnapshot {
        switch host {
        case .ssh(let profile):
            return hostSnapshot(profile, held: held, deps)
        case .provider(let target):
            return providerSnapshot(target, held: held, deps)
        }
    }

    /// 旧字段给合理的值：`host` / `port` 是 Provider 的地址，`username` 是批准这台设备的账户，`authMethod` 是
    /// `provider`；没有命令与终端、只有文件的目标 `sftpOnly` 为 true。`cliSudo` 是 Provider 页里给这个目标的授权
    /// （读不出来时按没有）。
    private func providerSnapshot(_ target: ControlProviderHost, held: Set<UUID>,
                                  _ deps: Dependencies) -> ControlHostSnapshot {
        let base = target.account.endpoint?.base
        var snapshot = ControlHostSnapshot(
            id: target.id.uuidString,
            name: target.name,
            host: target.account.host,
            port: base?.port ?? (base?.scheme == "http" ? 80 : 443),
            username: target.account.accountName ?? "",
            authMethod: "provider",
            group: target.target.group.flatMap { $0.isEmpty ? nil : $0 },
            sftpOnly: !target.has(.exec) && !target.has(.terminal),
            pinned: false,
            cliConnected: held.contains(target.id),
            activeForwards: 0,
            cliSudo: target.has(.sudo) || ((try? deps.providers?.directory.sudoSettings(for: target.account.id))?.allows(target.id) ?? false)
        )
        snapshot.kind = "provider"
        snapshot.provider = target.account.name
        snapshot.targetKind = target.target.kind
        snapshot.features = target.features
        snapshot.available = target.isUsable
        snapshot.unavailableReason = target.unavailableReason
        return snapshot
    }

    // MARK: - 能力与门槛

    /// 主机级硬规则：SSH 主机看 `sftpOnly`；Provider 目标看 Provider 开放了哪些通道（`features`）。
    func requireCapable(_ host: ControlHost, action: ControlAction) throws(ControlFailure) {
        switch host {
        case .ssh(let profile):
            try requireExecCapable(profile, action: action)
        case .provider(let target):
            try requireCapable(target, action: action)
        }
    }

    private func requireCapable(_ target: ControlProviderHost, action: ControlAction) throws(ControlFailure) {
        let name = target.name
        let provider = target.account.name
        if action.group == .sftp {
            guard target.has(.files) else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "「\(name)」（Provider「\(provider)」）没有开放文件通道，不能用 sftp。"))
            }
            return
        }
        guard action.requiresExecCapableHost else { return }
        if action == .terminalOpen || action == .terminalSend {
            guard target.has(.terminal), target.target.canControl else {
                throw ControlFailure(code: .host_sftp_only, message: String(localized: "「\(name)」（Provider「\(provider)」）没有开放终端，不能在它上面开终端或往终端里写。"))
            }
            return
        }
        guard target.has(.exec) else {
            let hint = target.has(.terminal)
                ? String(localized: "要在它上面跑命令，用 `utermctl terminal open -H \(name) -- <命令>` 在终端里跑。")
                : ""
            throw ControlFailure(code: .host_sftp_only, message: String(localized: "「\(name)」（Provider「\(provider)」）没有开放命令通道，不能用 run 跑命令。\(hint)"))
        }
    }

    /// 只有 SSH 主机才能做的动作：Provider 目标回一句清楚的「不支持」。
    func sshProfile(_ host: ControlHost, for feature: ControlSSHOnly) throws(ControlFailure) -> ServerProfile {
        switch host {
        case .ssh(let profile): return profile
        case .provider(let target): throw feature.failure(target)
        }
    }

    // MARK: - 建连输入

    /// 一台主机的建连输入。Provider 目标在这里过三道门槛：账户还授权着、目标可用、这条连接第一次建立时的本机验证
    /// （用户开了「控制前先验证」时，`ProviderDirectory.confirmOpening`；连接池已经握着它的不再验）。
    ///
    /// 失败一律抛 `ControlConnectError`，调用方照 SSH 建连失败那样翻成响应（`auth_failed` / `connect_failed` /
    /// `authorization_denied`）。
    func connectionSpec(for host: ControlHost, entry: ProviderEntryPoint, _ deps: Dependencies) async throws -> HostConnectionSpec {
        switch host {
        case .ssh(let profile):
            return try HostConnectionSpec.resolve(profile: profile, container: deps.modelContainer)
        case .provider(let target):
            return try await providerSpec(target, entry: entry, deps)
        }
    }

    private func providerSpec(_ target: ControlProviderHost, entry: ProviderEntryPoint,
                              _ deps: Dependencies) async throws -> HostConnectionSpec {
        guard let directory = deps.providers?.directory else {
            throw ControlConnectError.connectRejected(String(localized: "uTerm 尚未完成启动"))
        }
        guard target.account.isAuthorized else {
            throw ControlConnectError.authFailed(target.unavailableReason ?? "")
        }
        if let reason = target.unavailableReason {
            throw ControlConnectError.connectRejected(reason)
        }
        if !(await deps.pool.heldHostIDs()).contains(target.id) {
            guard await directory.confirmOpening(target.target, for: entry) else {
                throw ControlConnectError.localConfirmDenied
            }
        }
        let hostID = target.id
        let name = target.name
        let route = ProviderHostRoute(shell: { [weak directory] in
            try await MainActor.run {
                guard let directory, let row = directory.row(hostID: hostID) else {
                    throw ControlConnectError.connectRejected(String(localized: "「\(name)」已经不在 Provider 的目录里了"))
                }
                guard let shell = directory.shell(for: row) else {
                    let current = ControlProviderHost(row: row, availability: directory.availability(of: row))
                    let reason = current.unavailableReason ?? ProviderChannelError.execUnavailable.localizedDescription
                    throw row.account.isAuthorized
                        ? ControlConnectError.connectRejected(reason)
                        : ControlConnectError.authFailed(reason)
                }
                return shell
            }
        })
        return HostConnectionSpec(id: hostID, name: name, provider: route)
    }
}
