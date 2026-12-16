import AppKit
import Foundation

/// 一个添加过的 Provider，给命令行看的样子。
nonisolated public struct ControlProviderSnapshot: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var address: String
    public var authorized: Bool
    /// 批准这台设备的那个账户。
    public var account: String?
    /// 最近一次取到的目标数。
    public var targets: Int
    /// 现在能打开的目标数。
    public var ready: Int
    /// 最近一次取目录时的问题。
    public var problem: String?
}

/// 一次添加走到哪一步。
nonisolated public struct ControlProviderEnrollment: Codable, Sendable, Equatable {
    /// `awaiting_approval`（等用户在浏览器里批准）或 `added`。
    public var state: String
    public var address: String
    /// 批准页上要核对的代码。
    public var userCode: String?
    public var approvalURL: String?

    static let awaitingApproval = "awaiting_approval"
    static let added = "added"
}

/// 命令行用到的 Provider 那一面：名单、添加的那几步，和把界面带到用户面前的办法。
@MainActor
final class ControlProviders {
    let directory: ProviderDirectory
    let enrollment: ProviderEnrollment
    /// 把「Provider」页带到前台；那里显示确认与核对码。
    let reveal: @MainActor () -> Void
    let openBrowser: @MainActor (URL) -> Void
    /// 等用户在 uTerm 里点「添加」的时限。
    let confirmTimeout: Duration
    static let pollInterval: Duration = .milliseconds(150)

    init(directory: ProviderDirectory, enrollment: ProviderEnrollment,
         confirmTimeout: Duration = .seconds(90),
         reveal: @escaping @MainActor () -> Void = {
             UTermLifecycleDelegate.showGUI()
             UTermLifecycleDelegate.openWelcome?()
         },
         openBrowser: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.directory = directory
        self.enrollment = enrollment
        self.confirmTimeout = confirmTimeout
        self.reveal = reveal
        self.openBrowser = openBrowser
    }
}

/// Provider 组：`provider-list` / `provider-add` / `provider-wait` / `provider-remove`。
///
/// 硬约束：**添加要人点头**。运行 Provider 的人看得到画面与输入，命令行只能把确认带到用户面前，
/// 不能替他确认；令牌与设备密钥也从不出现在应答里。
extension ControlHandler {

    func handleProvider(_ request: ControlRequest, _ deps: Dependencies) async throws -> ControlResponse {
        guard let providers = deps.providers else {
            throw ControlFailure(code: .app_not_ready, message: String(localized: "uTerm 尚未完成启动"))
        }
        switch request.action {
        case .providerList:
            return listProviders(request, providers)
        case .providerAdd:
            return try await addProvider(request, providers)
        case .providerWait:
            return try await waitProvider(request, providers)
        case .providerRemove:
            return try await removeProvider(request, providers)
        default:
            throw ControlFailure(code: .invalid_request,
                                 message: String(localized: "动作 \(request.action.rawValue) 不属于 Provider 组"))
        }
    }

    private func listProviders(_ request: ControlRequest, _ providers: ControlProviders) -> ControlResponse {
        let accounts = providers.directory.accounts
        var response = ControlResponse.success(
            id: request.id,
            message: accounts.isEmpty ? String(localized: "还没有添加 Provider") : String(localized: "\(accounts.count) 个 Provider"))
        response.providers = accounts.map { snapshot($0, providers) }
        return response
    }

    // MARK: - provider-add / provider-wait

