import Foundation
import IOSurface

/// 远控进程里的文件服务：交给它包内的无沙盒 XPC 服务（和 App 里的是同一个 `uTermShellAgent`）执行。远控进程自己带沙盒，
/// 读不到用户的主目录；XPC 服务随远控进程而不是随 App 生灭，所以 App 重启时在途的文件请求、命令照常完成。
nonisolated final class RemoteHostFileClient: LocalRDMABridgeClient, @unchecked Sendable {
    static let shared = RemoteHostFileClient()

    private let lock = NSLock()
    private var connection: NSXPCConnection?

    private func proxy(onError: @escaping @Sendable (Error) -> Void) -> (any LocalShellAgentProtocol)? {
        lock.withLock {
            if connection == nil {
                let connection = NSXPCConnection(serviceName: LocalShellAgent.serviceName)
                connection.remoteObjectInterface = NSXPCInterface(with: LocalShellAgentProtocol.self)
                connection.invalidationHandler = { @Sendable [weak self] in self?.lock.withLock { self?.connection = nil } }
                connection.resume()
                self.connection = connection
            }
            return connection?.remoteObjectProxyWithErrorHandler(onError) as? any LocalShellAgentProtocol
        }
    }

    func perform(_ payload: Data) async -> Data {
        await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            let failure: @Sendable (String) -> Data = { message in
                RemoteFileCodec.packReply(.failure(RemoteFileCodec.requestID(of: payload) ?? UUID(),
                                                   RemoteFileError(.unreachable, message)), compress: false)
            }
            guard let proxy = proxy(onError: { @Sendable error in
                once.resume(failure(String(localized: "Mac 上的辅助程序没有响应：\(error.localizedDescription)")))
            }) else {
                return once.resume(failure(String(localized: "Mac 上的辅助程序没有响应")))
            }
            proxy.fileRequest(payload) { once.resume($0) }
        }
    }

    func rdmaDiagnostics() async -> LocalRDMADiagnostics? {
        let data: Data? = await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { _ in once.resume(nil) }) else {
                return once.resume(nil)
            }
            proxy.rdmaDiagnostics { once.resume($0) }
        }
        guard let data else { return nil }
        return try? JSONDecoder().decode(LocalRDMADiagnostics.self, from: data)
    }

    func rdmaPrepareSession(id: UUID, preferredDevice: String?, isSender: Bool,
                            stripBytes: Int) async throws -> LocalRDMASessionEndpoint {
        let result: Result<Data, Error> = await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { once.resume(.failure(LocalRDMABridgeError.unavailable($0.localizedDescription))) }) else {
                return once.resume(.failure(LocalRDMABridgeError.unavailable("无法连接辅助程序")))
            }
            proxy.rdmaPrepareSession(id: id.uuidString, preferredDevice: preferredDevice,
                                     isSender: isSender, stripBytes: stripBytes) { data, error in
                if let data {
                    once.resume(.success(data))
                } else {
                    once.resume(.failure(LocalRDMABridgeError.failed(error ?? "RDMA prepare failed")))
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMASessionEndpoint.self, from: try result.get())
    }

    func rdmaConnectSession(id: UUID, peerEndpoint: LocalRDMASessionEndpoint,
                            probeTimeoutMillis: Int) async throws {
        let encoded = try JSONEncoder().encode(peerEndpoint)
        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { once.resume(.failure(LocalRDMABridgeError.unavailable($0.localizedDescription))) }) else {
                return once.resume(.failure(LocalRDMABridgeError.unavailable("无法连接辅助程序")))
            }
            proxy.rdmaConnectSession(id: id.uuidString, peerEndpoint: encoded,
                                     probeTimeoutMillis: probeTimeoutMillis) { error in
                if let error {
                    once.resume(.failure(LocalRDMABridgeError.failed(error)))
                } else {
                    once.resume(.success(()))
                }
            }
        }
        try result.get()
    }

    func rdmaSendFrame(id: UUID, surface: LocalRDMASurfaceBox,
                       header: LocalRDMAFrameHeader) async throws -> LocalRDMASendResult {
        let encoded = header.encodeWire()
        let result: Result<Data, Error> = await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { once.resume(.failure(LocalRDMABridgeError.unavailable($0.localizedDescription))) }) else {
                return once.resume(.failure(LocalRDMABridgeError.unavailable("无法连接辅助程序")))
            }
            proxy.rdmaSendFrame(id: id.uuidString, surface: surface.surface, header: encoded) { data, error in
                if let data {
                    once.resume(.success(data))
                } else {
                    once.resume(.failure(LocalRDMABridgeError.failed(error ?? "RDMA send failed")))
                }
            }
        }
        return try LocalRDMASendResult.decodeWire(try result.get())
    }

    func rdmaReceiveNextFrame(id: UUID,
                              timeoutMillis: Int) async throws -> (surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader)? {
        let result: Result<(LocalRDMASurfaceBox, Data)?, Error> = await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { once.resume(.failure(LocalRDMABridgeError.unavailable($0.localizedDescription))) }) else {
                return once.resume(.failure(LocalRDMABridgeError.unavailable("无法连接辅助程序")))
            }
            proxy.rdmaReceiveNextFrame(id: id.uuidString, timeoutMillis: timeoutMillis) { surface, headerData, error in
                if let surface, let headerData {
                    once.resume(.success((LocalRDMASurfaceBox(surface: surface), headerData)))
                } else if let error {
                    once.resume(.failure(LocalRDMABridgeError.failed(error)))
                } else {
                    once.resume(.success(nil))
                }
            }
        }
        guard let (box, headerData) = try result.get() else { return nil }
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
        let result: Result<LocalRDMAInputEvent?, Error> = await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { once.resume(.failure(LocalRDMABridgeError.unavailable($0.localizedDescription))) }) else {
                return once.resume(.failure(LocalRDMABridgeError.unavailable("无法连接辅助程序")))
            }
            proxy.rdmaReceiveNextInput(id: id.uuidString, timeoutMillis: timeoutMillis) { channel, sequence, payload, error in
                if let payload {
                    once.resume(.success(LocalRDMAInputEvent(channel: channel, sequence: sequence, payload: payload)))
                } else if let error {
                    once.resume(.failure(LocalRDMABridgeError.failed(error)))
                } else {
                    once.resume(.success(nil))
                }
            }
        }
        return try result.get()
    }

    func rdmaMeasureRTT(id: UUID, timeoutMillis: Int) async throws -> UInt32 {
        let result: Result<UInt32, Error> = await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { once.resume(.failure(LocalRDMABridgeError.unavailable($0.localizedDescription))) }) else {
                return once.resume(.failure(LocalRDMABridgeError.unavailable("无法连接辅助程序")))
            }
            proxy.rdmaMeasureRTT(id: id.uuidString, timeoutMillis: timeoutMillis) { micros, error in
                if let error {
                    once.resume(.failure(LocalRDMABridgeError.failed(error)))
                } else {
                    once.resume(.success(micros))
                }
            }
        }
        return try result.get()
    }

    func rdmaUpdateVBlank(id: UUID, targetNanos: UInt64, periodNanos: UInt32) {
        proxy(onError: { _ in })?.rdmaUpdateVBlank(id: id.uuidString, targetNanos: targetNanos, periodNanos: periodNanos)
    }

    func rdmaCloseSession(id: UUID) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { _ in once.resume(()) }) else {
                return once.resume(())
            }
            proxy.rdmaCloseSession(id: id.uuidString) { once.resume(()) }
        }
    }

    func rdmaBulkPrepareReceive(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64) async throws -> UInt64 {
        let result: Result<UInt64, Error> = await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { once.resume(.failure(LocalRDMABridgeError.unavailable($0.localizedDescription))) }) else {
                return once.resume(.failure(LocalRDMABridgeError.unavailable("无法连接辅助程序")))
            }
            proxy.rdmaBulkPrepareReceive(id: id.uuidString, handle: handle, path: path, offset: offset, length: length) { token, error in
                if let error {
                    once.resume(.failure(LocalRDMABridgeError.failed(error)))
                } else {
                    once.resume(.success(token))
                }
            }
        }
        return try result.get()
    }

    func rdmaBulkFinishReceive(id: UUID, token: UInt64, timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        let result: Result<Data, Error> = await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { once.resume(.failure(LocalRDMABridgeError.unavailable($0.localizedDescription))) }) else {
                return once.resume(.failure(LocalRDMABridgeError.unavailable("无法连接辅助程序")))
            }
            proxy.rdmaBulkFinishReceive(id: id.uuidString, token: token, timeoutMillis: timeoutMillis) { data, error in
                if let data {
                    once.resume(.success(data))
                } else {
                    once.resume(.failure(LocalRDMABridgeError.failed(error ?? "RDMA bulk receive failed")))
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMABulkTransferResult.self, from: try result.get())
    }

    func rdmaBulkCancelReceive(id: UUID, token: UInt64) {
        proxy(onError: { _ in })?.rdmaBulkCancelReceive(id: id.uuidString, token: token)
    }

    func rdmaBulkSend(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                      timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        let result: Result<Data, Error> = await withCheckedContinuation { continuation in
            let once = RemoteOnce(continuation)
            guard let proxy = proxy(onError: { once.resume(.failure(LocalRDMABridgeError.unavailable($0.localizedDescription))) }) else {
                return once.resume(.failure(LocalRDMABridgeError.unavailable("无法连接辅助程序")))
            }
            proxy.rdmaBulkSend(id: id.uuidString, handle: handle, path: path, offset: offset, length: length,
                               timeoutMillis: timeoutMillis) { data, error in
                if let data {
                    once.resume(.success(data))
                } else {
                    once.resume(.failure(LocalRDMABridgeError.failed(error ?? "RDMA bulk send failed")))
                }
            }
        }
        return try JSONDecoder().decode(LocalRDMABulkTransferResult.self, from: try result.get())
    }

    /// 门禁同 App 里的 `RemoteFileAccess.live`：和「允许打开本机终端」共用一个开关。
    @MainActor
    static func access(settings: RemoteControlSettings) -> RemoteFileAccess {
        RemoteFileAccess(refusal: { [weak settings] _ in
            guard let settings else { return RemoteFileError(.unreachable, String(localized: "远控进程正在退出")) }
            guard settings.isLocalShellEnabled else {
                return RemoteFileError(.disabled, String(localized: "Mac 上没有打开「允许打开本机终端」（远程访问文件、执行命令和它共用这个开关）。在 Mac 的 uTerm 里打开「设置 › 远程控制」。"))
            }
            return nil
        }, perform: { payload in await shared.perform(payload) })
    }
}
