import CryptoKit
import Foundation
import IOSurface
import Observation
import os

/// 本机 shell 的入口：到辅助程序的 XPC 客户端，以及设置页用的健康检查。
///
/// 主程序是沙盒 app，shell 由不带沙盒的内嵌 XPC 服务 `uTermShellAgent.xpc` 拉起（见 `LocalShellAgent`）。
/// 内嵌 XPC 服务由系统在第一次连接时拉起，不需要注册后台项目，也不需要用户授权。
@MainActor
@Observable
final class LocalShellService {
    enum HelperState: Equatable {
        case unknown
        case checking
        /// 能连上，带辅助程序版本号。
        case ok(String)
        case failed(String)
    }

    static let shared = LocalShellService()

    private(set) var helperState: HelperState = .unknown
    @ObservationIgnored let client = LocalShellAgentClient()

    private init() {}

    /// 连一下辅助程序（会把它拉起来），设置页据此显示「正常」或失败原因。
    func checkHelper() async {
        helperState = .checking
        do {
            helperState = .ok(try await client.ping())
        } catch {
            helperState = .failed(error.localizedDescription)
        }
    }
}

nonisolated enum LocalShellError: LocalizedError {
    case agentUnavailable(String)
    case openFailed(String)
    /// 说明已经是整句。
    case stopFailed(String)

    var errorDescription: String? {
        switch self {
        case .agentUnavailable(let reason): return String(localized: "无法连接终端辅助程序：\(reason)")
        case .stopFailed(let reason): return reason
        case .openFailed(let reason): return String(localized: "终端未能启动：\(reason)")
        }
    }
}