    private func addProvider(_ request: ControlRequest, _ providers: ControlProviders) async throws -> ControlResponse {
        let text = (request.provider ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let linked = URL(string: text).flatMap(ProviderEndpoint.fromLink)
        guard let endpoint = linked ?? ProviderEndpoint(text, allowsLoopbackHTTP: ProviderLocalState.isIsolated) else {
            throw ControlFailure(code: .invalid_request, message: String(localized: "地址要以 https:// 开头。"))
        }
        let enrollment = providers.enrollment
        if enrollment.isBusy {
            guard enrollment.endpoint == endpoint else {
                throw ControlFailure(code: .provider_busy,
                                     message: String(localized: "uTerm 里正在添加另一个 Provider，先完成或取消它。"))
            }
        } else {
            if let account = providers.directory.account(for: endpoint), account.isAuthorized {
                // 授权可能已经在 Provider 那边撤销了：取一次目录才知道，撤销了就接着走重新授权。
                await withHeartbeat { await providers.directory.refresh(force: true) }
                if let current = providers.directory.account(for: endpoint), current.isAuthorized {
                    return added(request, current, providers,
                                 message: String(localized: "「\(current.name)」已经添加过，授权仍然有效。"))
                }
            }
            guard !enrollment.isBusy else {
                throw ControlFailure(code: .provider_busy,
                                     message: String(localized: "uTerm 里正在添加另一个 Provider，先完成或取消它。"))
            }
            AppLogger.notice("命令行：请求添加 Provider \(endpoint.host)，等用户确认", category: "control")
            enrollment.ask(endpoint: endpoint, openBrowser: providers.openBrowser)
        }
        providers.reveal()

        if case .confirming = enrollment.step {
            ControlRequestContext.current?.postNotice(ControlNotice.awaitingProviderConfirm)
            let answered = await poll(every: ControlProviders.pollInterval, for: providers.confirmTimeout) {
                if case .confirming = enrollment.step { return false }
                return true
            }
            guard answered else {
                if enrollment.endpoint == endpoint, case .confirming = enrollment.step { enrollment.cancel() }
                throw ControlFailure(code: .authorization_timeout,
                                     message: String(localized: "没有人在 uTerm 里确认添加「\(endpoint.host)」。请用户回到这台 Mac 前，再试一次"))
            }
        }
        // 取 `meta`、申请设备码各有自己的网络超时，这里只兜底。
        _ = await poll(every: ControlProviders.pollInterval, for: .seconds(90)) { enrollment.step != .contacting }
        return try progress(request, endpoint, providers)
    }

    private func waitProvider(_ request: ControlRequest, _ providers: ControlProviders) async throws -> ControlResponse {
        let enrollment = providers.enrollment
        guard let endpoint = enrollment.endpoint else {
            throw ControlFailure(code: .provider_not_found, message: String(localized: "没有正在添加的 Provider"))
        }
        let seconds = min(max(request.waitSeconds ?? 60, 0), 600)
        _ = await poll(every: ControlProviders.pollInterval, for: .seconds(seconds)) {
            enrollment.outcome != nil || enrollment.endpoint != endpoint
        }
        guard enrollment.endpoint == endpoint else {
            throw ControlFailure(code: .provider_busy, message: String(localized: "uTerm 里已经改为添加另一个 Provider。"))
        }
        return try progress(request, endpoint, providers)
    }

    private func progress(_ request: ControlRequest, _ endpoint: ProviderEndpoint,
                          _ providers: ControlProviders) throws -> ControlResponse {
        let enrollment = providers.enrollment
        switch enrollment.outcome {
        case .added(let id):
            guard let account = providers.directory.accounts.first(where: { $0.id == id }) else { break }
            return added(request, account, providers, message: String(localized: "已添加「\(account.name)」。"))
        case .failed(let message):
            throw ControlFailure(code: .provider_failed, message: message)
        case .canceled:
            throw ControlFailure(code: .authorization_denied,
                                 message: String(localized: "用户在 uTerm 里取消了添加「\(endpoint.host)」。不要自动重试，先问用户"))
        case nil:
            break
        }
        guard case .awaitingApproval(let userCode, let url, _, let name) = enrollment.step else {
            throw ControlFailure(code: .provider_failed, message: String(localized: "Provider 没有回应，请稍后再试。"))
        }
        var response = ControlResponse.success(
            id: request.id,
            message: String(localized: "在浏览器中登录「\(name)」，核对代码 \(userCode) 一致后批准。"))
        response.enrollment = ControlProviderEnrollment(state: ControlProviderEnrollment.awaitingApproval,
                                                        address: endpoint.text, userCode: userCode,
                                                        approvalURL: url?.absoluteString)
        return response
    }

    private func added(_ request: ControlRequest, _ account: ProviderAccount, _ providers: ControlProviders,
                       message: String) -> ControlResponse {
        var response = ControlResponse.success(id: request.id, message: message)
        response.providers = [snapshot(account, providers)]
        response.enrollment = ControlProviderEnrollment(state: ControlProviderEnrollment.added, address: account.baseURL)
        return response
    }

    // MARK: - provider-remove

    private func removeProvider(_ request: ControlRequest, _ providers: ControlProviders) async throws -> ControlResponse {
        let needle = (request.provider ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            throw ControlFailure(code: .invalid_request, message: String(localized: "provider-remove 需要 Provider 的地址、名字或 id"))
        }
        let endpoint = ProviderEndpoint(needle, allowsLoopbackHTTP: ProviderLocalState.isIsolated)
        let matches = providers.directory.accounts.filter {
            $0.id.uuidString.caseInsensitiveCompare(needle) == .orderedSame
                || (endpoint != nil && $0.endpoint == endpoint)
                || $0.name.caseInsensitiveCompare(needle) == .orderedSame
        }
        guard let account = matches.first else {
            throw ControlFailure(code: .provider_not_found, message: String(localized: "没有添加过「\(needle)」"))
        }
        guard matches.count == 1 else {
            throw ControlFailure(code: .provider_ambiguous,
                                 message: String(localized: "有 \(matches.count) 个 Provider 叫「\(needle)」，改用地址或 id 指定"))
        }
        var removed = snapshot(account, providers)
        await withHeartbeat { await providers.directory.remove(account) }
        removed.authorized = false
        var response = ControlResponse.success(id: request.id, message: String(localized: "已移除「\(account.name)」，这台设备的授权已撤销。"))
        response.providers = [removed]
        return response
    }

    // MARK: -

    private func snapshot(_ account: ProviderAccount, _ providers: ControlProviders) -> ControlProviderSnapshot {
        let rows = providers.directory.sections.first { $0.id == account.id }?.rows ?? []
        return ControlProviderSnapshot(id: account.id.uuidString, name: account.name, address: account.baseURL,
                                       authorized: account.isAuthorized, account: account.accountName,
                                       targets: rows.count, ready: rows.filter(\.canOpen).count,
                                       problem: providers.directory.problems[account.id])
    }

    /// 等条件成立，期间给命令行接口打点（它按静默判超时）。到时限仍不成立返回 false。
    private func poll(every interval: Duration, for limit: Duration, until done: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !done() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            IOActivity.touch()
            try? await Task.sleep(for: interval)
        }
        return true
    }

    private func withHeartbeat(_ work: @MainActor () async -> Void) async {
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                IOActivity.touch()
            }
        }
        defer { ticker.cancel() }
        await work()
    }
}
