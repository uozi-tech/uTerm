import Foundation
import SwiftData

/// 执行组：`run` / `run-many` / `quick-commands` / `quick-run`。
///
/// 全组共同的硬约束：
/// - `run*` 与 `quick-run` 是 mutation（shell 无法可靠分类读写），门禁已在
///   `ControlHandler.handle` 统一判过，这里只判主机级 `sftpOnly`。
/// - 超时按**静默**判（`SupervisedExec`）：连续 `timeoutSeconds` 秒没有输出、或跑满
///   `maxDurationSeconds`，就对远端进程组 TERM → KILL。拿不到进程组号时退回「放手
///   不等」，此时**命令可能还在远端跑**，文案要写明（看 `killed`）。
/// - 未知 / 变更的主机密钥一律拒绝并回 fingerprint，绝不自动 TOFU。
extension ControlHandler {

    func handleRun(
        _ request: ControlRequest,
        _ deps: Dependencies
    ) async throws -> ControlResponse {
        switch request.action {
        case .run:
            return try await runResponse(request, deps)
        case .runMany:
            return try await runManyResponse(request, deps)
        case .quickCommands:
            return quickCommandsResponse(request, deps)
        case .quickRun:
            return try await quickRunResponse(request, deps)
        default:
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "动作 \(request.action.rawValue) 不属于执行组")
            )
        }
    }

    // MARK: - run

    private func runResponse(
        _ request: ControlRequest,
        _ deps: Dependencies
    ) async throws -> ControlResponse {
        let host = try await resolveHost(request.host ?? "")
        try requireCapable(host, action: .run)
        let command = try Self.commandText(request)
        let limits = Self.limits(request)
        var sudo: ControlSudo.Mode?
        if request.sudo == true {
            try requireSudoGrant(host, deps)
            sudo = try sudoMode(for: host, deps).get()
        }
        let name = host.name

        let spec: HostConnectionSpec
        do {
            spec = try await connectionSpec(for: host, entry: .terminal, deps)
        } catch let error as ControlConnectError {
            return response(for: error, id: request.id, host: name)
        }

        let outcome = await Self.execute(
            target: RunTarget(spec: spec, name: name, sudo: sudo),
            command: command,
            limits: limits,
            pool: deps.pool
        )

        if let connectError = outcome.connectError {
            var failure = response(for: connectError, id: request.id, host: name)
            failure.results = [outcome.result]
            return failure
        }
        if outcome.result.timedOut {
            let reason = outcome.result.errorMessage ?? String(localized: "命令超时")
            return .failure(
                id: request.id,
                code: .command_timeout,
                message: String(localized: "\(reason)需要长跑、又长时间没有输出的命令，请用 setsid / systemd-run 丢到后台（nohup … & 仍在同一进程组，超时会被一起终止），再用 `run` 查状态。"),
                results: [outcome.result]
            )
        }
        // 执行阶段失败（连接是好的，命令没跑成）：不是 ok，也不该冒充 connect_failed。
        if let raw = outcome.result.errorCode {
            return .failure(
                id: request.id,
                code: ControlErrorCode(rawValue: raw) ?? .operation_failed,
                message: outcome.result.errorMessage ?? String(localized: "在「\(name)」上执行失败"),
                results: [outcome.result]
            )
        }
        let exitText = outcome.result.exitCode.map(String.init) ?? String(localized: "未知", comment: "退出码未知")
        return .success(
            id: request.id,
            message: String(localized: "在「\(name)」上执行完成，退出码 \(exitText)"),
            result: outcome.result
        )
    }

    // MARK: - run-many

    private func runManyResponse(
        _ request: ControlRequest,
        _ deps: Dependencies
    ) async throws -> ControlResponse {
        let needles = Self.hostNeedles(request)
        guard !needles.isEmpty else {
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "缺少主机：run-many 至少要一个 `-H <主机>`")
            )
        }
        let command = try Self.commandText(request)
        let limits = Self.limits(request)
        // 主机解析失败**整条拒绝**，不做部分执行 —— 名字打错时半数机器已经跑了命令
        // 是最难收拾的局面。认证解析失败则只算该台失败（那是连接问题，不是指错机器）。
        let prepared = try await prepareTargets(needles, action: .runMany, sudo: request.sudo == true, deps)

        let results = await Self.runAll(
            prepared.targets, command: command, limits: limits, pool: deps.pool)
        return batchResponse(
            id: request.id,
            prefix: "",
            results: results,
            note: Self.mergedNote(prepared.merged)
        )
    }

    // MARK: - quick-commands

    private func quickCommandsResponse(
        _ request: ControlRequest,
        _ deps: Dependencies
    ) -> ControlResponse {
        let profiles = sortedProfiles(deps)
        var nameByID: [UUID: String] = [:]
        for profile in profiles { nameByID[profile.id] = profile.name }
        let snapshots = quickCommands(deps).map { command in
            ControlQuickCommandSnapshot(
                id: command.id.uuidString,
                name: command.name,
                command: command.command,
                serverIDs: command.serverIDs.map(\.uuidString),
                serverNames: command.serverIDs.map { nameByID[$0] ?? $0.uuidString },
                lastRunAt: ControlProtocol.iso8601(command.lastRunAt)
            )
        }
        return .success(
            id: request.id,
            message: snapshots.isEmpty ? String(localized: "还没有快捷命令") : String(localized: "共 \(snapshots.count) 条快捷命令"),
            quickCommands: snapshots
        )
    }

    // MARK: - quick-run

    /// 按名字 / id 跑一条快捷命令。目标 = 请求里的 `hosts`（覆盖），否则命令自带的
    /// `serverIDs`。跑完写 30 天执行日志（与欢迎页「动作」里跑的记录同表同字段）。
    private func quickRunResponse(
        _ request: ControlRequest,
        _ deps: Dependencies
    ) async throws -> ControlResponse {
        guard let needle = Self.trimmed(request.name) ?? Self.trimmed(request.command) else {
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "缺少快捷命令名（先跑 `utermctl quick-commands` 看有哪些）")
            )
        }
        let commands = quickCommands(deps)
        let candidates = commands.map { HostResolver.Candidate(id: $0.id, name: $0.name) }
        let command: QuickCommand
        switch HostResolver.resolve(needle, in: candidates) {
        case .matched(let id):
            guard let match = commands.first(where: { $0.id == id }) else {
                throw ControlFailure(code: .invalid_request, message: String(localized: "没有名为「\(needle)」的快捷命令"))
            }
            command = match
        case .ambiguous(let matches):
            let names = matches.map(\.name).joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "「\(needle)」匹配到 \(matches.count) 条快捷命令：\(names)。改用 UUID 重试。")
            )
        case .notFound:
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "没有名为「\(needle)」的快捷命令（跑 `utermctl quick-commands` 看有哪些）")
            )
        }

        let shell = command.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !shell.isEmpty else {
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "快捷命令「\(command.name)」没有等效 shell 命令（AI 介入命令），CLI 跑不了它 —— 请在 uTerm 界面里运行，或用 `run` 自己下发命令。")
            )
        }

        // 目标：请求里的 --host 覆盖优先，其次命令自带的绑定。
        let overrides = Self.hostNeedles(request)
        let prepared: [PreparedTarget]
        let merged: Int
        let sudo = request.sudo == true
        if overrides.isEmpty {
            prepared = await preparedTargets(forServerIDs: command.serverIDs, action: .quickRun, sudo: sudo, deps)
            merged = command.serverIDs.count - prepared.count
        } else {
            let resolved = try await prepareTargets(overrides, action: .quickRun, sudo: sudo, deps)
            prepared = resolved.targets
            merged = resolved.merged
        }
        guard !prepared.isEmpty else {
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "快捷命令「\(command.name)」没有绑定任何主机，也没有给 `-H`")
            )
        }

        let startedAt = Date()
        let limits = Self.limits(request)
        let results = await Self.runAll(prepared, command: shell, limits: limits, pool: deps.pool)
        let totalMs = Int(Date().timeIntervalSince(startedAt) * 1000)

        // 写 30 天日志：字段与 `QuickCommandRunner.run` 记的那份一致，欢迎页的执行
        // 日志里能直接看到 CLI 跑的这次。`recordRun` 自己会更新 lastRunAt / runCount，
        // 所以**不**再调 `recordInvocation`（会把次数记两遍）。
        // 目标已按 hostID 去重，理论上不会撞键；仍用 `uniquingKeysWith` 而不是
        // `uniqueKeysWithValues` —— 后者撞键直接 trap，为一行日志字段崩掉整个 app
        // 是不划算的买卖。
        let endpoints = Dictionary(
            prepared.map { ($0.hostID, $0.endpoint) }, uniquingKeysWith: { first, _ in first })
        let logged = results.map { result in
            QuickCommandServerResult(
                serverID: UUID(uuidString: result.hostID) ?? UUID(),
                serverName: result.host,
                endpoint: endpoints[UUID(uuidString: result.hostID) ?? UUID()] ?? "",
                exitCode: result.exitCode,
                durationMs: result.durationMs,
                ok: result.errorCode == nil && result.exitCode == 0,
                sudo: result.sudo
            )
        }
        QuickCommandStore(context: deps.modelContainer.mainContext)
            .recordRun(
                commandID: command.id,
                startedAt: startedAt,
                durationMs: totalMs,
                results: logged
            )

        return batchResponse(
            id: request.id,
            prefix: String(localized: "快捷命令「\(command.name)」："),
            results: results,
            note: Self.mergedNote(merged)
        )
    }

    // MARK: - 多主机结果收口

    /// 一台算不算成功：没有连接层错误码，且远端退出码是 0。
    nonisolated static func isSuccess(_ result: ControlRunResult) -> Bool {
        result.errorCode == nil && result.exitCode == 0
    }

    /// 去重提示。`-H web1 -H web1`、名字 + UUID、大小写变体都会解析到同一台，
    /// 结果数组按**去重后的主机**一台一条，所以要在 message 里说清楚。
    nonisolated static func mergedNote(_ merged: Int) -> String {
        merged > 0 ? String(localized: "（有 \(merged) 个重复的 -H 已合并，结果按主机去重）") : ""
    }

    /// `run-many` / `quick-run` 的统一收口。
    ///
    /// **不再恒 `ok: true`**：全失败也退出 0 的话，`utermctl run-many … && 继续` 这种
    /// 写法就成了陷阱。有成有败 → `run_partial_failure`，一台没成 → `run_failed`；
    /// 逐条结果照旧在 `results` 里。
    ///
    /// 顶层 `hostKey` 填**第一台**需要处理主机密钥的主机（模型读顶层就能拿到指纹去
    /// `trust`）；多台都要处理时，逐条的 `results[].hostKey` 是完整的那份。
    func batchResponse(
        id: String?,
        prefix: String,
        results: [ControlRunResult],
        note: String
    ) -> ControlResponse {
        let failed = results.filter { !Self.isSuccess($0) }
        guard !failed.isEmpty else {
            return .success(
                id: id,
                message: String(localized: "\(prefix)\(results.count) 台全部执行成功\(note)"),
                results: results
            )
        }
        let pendingKey = results.first { $0.hostKey != nil }
        let allFailed = failed.count == results.count
        var message = allFailed
            ? String(localized: "\(prefix)\(results.count) 台全部失败\(note)")
            : String(localized: "\(prefix)\(results.count) 台中 \(failed.count) 台失败\(note)")
        if let info = pendingKey?.hostKey, let fingerprint = info.fingerprint {
            let host = pendingKey?.host ?? info.host
            message = String(localized: "\(message)。主机「\(host)」的密钥需要先处理（\(fingerprint)）—— 逐条的 hostKey 里有全部待处理的主机。")
        }
        return .failure(
            id: id,
            code: allFailed ? .run_failed : .run_partial_failure,
            message: message,
            hostKey: pendingKey?.hostKey,
            results: results
        )
    }

    // MARK: - 目标准备

    /// 一台待执行的主机。`ready` 已解析出建连输入；`failed` 是解析阶段就定了的失败
    /// （认证材料缺失 / `sftpOnly`），不必再去建连。
    nonisolated struct PreparedTarget: Sendable {
        let hostID: UUID
        let hostName: String
        let endpoint: String
        let target: RunTarget?
        let failure: (code: ControlErrorCode, message: String)?
    }

    nonisolated struct RunTarget: Sendable {
        let spec: HostConnectionSpec
        let name: String
        /// 非 nil = `run --sudo`，以及这台主机拿什么回答 sudo 的提示。
        var sudo: ControlSudo.Mode? = nil

        /// Provider 的目标：sudo 失败时让用户去 Provider 页改，而不是去主机编辑表单。
        var isProvider: Bool { spec.ssh == nil }
    }

    /// 按名字 / UUID 逐个解析。**任一主机解析失败整条拒绝**（不部分执行）；
    /// 认证解析失败只标记该台。
    ///
    /// 两件事顺带在这里做掉：
    /// - **按 hostID 去重（保留首个）**。`-H web1 -H web1`、`-H web1 -H <UUID>`、
    ///   大小写变体都会解析到同一台；不去重的话同一条命令在同一台机器上跑两遍，
    ///   而且 `quick-run` 的端点字典会因重复键直接 trap。
    /// - **只 fetch + 排序一次 `ServerProfile`**，再把候选喂给 `resolveHost(_:in:_:)`。
    ///
    /// `sudo` 时没打开「命令行自动 sudo」的主机和仅 SFTP 一样**整条拒绝**：不能在一半机器上用 sudo 跑了才发现另一半不行。
    private func prepareTargets(
        _ needles: [String],
        action: ControlAction,
        sudo: Bool = false,
        _ deps: Dependencies
    ) async throws(ControlFailure) -> (targets: [PreparedTarget], merged: Int) {
        var resolved: [ControlHost] = []
        var seen = Set<UUID>()
        var merged = 0
        for host in try await resolveHosts(needles, deps) {
            try requireCapable(host, action: action)
            if sudo { try requireSudoGrant(host, deps) }
            guard seen.insert(host.id).inserted else {
                merged += 1
                continue
            }
            resolved.append(host)
        }
        var targets: [PreparedTarget] = []
        for host in resolved { targets.append(await preparedTarget(host, sudo: sudo, deps)) }
        return (targets, merged)
    }

    /// 快捷命令自带的绑定：档案已删 / 仅 SFTP 的主机各自记一条失败，不拖垮整批
    /// （用户在界面里跑同一条命令时也是逐台成败）。
    private func preparedTargets(
        forServerIDs ids: [UUID],
        action: ControlAction,
        sudo: Bool = false,
        _ deps: Dependencies
    ) async -> [PreparedTarget] {
        var byID: [UUID: ControlHost] = [:]
        for host in hostCatalog(deps).hosts { byID[host.id] = host }
        var seen = Set<UUID>()
        var targets: [PreparedTarget] = []
        for id in ids where seen.insert(id).inserted {
            guard let host = byID[id] else {
                targets.append(PreparedTarget(
                    hostID: id,
                    hostName: id.uuidString,
                    endpoint: "",
                    target: nil,
                    failure: (.host_not_found, String(localized: "主机档案已不存在（\(id.uuidString)）"))
                ))
                continue
            }
            do throws(ControlFailure) {
                try requireCapable(host, action: action)
            } catch {
                targets.append(PreparedTarget(hostID: id, hostName: host.name, endpoint: Self.endpoint(host),
                                              target: nil, failure: (error.code, error.message)))
                continue
            }
            targets.append(await preparedTarget(host, sudo: sudo, deps))
        }
        return targets
    }

    private func preparedTarget(_ host: ControlHost, sudo: Bool = false, _ deps: Dependencies) async -> PreparedTarget {
        func failed(_ code: ControlErrorCode, _ message: String) -> PreparedTarget {
            PreparedTarget(hostID: host.id, hostName: host.name, endpoint: Self.endpoint(host), target: nil,
                           failure: (code, message))
        }
        var mode: ControlSudo.Mode?
        if sudo {
            do throws(ControlFailure) {
                try requireSudoGrant(host, deps)
                mode = try sudoMode(for: host, deps).get()
            } catch {
                return failed(error.code, error.message)
            }
        }
        do {
            let spec = try await connectionSpec(for: host, entry: .terminal, deps)
            return PreparedTarget(
                hostID: host.id,
                hostName: host.name,
                endpoint: Self.endpoint(host),
                target: RunTarget(spec: spec, name: host.name, sudo: mode),
                failure: nil
            )
        } catch let error as ControlConnectError {
            return failed(error.code, error.message(host: host.name))
        } catch {
            return failed(.auth_failed, FriendlyError.describe(error))
        }
    }

    // MARK: - sudo

    /// 主机级授权：「命令行自动 sudo」SSH 主机只能在主机编辑表单里打开（`CLISudoGrants`），Provider 目标只能在
    /// Provider 页里打开（`ProviderSudoSettings`），命令行没有动作能改它们。
    ///
    /// Provider 目标的授权在钥匙串里，此刻读不出来时这里不拦：逐台准备时 `sudoMode` 还会再读一次，读不出来报
    /// `sudo_password_unavailable`、读出来没授权报 `sudo_not_enabled`，都不会没确认授权就跑。
    func requireSudoGrant(_ host: ControlHost, _ deps: Dependencies) throws(ControlFailure) {
        switch host {
        case .ssh(let profile):
            guard !deps.settings.sudoGrants.allows(profile.id) else { return }
            throw ControlFailure(
                code: .sudo_not_enabled,
                message: String(localized: "主机「\(profile.name)」没有允许命令行自动 sudo。请让用户在 uTerm 里编辑这台主机，打开「命令行自动 sudo」；或者改用 `utermctl terminal open -H \(profile.name) -- sudo …`，让用户在终端里自己输密码。")
            )
        case .provider(let target):
            // Provider 声明了 `sudo` feature：控制面本身已按权限放行并托管提权，无需在 uTerm 里再开开关。
            if target.has(.sudo) { return }
            guard let settings = try? providerSudoSettings(target, deps), !settings.allows(target.id) else { return }
            throw Self.providerSudoNotEnabled(target)
        }
    }

    private static func providerSudoNotEnabled(_ target: ControlProviderHost) -> ControlFailure {
        ControlFailure(
            code: .sudo_not_enabled,
            message: String(localized: "「\(target.name)」（Provider「\(target.account.name)」）没有允许命令行自动 sudo。请让用户在 uTerm 的 Provider 页里右键这个目标，选「命令行自动 sudo…」打开；或者改用 `utermctl terminal open -H \(target.name) -- sudo …`，让用户在终端里自己输密码。")
        )
    }

    /// 账户的「命令行自动 sudo」。没有目录（测试没给）时当作什么都没打开。
    private func providerSudoSettings(_ target: ControlProviderHost, _ deps: Dependencies) throws -> ProviderSudoSettings {
        guard let directory = deps.providers?.directory else { return ProviderSudoSettings() }
        return try directory.sudoSettings(for: target.account.id)
    }

    /// 拿什么回答 sudo 的提示。SSH 主机：单独存的 sudo 密码优先，没有时密码登录的主机用登录密码。Provider 目标：
    /// 目标自己的 sudo 密码优先，没有时用账户的默认 sudo 密码。都没有就只试免密 sudo。
    func sudoMode(for host: ControlHost, _ deps: Dependencies) -> Result<ControlSudo.Mode, ControlFailure> {
        switch host {
        case .ssh(let profile):
            return sudoMode(for: profile)
        case .provider(let target):
            if target.has(.sudo) {
                return .success(.providerManaged)
            }
            let settings: ProviderSudoSettings
            do {
                settings = try providerSudoSettings(target, deps)
            } catch {
                return .failure(ControlFailure(
                    code: .sudo_password_unavailable,
                    message: String(localized: "读取主机「\(target.name)」的 sudo 密码失败：\(FriendlyError.describe(error))")
                ))
            }
            guard settings.allows(target.id) else { return .failure(Self.providerSudoNotEnabled(target)) }
            return Self.sudoMode(password: settings.password(for: target.id), host: target.name)
        }
    }

    private func sudoMode(for profile: ServerProfile) -> Result<ControlSudo.Mode, ControlFailure> {
        let keychain: any KeychainReading = HostConnectionSpec.keychainOverride ?? KeychainStore()
        let password: String?
        do {
            let saved = try keychain.load(profileID: profile.id, kind: .sudoPassword)
            if let saved, !saved.isEmpty {
                password = saved
            } else if profile.authMethod == .password {
                password = try keychain.load(profileID: profile.id, kind: .password)
            } else {
                password = nil
            }
        } catch {
            return .failure(ControlFailure(
                code: .sudo_password_unavailable,
                message: String(localized: "读取主机「\(profile.name)」的 sudo 密码失败：\(FriendlyError.describe(error))")
            ))
        }
        return Self.sudoMode(password: password, host: profile.name)
    }

    private static func sudoMode(password: String?, host: String) -> Result<ControlSudo.Mode, ControlFailure> {
        guard let password, !password.isEmpty else { return .success(.passwordless) }
        guard ControlSudo.isUsablePassword(password) else {
            return .failure(ControlFailure(
                code: .sudo_password_unavailable,
                message: String(localized: "主机「\(host)」保存的 sudo 密码里有换行，sudo 只读一行，没法自动输入。")
            ))
        }
        return .success(.password(password))
    }

    private func quickCommands(_ deps: Dependencies) -> [QuickCommand] {
        let all = (try? deps.modelContainer.mainContext.fetch(FetchDescriptor<QuickCommand>())) ?? []
        return all.sorted {
            $0.sortOrder != $1.sortOrder ? $0.sortOrder < $1.sortOrder : $0.name < $1.name
        }
    }

    private static func endpoint(_ host: ControlHost) -> String {
        switch host {
        case .ssh(let profile):
            return "\(profile.username)@\(profile.host):\(profile.port)"
        case .provider(let target):
            // 执行日志里的「连到哪」：Provider 的地址，不出现目标的内部编号。
            return target.account.host
        }
    }

    // MARK: - 执行

    /// 一次执行的输出裁剪与超时。都按请求给定，各自封顶。
    nonisolated struct RunLimits: Sendable {
        /// 静默超时：连续这么多秒没有输出就判定卡住。
        let timeoutSeconds: Int
        /// 总时长上限（兜底）。
        let maxDurationSeconds: Int
        let maxLines: Int
        let maxBytes: Int

        var supervised: SupervisedExec.Limits {
            SupervisedExec.Limits(
                idle: .seconds(timeoutSeconds),
                maxDuration: .seconds(maxDurationSeconds),
                maxLines: maxLines,
                maxBytes: maxBytes
            )
        }
    }

    nonisolated struct RunOutcome: Sendable {
        let result: ControlRunResult
        /// 建连失败的分类（主机密钥两态要把指纹回给 CLI）。
        let connectError: ControlConnectError?
    }

    nonisolated static func limits(_ request: ControlRequest) -> RunLimits {
        let timeout = request.timeoutSeconds ?? ControlProtocol.defaultRunTimeoutSeconds
        let duration = request.maxDurationSeconds ?? ControlProtocol.defaultRunMaxDurationSeconds
        let lines = request.maxLines ?? ControlProtocol.defaultMaxLines
        let bytes = request.maxBytes ?? ControlProtocol.defaultMaxBytes
        return RunLimits(
            timeoutSeconds: min(max(1, timeout), ControlProtocol.maxRunTimeoutSeconds),
            maxDurationSeconds: min(max(1, duration), ControlProtocol.maxRunMaxDurationSeconds),
            maxLines: min(max(1, lines), 100_000),
            maxBytes: min(max(1, bytes), ControlProtocol.maxOutputBytes)
        )
    }

    /// 单台执行：取（必要时建）执行器 → `SupervisedExec` 看门 → 归类。
    /// **不抛错**：连接层失败也写进 `ControlRunResult.errorCode`，让 `run-many`
    /// 单台失败不影响其它台。
    nonisolated static func execute(
        target: RunTarget,
        command: String,
        limits: RunLimits,
        pool: any ControlConnectionPooling
    ) async -> RunOutcome {
        let start = Date()
        let executor: SSHCommandExecutor
        do {
            executor = try await pool.executor(
                for: target.spec,
                maxLines: limits.maxLines,
                maxBytes: limits.maxBytes
            )
        } catch {
            let connectError = (error as? ControlConnectError)
                ?? .connectFailed(FriendlyError.describe(error))
            return RunOutcome(
                result: failedResult(target, since: start, connectError, name: target.name),
                connectError: connectError
            )
        }

        let providerSudo = target.sudo == .providerManaged
        let plan: ControlSudo.Plan? = switch target.sudo {
        case .none, .providerManaged: nil
        case .some(let mode): ControlSudo.plan(command, mode: mode)
        }
        let watch = plan.map(ControlSudo.PromptWatch.init(plan:))
        var abortWhen: (@Sendable (Data) -> Bool)?
        if let watch { abortWhen = { data in watch.observe(data) } }
        var redact: (@Sendable (String) -> String)?
        if let plan { redact = { text in ControlSudo.scrub(text, plan: plan) } }
        let outcome = await SupervisedExec.run(
            plan?.command ?? command,
            on: executor,
            limits: limits.supervised,
            stdin: plan?.stdin,
            sudo: providerSudo,
            abortWhen: abortWhen,
            redact: redact
        )
        let elapsed = Int(Date().timeIntervalSince(start) * 1000)
        let sudoFlag: Bool? = target.sudo == nil ? nil : true

        switch outcome {
        case .completed(let result):
            var run = ControlRunResult(
                host: target.name,
                hostID: target.spec.id.uuidString,
                output: result.output,
                exitCode: result.exitCode,
                truncated: result.truncated,
                durationMs: elapsed,
                sudo: sudoFlag
            )
            if let plan {
                classifySudo(&run, plan: plan, watch: watch, provider: target.isProvider)
            }
            return RunOutcome(result: run, connectError: nil)
        case .stalled(let stalled) where stalled.reason == .aborted:
            // 只有 sudo 的看门狗会要求中止：命令开始之前 sudo 第二次要密码，说明送过去的那个被拒了。
            return RunOutcome(
                result: ControlRunResult(
                    host: target.name,
                    hostID: target.spec.id.uuidString,
                    output: stalled.partial.output,
                    truncated: stalled.partial.truncated,
                    durationMs: elapsed,
                    killed: stalled.kill == .signalled,
                    errorCode: ControlErrorCode.sudo_password_rejected.rawValue,
                    errorMessage: sudoRejectedMessage(target.name, provider: target.isProvider),
                    sudo: sudoFlag
                ),
                connectError: nil
            )
        case .stalled(let stalled):
            return RunOutcome(
                result: ControlRunResult(
                    host: target.name,
                    hostID: target.spec.id.uuidString,
                    // 判定前收到的输出照样带回：卡在哪一步，往往就写在最后几行里。
                    output: stalled.partial.output,
                    truncated: stalled.partial.truncated,
                    durationMs: elapsed,
                    timedOut: true,
                    timeoutReason: stalled.reason.rawValue,
                    killed: stalled.kill == .signalled,
                    errorCode: ControlErrorCode.command_timeout.rawValue,
                    errorMessage: timeoutMessage(stalled, limits: limits),
                    sudo: sudoFlag
                ),
                connectError: nil
            )
        case .failed(let failure):
            // 建连早在 `pool.executor(for:)` 就做完了（那里失败走上面的 catch），
            // 所以这里已经是**执行阶段**。把它一律映射成 `connect_failed` 是谎报：
            // 真机上 `run -c 'exit 3'` 就落在这里（顶层 `exit` 退掉整个 shell、
            // 哨兵没打印、`exec` 对非零退出抛错），CLI 得到的却是「连接失败：
            // 操作未能完成，请稍后重试」，3 ms 就返回，完全指错方向。
            //
            // 只有真是 `ControlConnectError`（比如复用连接时才暴露的主机密钥变更）
            // 才走连接失败那条路；其余一律 `operation_failed` + **原话**。
            if let connectError = failure.underlying as? ControlConnectError {
                return RunOutcome(
                    result: failedResult(target, since: start, connectError, name: target.name),
                    connectError: connectError
                )
            }
            // 复用的连接断了、在执行时重连，这次重连被拒（没同意用旧算法、认证失败……）：和建连失败一样归类，
            // 别报成可重试的 `operation_failed`。
            if SSHTransportFailure.isPermanentConnectFailure(failure.underlying) {
                let connectError = ControlConnectionPool.mapConnectError(failure.underlying, sink: HostKeyChallengeSink())
                return RunOutcome(
                    result: failedResult(target, since: start, connectError, name: target.name),
                    connectError: connectError
                )
            }
            return RunOutcome(
                result: ControlRunResult(
                    host: target.name,
                    hostID: target.spec.id.uuidString,
                    output: "",
                    durationMs: elapsed,
                    errorCode: ControlErrorCode.operation_failed.rawValue,
                    errorMessage: String(localized: "在「\(target.name)」上执行失败：\(failure.rawText)"),
                    sudo: sudoFlag
                ),
                connectError: nil
            )
        }
    }

    /// sudo 跑完之后再看一眼：是 sudo 自己没让进（密码被拒 / 要密码却没有），还是命令跑了、退出码是它自己的。
    private nonisolated static func classifySudo(
        _ run: inout ControlRunResult,
        plan: ControlSudo.Plan,
        watch: ControlSudo.PromptWatch?,
        provider: Bool
    ) {
        let started = watch?.commandStarted ?? false
        switch plan.mode {
        case .password:
            guard ControlSudo.passwordRejected(
                promptsSeen: watch?.promptsSeen ?? 0, commandStarted: started,
                output: run.output, exitCode: run.exitCode)
            else { return }
            run.errorCode = ControlErrorCode.sudo_password_rejected.rawValue
            run.errorMessage = sudoRejectedMessage(run.host, provider: provider)
        case .passwordless, .providerManaged:
            guard ControlSudo.requiresPassword(commandStarted: started, output: run.output, exitCode: run.exitCode)
            else { return }
            run.errorCode = ControlErrorCode.sudo_password_unavailable.rawValue
            run.errorMessage = sudoNoPasswordMessage(run.host, provider: provider)
        }
    }

    /// 去哪儿改密码：SSH 主机在主机编辑表单里，Provider 目标在 Provider 页里（目标的，或账户的默认）。
    private nonisolated static func sudoRejectedMessage(_ host: String, provider: Bool) -> String {
        provider
            ? String(localized: "「\(host)」拒绝了 uTerm 保存的 sudo 密码，命令没有执行。请让用户在 uTerm 的 Provider 页里右键这个目标，在「命令行自动 sudo…」里核对 sudo 密码（没填时用的是这个 Provider 的默认 sudo 密码）。")
            : String(localized: "主机「\(host)」拒绝了 uTerm 保存的 sudo 密码，命令没有执行。请让用户在 uTerm 里编辑这台主机，核对「sudo 密码」（没填时用的是登录密码）。")
    }

    private nonisolated static func sudoNoPasswordMessage(_ host: String, provider: Bool) -> String {
        provider
            ? String(localized: "「\(host)」的 sudo 需要密码，但 uTerm 里没有可用的。请让用户在 uTerm 的 Provider 页里右键这个目标，在「命令行自动 sudo…」里填写 sudo 密码，或者给这个 Provider 设一个默认 sudo 密码。")
            : String(localized: "主机「\(host)」的 sudo 需要密码，但 uTerm 里没有可用的。请让用户在 uTerm 里编辑这台主机，填写「sudo 密码」。")
    }

    nonisolated static func timeoutMessage(_ stalled: SupervisedExec.Stalled, limits: RunLimits) -> String {
        stalled.message(limits: limits.supervised)
    }

    /// 有界并发跑一批（滑动窗口，上限 `ControlProtocol.maxParallelHosts`），
    /// 结果**按请求顺序**返回。单台失败只写该条的 errorCode。
    nonisolated static func runAll(
        _ prepared: [PreparedTarget],
        command: String,
        limits: RunLimits,
        pool: any ControlConnectionPooling
    ) async -> [ControlRunResult] {
        var results = [ControlRunResult?](repeating: nil, count: prepared.count)
        let cap = max(1, min(ControlProtocol.maxParallelHosts, prepared.count))
        var pending = Array(prepared.enumerated()).makeIterator()

        await withTaskGroup(of: (Int, ControlRunResult).self) { group in
            var inWindow = 0
            while inWindow < cap, let (index, item) = pending.next() {
                group.addTask { (index, await one(item, command: command, limits: limits, pool: pool)) }
                inWindow += 1
            }
            for await (index, result) in group {
                results[index] = result
                if let (nextIndex, item) = pending.next() {
                    group.addTask {
                        (nextIndex, await one(item, command: command, limits: limits, pool: pool))
                    }
                }
            }
        }
        return results.enumerated().map { index, result in
            result ?? ControlRunResult(
                host: prepared[index].hostName,
                hostID: prepared[index].hostID.uuidString,
                output: "",
                errorCode: ControlErrorCode.operation_failed.rawValue,
                errorMessage: String(localized: "没有拿到执行结果")
            )
        }
    }

    private nonisolated static func one(
        _ item: PreparedTarget,
        command: String,
        limits: RunLimits,
        pool: any ControlConnectionPooling
    ) async -> ControlRunResult {
        guard let target = item.target else {
            let failure = item.failure ?? (.operation_failed, String(localized: "无法准备该主机"))
            return ControlRunResult(
                host: item.hostName,
                hostID: item.hostID.uuidString,
                output: "",
                errorCode: failure.code.rawValue,
                errorMessage: failure.message
            )
        }
        return await execute(target: target, command: command, limits: limits, pool: pool).result
    }

    private nonisolated static func failedResult(
        _ target: RunTarget,
        since start: Date,
        _ error: ControlConnectError,
        name: String
    ) -> ControlRunResult {
        ControlRunResult(
            host: name,
            hostID: target.spec.id.uuidString,
            output: "",
            durationMs: Int(Date().timeIntervalSince(start) * 1000),
            errorCode: error.code.rawValue,
            errorMessage: error.message(host: name),
            // 主机密钥两态逐条带上指纹：`run-many` 的顶层只报得了一台，
            // 多台首连时模型要靠这一列才知道每台该 trust 什么。
            hostKey: error.fingerprint.map { fingerprint in
                ControlHostKeyInfo(
                    host: name,
                    algorithm: error.algorithm,
                    fingerprint: fingerprint,
                    status: error.code == .host_key_changed ? "changed" : "unknown"
                )
            }
        )
    }

    // MARK: - 请求解析

    /// 命令整串。优先 `command`（客户端已 shlex.join 好），否则把 `args` 安全拼接。
    nonisolated static func commandText(_ request: ControlRequest) throws(ControlFailure) -> String {
        if let command = trimmed(request.command) { return command }
        if let args = request.args, !args.isEmpty {
            return shellJoin(args)
        }
        throw ControlFailure(
            code: .invalid_request,
            message: String(localized: "缺少命令：用 `-- <命令…>` 或 `-c \"<命令>\"` 指定")
        )
    }

    /// 单主机 / 多主机字段的统一取法：`hosts` 优先，退回 `host`。
    static func hostNeedles(_ request: ControlRequest) -> [String] {
        let many = (request.hosts ?? []).compactMap { trimmed($0) }
        if !many.isEmpty { return many }
        if let single = trimmed(request.host) { return [single] }
        return []
    }

    /// `shlex.join` 的 Swift 版：安全字符原样，其余整段单引号包起来
    /// （单引号自身用 `'\''` 转义）。避免「引号地狱」，也不给注入留缝。
    nonisolated static func shellJoin(_ args: [String]) -> String {
        args.map { argument -> String in
            let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789@%+=:,./-_")
            if !argument.isEmpty, argument.unicodeScalars.allSatisfy({ safe.contains($0) }) {
                return argument
            }
            return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        .joined(separator: " ")
    }
}
