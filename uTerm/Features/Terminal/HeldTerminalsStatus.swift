import Foundation
import Observation

/// 留在后台的终端一共几个、全部结束：设置页用。接回、关标签的事在各自的会话里。
@MainActor
@Observable
final class HeldTerminalsStatus {
    struct Environment {
        var status: @MainActor () async throws -> (total: Int, attached: Int)
        /// 结束全部，包括没开着窗口的。
        var endAll: @MainActor () async -> Void
        /// 开着的那些叫什么。
        var names: @MainActor () -> [String]

        static var live: Environment {
            let client = LocalShellService.shared.client, namespaces = [LocalShellNamespace.current, SSHSessionNamespace.current]
            return Environment(status: { try await client.terminalsStatus(namespaces: namespaces) }, endAll: {
                for namespace in namespaces {
                    for id in (try? await client.listSessions(namespace: namespace)) ?? [] { await HolderProbe.terminate(id, client: client, namespace: namespace) }
                }
            }, names: { HeldTerminalSessions.all.filter { $0.connectionState == .connected }.compactMap(\.shellTitle) })
        }
    }

    private(set) var total = 0
    /// 还和 uTerm 同组的：旧版 uTerm 起的，或者没能独立。
    private(set) var attached = 0
    private(set) var isEnding = false
    @ObservationIgnored private let environment: Environment

    init(environment: Environment = .live) { self.environment = environment }

    var names: [String] { environment.names() }

    func refresh() async {
        guard let now = try? await environment.status() else { return }
        if total != now.total { total = now.total }
        if attached != now.attached { attached = now.attached }
    }

    func endAll() async {
        guard !isEnding else { return }
        isEnding = true
        await environment.endAll()
        isEnding = false
        await refresh()
    }
}
