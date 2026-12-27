import Foundation
import Observation

/// 这台 Mac 上常驻的 `agentd` 作为一个后台程序：在不在跑、停下它。设置页和退出时用；会话的事在 `AgentdHost`。
@MainActor
@Observable
final class AgentdDaemon {
    nonisolated struct Status: Equatable, Sendable {
        var pid: Int32
        /// 作为后台项目单独起的：强制退出 uTerm 也不影响它。旧版起的、没能登记（用户关掉了）的不是。
        var isDetached: Bool
        var startedAt: Date
    }

    /// 和外面打交道的几样；测试换成假的。
    struct Environment {
        var isAvailable: @MainActor () -> Bool
        var status: @MainActor () async throws -> (running: Status?, isInstalled: Bool)
        var stop: @MainActor (_ uninstalls: Bool) async throws -> Void
        var stopBeforeQuit: @MainActor () -> Void

        static var live: Environment {
            let client = LocalShellService.shared.client
            return Environment(isAvailable: CodeTabChatHost.live.isAvailable, status: { try await client.agentdStatus() },
                               stop: { try await client.stopAgentd(uninstalls: $0) }, stopBeforeQuit: { client.stopAgentdBeforeQuit() })
        }
    }

    static let shared = AgentdDaemon(host: CodeTabChatHost.live.host, environment: .live)

    private(set) var status: Status?
    /// 「登录项与扩展」里有它。
    private(set) var isInstalled = false
    private(set) var isStopping = false
    private(set) var failure: String?
    @ObservationIgnored let host: AgentdHost
    @ObservationIgnored private let environment: Environment

    init(host: AgentdHost, environment: Environment) {
        self.host = host
        self.environment = environment
    }

    func refresh() async {
        guard environment.isAvailable() else { return }
        let current = try? await environment.status()
        if status != current?.running { status = current?.running }
        if isInstalled != current?.isInstalled ?? false { isInstalled = current?.isInstalled ?? false }
    }

    /// App 启动时：上次留下的还在跑就接上，它做完了、等着批准才有人知道，退出时也数得出来。没在跑不去起。
    func resumeIfRunning() async {
        await refresh()
        guard let status else { return }
        if !status.isDetached { AppLogger.notice("agentd：正在用的这一份没有独立于 uTerm，强制退出会连它一起结束", category: "agentd") }
        await host.start()
    }

    /// 用户点了停止。会话的记录都在，下次说话时接着。`uninstalls`：再从「登录项与扩展」里去掉。
    func stop(uninstalls: Bool = false) async {
        guard !isStopping else { return }
        isStopping = true
        failure = nil
        host.daemonWillStop()
        do { try await environment.stop(uninstalls) } catch { failure = error.localizedDescription }
        isStopping = false
        await refresh()
    }

    /// 用户选了「全部结束并退出」。
    func stopBeforeQuit() {
        guard environment.isAvailable(), host.isConnected else { return }
        host.daemonWillStop()
        environment.stopBeforeQuit()
    }
}
