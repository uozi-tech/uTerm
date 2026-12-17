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

    var errorDescription: String? {
        switch self {
        case .agentUnavailable(let reason): return String(localized: "无法连接终端辅助程序：\(reason)")
        case .openFailed(let reason): return String(localized: "终端未能启动：\(reason)")
        }
    }
}

/// 到辅助程序的 XPC 连接。任意线程可调；连接断了下次调用时重建（系统会按需把辅助程序拉起来）。
nonisolated final class LocalShellAgentClient: LocalRDMABridgeClient, @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?

    private func proxy(onError: @escaping @Sendable (Error) -> Void) -> LocalShellAgentProtocol? {
        lock.lock()
        defer { lock.unlock() }
        if connection == nil {
            let made = NSXPCConnection(serviceName: LocalShellAgent.serviceName)
            made.remoteObjectInterface = NSXPCInterface(with: LocalShellAgentProtocol.self)
            let madeID = ObjectIdentifier(made)
            let dropped: @Sendable () -> Void = { [weak self] in self?.dropConnection(madeID) }
            made.invalidationHandler = dropped
            made.interruptionHandler = dropped
            made.resume()
            connection = made
        }
        return connection?.remoteObjectProxyWithErrorHandler(onError) as? LocalShellAgentProtocol
    }

    private func dropConnection(_ dead: ObjectIdentifier) {
        lock.lock()
        if let connection, ObjectIdentifier(connection) == dead { self.connection = nil }
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        let old = connection
        connection = nil
        lock.unlock()
        old?.invalidate()
    }

    /// 探活，回辅助进程版本号。
    func ping() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalShellError.agentUnavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalShellError.agentUnavailable(String(localized: "无法建立连接")))
                return
            }
            agent.ping { once.resume(returning: $0) }
        }
    }

    /// 连上会话 `id`；还没有就在 `directory`（nil = 主目录）新起一个 shell。
    func openSession(namespace: String, id: UUID, directory: String? = nil, columns: Int, rows: Int,
                     ownsResponsibility: Bool = false) async throws -> FileHandle {
        try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalShellError.agentUnavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalShellError.agentUnavailable(String(localized: "无法建立连接")))
                return
            }
            agent.openSession(namespace: namespace, id: id.uuidString, directory: directory, columns: columns, rows: rows,
                              ownsResponsibility: ownsResponsibility) { handle, error in
                once.finish(handle, error: error)
            }
        }
    }

    /// 连上 SSH 会话 `id`；还没有就新起一个 `uterm-ssh`，这时 `control` 非 nil，连接参数要从它交过去。
    func openSSHSession(namespace: String, id: UUID, columns: Int, rows: Int) async throws -> (holder: FileHandle, control: FileHandle?) {
        let box: LocalShellHandlePair = try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalShellError.agentUnavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalShellError.agentUnavailable(String(localized: "无法建立连接")))
                return
            }
            agent.openSSHSession(namespace: namespace, id: id.uuidString, columns: columns, rows: rows) { holder, control, error in
                if let holder {
                    once.resume(returning: LocalShellHandlePair(holder: holder, control: control))
                } else {
                    once.resume(throwing: LocalShellError.openFailed(error ?? String(localized: "未知原因")))
                }
            }
        }
        return (box.holder, box.control)
    }

    /// 只连已有的会话。
    func connectSession(namespace: String, id: UUID) async throws -> FileHandle {
        try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalShellError.agentUnavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalShellError.agentUnavailable(String(localized: "无法建立连接")))
                return
            }
            agent.connectSession(namespace: namespace, id: id.uuidString) { handle, error in
                once.finish(handle, error: error)
            }
        }
    }

    /// 把一条远控文件请求交给辅助程序执行（它不在沙盒里），回打包好的应答。格式见 `RemoteFileWire`。
    func fileRequest(_ payload: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalShellError.agentUnavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalShellError.agentUnavailable(String(localized: "无法建立连接")))
                return
            }
            agent.fileRequest(payload) { once.resume(returning: $0) }
        }
    }

    /// 同上，只放行落在 `scope` 里的请求（见 `RemoteFileService.confine`）。
    func fileRequest(_ payload: Data, scope: RemoteFileScope) async throws -> Data {
        let encoded = try JSONEncoder().encode(scope)
        return try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalShellError.agentUnavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalShellError.agentUnavailable(String(localized: "无法建立连接")))
                return
            }
            agent.scopedFileRequest(payload, scope: encoded) { once.resume(returning: $0) }
        }
    }

    /// 用系统打开本机上的一个路径（规则见 `LocalPathOpenPolicy`）。不存在、打不开或辅助程序连不上时回 false。
    func openLocalPath(_ path: String) async -> Bool {
        (try? await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalShellError.agentUnavailable($0.localizedDescription)) }) else {
                once.resume(returning: false)
                return
            }
            agent.openLocalPath(path) { once.resume(returning: $0) }
        }) ?? false
    }

    /// 查询本机雷电 RDMA 状态与端口信息（由不带沙盒的辅助程序执行）。辅助程序连不上或解码失败时回 nil。
    func rdmaDiagnostics() async -> LocalRDMADiagnostics? {
        guard let data = try? await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<Data, Error>) in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalShellError.agentUnavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalShellError.agentUnavailable(String(localized: "无法建立连接")))
                return
            }
            agent.rdmaDiagnostics { once.resume(returning: $0) }
        }) else { return nil }
        return try? JSONDecoder().decode(LocalRDMADiagnostics.self, from: data)
    }

    func rdmaPrepareSession(id: UUID, preferredDevice: String?, isSender: Bool,
                            stripBytes: Int) async throws -> LocalRDMASessionEndpoint {
        let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalRDMABridgeError.unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalRDMABridgeError.unavailable("无法连接辅助程序"))
                return
            }
            agent.rdmaPrepareSession(id: id.uuidString, preferredDevice: preferredDevice,
                                     isSender: isSender, stripBytes: stripBytes) { data, error in
                if let data {
                    once.resume(returning: data)
                } else {
                    once.resume(throwing: LocalRDMABridgeError.failed(error ?? "RDMA prepare failed"))
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMASessionEndpoint.self, from: data)
    }

    func rdmaConnectSession(id: UUID, peerEndpoint: LocalRDMASessionEndpoint,
                            probeTimeoutMillis: Int) async throws {
        let encoded = try JSONEncoder().encode(peerEndpoint)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalRDMABridgeError.unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalRDMABridgeError.unavailable("无法连接辅助程序"))
                return
            }
            agent.rdmaConnectSession(id: id.uuidString, peerEndpoint: encoded,
                                     probeTimeoutMillis: probeTimeoutMillis) { error in
                if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else {
                    once.resume(returning: ())
                }
            }
        }
    }

    func rdmaSendFrame(id: UUID, surface: LocalRDMASurfaceBox,
                       header: LocalRDMAFrameHeader) async throws -> LocalRDMASendResult {
        let encoded = header.encodeWire()
        let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalRDMABridgeError.unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalRDMABridgeError.unavailable("无法连接辅助程序"))
                return
            }
            agent.rdmaSendFrame(id: id.uuidString, surface: surface.surface, header: encoded) { data, error in
                if let data {
                    once.resume(returning: data)
                } else {
                    once.resume(throwing: LocalRDMABridgeError.failed(error ?? "RDMA send failed"))
                }
            }
        }
        return try LocalRDMASendResult.decodeWire(data)
    }

    func rdmaReceiveNextFrame(id: UUID,
                              timeoutMillis: Int) async throws -> (surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader)? {
        let result = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<(LocalRDMASurfaceBox, Data)?, Error>) in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalRDMABridgeError.unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalRDMABridgeError.unavailable("无法连接辅助程序"))
                return
            }
            agent.rdmaReceiveNextFrame(id: id.uuidString, timeoutMillis: timeoutMillis) { surface, headerData, error in
                if let surface, let headerData {
                    once.resume(returning: (LocalRDMASurfaceBox(surface: surface), headerData))
                } else if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else {
                    once.resume(returning: nil)
                }
            }
        }
        guard let (box, headerData) = result else { return nil }
        let header = try LocalRDMAFrameHeader.decodeWire(headerData)
        return (box, header)
    }

    func rdmaWakeSession(id: UUID) {
        proxy(onError: { _ in })?.rdmaWakeSession(id: id.uuidString)
    }

    func rdmaSendInput(id: UUID, channel: UInt32, sequence: UInt32, payload: Data) {
        proxy(onError: { _ in })?.rdmaSendInput(id: id.uuidString, channel: channel, sequence: sequence, payload: payload)
    }

    func rdmaReceiveNextInput(id: UUID, timeoutMillis: Int) async throws -> LocalRDMAInputEvent? {
        try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalRDMABridgeError.unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalRDMABridgeError.unavailable("无法连接辅助程序"))
                return
            }
            agent.rdmaReceiveNextInput(id: id.uuidString, timeoutMillis: timeoutMillis) { channel, sequence, payload, error in
                if let payload {
                    once.resume(returning: LocalRDMAInputEvent(channel: channel, sequence: sequence, payload: payload))
                } else if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else {
                    once.resume(returning: nil)
                }
            }
        }
    }

    func rdmaMeasureRTT(id: UUID, timeoutMillis: Int) async throws -> UInt32 {
        try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalRDMABridgeError.unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalRDMABridgeError.unavailable("无法连接辅助程序"))
                return
            }
            agent.rdmaMeasureRTT(id: id.uuidString, timeoutMillis: timeoutMillis) { micros, error in
                if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else {
                    once.resume(returning: micros)
                }
            }
        }
    }

    func rdmaUpdateVBlank(id: UUID, targetNanos: UInt64, periodNanos: UInt32) {
        proxy(onError: { _ in })?.rdmaUpdateVBlank(id: id.uuidString, targetNanos: targetNanos, periodNanos: periodNanos)
    }

    func rdmaCloseSession(id: UUID) async {
        _ = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { _ in once.resume(returning: ()) }) else {
                once.resume(returning: ())
                return
            }
            agent.rdmaCloseSession(id: id.uuidString) {
                once.resume(returning: ())
            }
        }
    }

    /// 拉起独立 Dock / ⌘Tab 代理 App（`uTermWindowProxy.app`），返回直连内核 socketpair `FileHandle` 与 PID。
    func spawnWindowProxy(appName: String, macName: String, iconPNG: Data?) async throws -> (handle: FileHandle, pid: Int32) {
        try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalRDMABridgeError.unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalRDMABridgeError.unavailable("无法连接辅助程序"))
                return
            }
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
        guard let agent = proxy(onError: { _ in done.signal() }) else { return false }
        agent.shareSurfaceWithWindowProxy(pid: pid, surface: surface.surface) { ok in
            shared.withLock { $0 = ok }
            done.signal()
        }
        return done.wait(timeout: .now() + 3) == .success && shared.withLock { $0 }
    }

    func rdmaBulkPrepareReceive(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64) async throws -> UInt64 {
        try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalRDMABridgeError.unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalRDMABridgeError.unavailable("无法连接辅助程序"))
                return
            }
            agent.rdmaBulkPrepareReceive(id: id.uuidString, handle: handle, path: path, offset: offset, length: length) { token, error in
                if let error {
                    once.resume(throwing: LocalRDMABridgeError.failed(error))
                } else {
                    once.resume(returning: token)
                }
            }
        }
    }

    func rdmaBulkFinishReceive(id: UUID, token: UInt64, timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalRDMABridgeError.unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalRDMABridgeError.unavailable("无法连接辅助程序"))
                return
            }
            agent.rdmaBulkFinishReceive(id: id.uuidString, token: token, timeoutMillis: timeoutMillis) { data, error in
                if let data {
                    once.resume(returning: data)
                } else {
                    once.resume(throwing: LocalRDMABridgeError.failed(error ?? "RDMA bulk receive failed"))
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMABulkTransferResult.self, from: data)
    }

    func rdmaBulkCancelReceive(id: UUID, token: UInt64) {
        proxy(onError: { _ in })?.rdmaBulkCancelReceive(id: id.uuidString, token: token)
    }

    func rdmaBulkSend(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                      timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalRDMABridgeError.unavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalRDMABridgeError.unavailable("无法连接辅助程序"))
                return
            }
            agent.rdmaBulkSend(id: id.uuidString, handle: handle, path: path, offset: offset, length: length,
                               timeoutMillis: timeoutMillis) { data, error in
                if let data {
                    once.resume(returning: data)
                } else {
                    once.resume(throwing: LocalRDMABridgeError.failed(error ?? "RDMA bulk send failed"))
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMABulkTransferResult.self, from: data)
    }

    func listSessions(namespace: String) async throws -> [UUID] {
        try await withCheckedThrowingContinuation { continuation in
            let once = LocalShellOnce(continuation)
            guard let agent = proxy(onError: { once.resume(throwing: LocalShellError.agentUnavailable($0.localizedDescription)) }) else {
                once.resume(throwing: LocalShellError.agentUnavailable(String(localized: "无法建立连接")))
                return
            }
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

/// XPC 的回复与错误回调可能都来（连接断在回复途中），continuation 只能 resume 一次。
nonisolated private final class LocalShellOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        take()?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let taken = continuation
        continuation = nil
        return taken
    }
}

nonisolated private extension LocalShellOnce where T == FileHandle {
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