/// 到辅助程序的 XPC 连接。任意线程可调；连接断了下次调用时重建（系统会按需把辅助程序拉起来）。
/// `LocalRDMABridgeClient` 的 XPC 桥接方法由 `LocalShellAgentXPCClient` 统一提供。
nonisolated final class LocalShellAgentClient: LocalShellAgentXPCClient, @unchecked Sendable {
    let agentConnection = LocalShellAgentXPCConnection()

    func invalidate() {
        agentConnection.invalidate()
    }

    private func callAgent<T: Sendable>(
        _ invoke: (any LocalShellAgentProtocol, LocalShellAgentXPCOnce<T>) -> Void
    ) async throws -> T {
        try await agentConnection.call(
            unavailable: { LocalShellError.agentUnavailable($0) },
            fallbackReason: String(localized: "无法建立连接"),
            invoke
        )
    }

    /// 探活，回辅助进程版本号。
    func ping() async throws -> String {
        try await callAgent { agent, once in
            agent.ping { once.resume(returning: $0) }
        }
    }

    /// 连上会话 `id`；还没有就在 `directory`（nil = 主目录）新起一个 shell。
    func openSession(namespace: String, id: UUID, directory: String? = nil, columns: Int, rows: Int,
                     ownsResponsibility: Bool = false, usesKeeper: Bool? = nil) async throws -> FileHandle {
        let usesKeeper = usesKeeper ?? TerminalKeeperPreference.applies(to: namespace)
        return try await callAgent { agent, once in
            agent.openSession(namespace: namespace, id: id.uuidString, directory: directory, columns: columns, rows: rows,
                              ownsResponsibility: ownsResponsibility, usesKeeper: usesKeeper) { handle, error in
                once.finish(handle, error: error)
            }
        }
    }

    /// 连上 SSH 会话 `id`；还没有就新起一个 `uterm-ssh`，这时 `control` 非 nil，连接参数要从它交过去。
    func openSSHSession(namespace: String, id: UUID, columns: Int, rows: Int, usesKeeper: Bool? = nil) async throws -> (holder: FileHandle, control: FileHandle?) {
        let usesKeeper = usesKeeper ?? TerminalKeeperPreference.applies(to: namespace)
        let box: LocalShellHandlePair = try await callAgent { agent, once in
            agent.openSSHSession(namespace: namespace, id: id.uuidString, columns: columns, rows: rows, usesKeeper: usesKeeper) { holder, control, error in
                if let holder {
                    once.resume(returning: LocalShellHandlePair(holder: holder, control: control))
                } else {
                    once.resume(throwing: LocalShellError.openFailed(error ?? String(localized: "未知原因")))
                }
            }
        }
        return (box.holder, box.control)
    }

    /// 连上常驻的 `agentd`（Code 用它跑编码工具），没在跑就拉起来。关掉返回的 socket 不影响它手上的活。
    func openAgentd() async throws -> FileHandle {
        try await callAgent { agent, once in
            agent.openAgentd { handle, error in once.finish(handle, error: error) }
        }
    }

    /// 常驻的 `agentd` 在不在跑；不会拉起它。
    func agentdStatus() async throws -> (running: AgentdDaemon.Status?, isInstalled: Bool) {
        try await callAgent { agent, once in
            agent.agentdStatus { pid, isDetached, startedAt, isInstalled in
                let running = pid == 0 ? nil : AgentdDaemon.Status(pid: pid, isDetached: isDetached, startedAt: Date(timeIntervalSince1970: startedAt))
                once.resume(returning: (running, isInstalled))
            }
        }
    }

    /// 停下 `agentd`，连同它跑的编码工具和后台命令。`uninstalls`：再从「登录项与扩展」里去掉。
    func stopAgentd(uninstalls: Bool) async throws {
        let problem: String? = try await callAgent { agent, once in agent.stopAgentd(uninstalls: uninstalls) { once.resume(returning: $0) } }
        if let problem { throw LocalShellError.stopFailed(problem) }
    }

    /// App 马上退出，等不了 `await`：停完，或者到时间了才返回。
    func stopAgentdBeforeQuit(timeout: TimeInterval = 10) {
        let done = DispatchSemaphore(value: 0)
        guard let agent = agentConnection.proxy(onError: { _ in done.signal() }) else { return }
        agent.stopAgentd(uninstalls: false) { _ in done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// 接上内嵌的 Tolo，没在跑就拉起来。
    func openTolo() async throws -> ToloLogin.Server {
        let data: Data = try await callAgent { agent, once in
            agent.openTolo { data, problem in
                if let data { once.resume(returning: data) } else { once.resume(throwing: ToloFailure(what: problem ?? String(localized: "未知原因"))) }
            }
        }
        guard let server = ToloLogin.Server(try JSONDecoder().decode(ToloReport.self, from: data)) else { throw ToloFailure(what: String(localized: "未知原因")) }
        return server
    }

    /// 一台 SSH 主机的通道接到内嵌 Tolo 的这一头。
    func openToloRuntime() async throws -> FileHandle {
        try await callAgent { agent, once in agent.openToloRuntime { handle, error in once.finish(handle, error: error) } }
    }

    /// 内嵌的 Tolo 现在怎么样；不会拉起它。
    func toloStatus() async throws -> ToloReport {
        let data: Data? = try await callAgent { agent, once in agent.toloStatus { once.resume(returning: $0) } }
        return try data.map { try JSONDecoder().decode(ToloReport.self, from: $0) } ?? ToloReport()
    }

    /// 停下它，连同它跑的编码工具。`uninstalls`：再从「登录项与扩展」里去掉。
    func stopTolo(uninstalls: Bool) async throws {
        let problem: String? = try await callAgent { agent, once in agent.stopTolo(uninstalls: uninstalls, byUser: true) { once.resume(returning: $0) } }
        if let problem { throw LocalShellError.stopFailed(problem) }
    }

    /// 请系统重新认一遍这份 App。
    func registerApp() async {
        _ = try? await callAgent { agent, once in agent.registerApp { once.resume(returning: true) } } as Bool
    }

    /// 结束卡住的界面扩展。
    func endToloInterface(_ pid: Int32) async {
        _ = try? await callAgent { agent, once in agent.endToloInterface(pid) { once.resume(returning: true) } } as Bool
    }

    /// 不用它了：手上的事照做，闲下来它自己退出。
    func leaveTolo() { agentConnection.proxy(onError: { _ in })?.leaveTolo() }

    /// App 马上退出，等不了 `await`：停完，或者到时间了才返回。
    func stopToloBeforeQuit(timeout: TimeInterval = 15) {
        let done = DispatchSemaphore(value: 0)
        guard let agent = agentConnection.proxy(onError: { _ in done.signal() }) else { return }
        agent.stopTolo(uninstalls: false, byUser: false) { _ in done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// 只连已有的会话。
    func connectSession(namespace: String, id: UUID) async throws -> FileHandle {
        try await callAgent { agent, once in
            agent.connectSession(namespace: namespace, id: id.uuidString) { handle, error in
                once.finish(handle, error: error)
            }
        }
    }

    /// 把一条远控文件请求交给辅助程序执行（它不在沙盒里），回打包好的应答。格式见 `RemoteFileWire`。
    func fileRequest(_ payload: Data) async throws -> Data {
        try await callAgent { agent, once in
            agent.fileRequest(payload) { once.resume(returning: $0) }
        }
    }

    /// 同上，只放行落在 `scope` 里的请求（见 `RemoteFileService.confine`）。
    func fileRequest(_ payload: Data, scope: RemoteFileScope) async throws -> Data {
        let encoded = try JSONEncoder().encode(scope)
        return try await callAgent { agent, once in
            agent.scopedFileRequest(payload, scope: encoded) { once.resume(returning: $0) }
        }
    }

    /// 用系统打开本机上的一个路径（规则见 `LocalPathOpenPolicy`）。不存在、打不开或辅助程序连不上时回 false。
    func openLocalPath(_ path: String) async -> Bool {
        (try? await callAgent { agent, once in
            agent.openLocalPath(path) { once.resume(returning: $0) }
        }) ?? false
    }

    /// 拉起独立 Dock / ⌘Tab 代理 App（`uTermWindowProxy.app`），返回直连内核 socketpair `FileHandle` 与 PID。
    func spawnWindowProxy(appName: String, macName: String, iconPNG: Data?) async throws -> (handle: FileHandle, pid: Int32) {
        try await agentConnection.call { agent, once in
            agent.spawnWindowProxy(appName: appName, macName: macName, iconPNG: iconPNG) { handle, pid, error in
                if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else if let handle {
                    once.resume(returning: (handle, pid))
                } else {
                    once.resume(throwing: LocalRDMABridgeError.failed("未能获取代理通道"))
                }
            }
        }
    }

    /// 把一块画面表面交给代理进程，等到有结果才返回（在出帧队列上调用，一块表面只投一次，约 0.1 ms）。
    func shareSurfaceWithWindowProxy(pid: Int32, surface: LocalRDMASurfaceBox) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let shared = OSAllocatedUnfairLock(initialState: false)
        guard let agent = agentConnection.proxy(onError: { _ in done.signal() }) else { return false }
        agent.shareSurfaceWithWindowProxy(pid: pid, surface: surface.surface) { ok in
            shared.withLock { $0 = ok }
            done.signal()
        }
        return done.wait(timeout: .now() + 3) == .success && shared.withLock { $0 }
    }

    /// 活着的终端一共几个，其中几个强制退出 uTerm 时会一起结束。
    func terminalsStatus(namespaces: [String]) async throws -> (total: Int, attached: Int) {
        try await callAgent { agent, once in
            agent.terminalsStatus(namespaces: namespaces) { once.resume(returning: (total: $0, attached: $1)) }
        }
    }

    func listSessions(namespace: String) async throws -> [UUID] {
        try await callAgent { agent, once in
            agent.listSessions(namespace: namespace) { ids in
                once.resume(returning: ids.compactMap(UUID.init(uuidString:)))
            }
        }
    }
}

nonisolated private struct LocalShellHandlePair: @unchecked Sendable {
    let holder: FileHandle
    let control: FileHandle?
}

nonisolated private extension LocalShellAgentXPCOnce where T == FileHandle {
    func finish(_ handle: FileHandle?, error: String?) {
        if let handle {
            resume(returning: handle)
        } else {
            resume(throwing: LocalShellError.openFailed(error ?? String(localized: "未知原因")))
        }
    }
}

/// 一组会话的 socket 目录名。正式版一份；Debug 构建按 App 路径各一份：重编同一个工作树能接回，
/// 不同 worktree、调试版和日常用的正式版都互不相通。
/// 新开的终端要不要经终端管家起（docs/terminal-detach-plan.md）：起出来的不受强制退出 uTerm 影响，但会多登记一个后台项目。
/// 还没在正式位置验完，缺省关，界面上也不提；试的人用 `defaults write` 打开。只管新开的，已经在跑的不管谁起的都照常接回。
nonisolated enum TerminalKeeperPreference {
    /// 测试用的命名空间，和辅助程序里的约定一致：临时任务，不进「登录项与扩展」。
    static let testPrefix = "keeper-"

    static func isOn(in defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: DefaultsKey.terminalUsesKeeper) }

    static func applies(to namespace: String, in defaults: UserDefaults = .standard) -> Bool { namespace.hasPrefix(testPrefix) || isOn(in: defaults) }
}

nonisolated enum LocalShellNamespace {
    static var current: String {
        #if DEBUG
        let digest = SHA256.hash(data: Data(Bundle.main.bundlePath.utf8))
        return "debug-" + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        #else
        return "release"
        #endif
    }
}
