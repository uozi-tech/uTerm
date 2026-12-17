import Foundation

nonisolated enum ProviderSocketMessage: Equatable, Sendable {
    case text(String)
    case binary(Data)
}

nonisolated enum ProviderSocketError: Error, Equatable, Sendable {
    /// 握手被拒。`status` 是 HTTP 状态码，拿不到时为 nil（连不上、TLS 失败）。
    case handshake(status: Int?)
    /// 服务端没有选中凭据的第一项：按打开失败处理（协议 5.1）。
    case subprotocolNotSelected
    /// 连接结束。`code` 是 WebSocket 的关闭码，没有收到关闭帧就断了时为 nil。
    case closed(code: Int?)
}

nonisolated protocol ProviderSocket: Sendable {
    func send(_ text: String) async throws
    func send(_ data: Data) async throws
    /// 连接结束时抛 `ProviderSocketError.closed`。
    func receive() async throws -> ProviderSocketMessage
    /// WebSocket 层的 ping，等到 pong 才返回。
    func ping() async throws
    func close()
}

nonisolated protocol ProviderSocketConnector: Sendable {
    /// 打开一条 WebSocket，凭据作为 `Sec-WebSocket-Protocol` 提出。
    func connect(to url: URL, subprotocols: [String]) async throws -> any ProviderSocket
}

/// `URLSessionWebSocketTask` 上的实现。
///
/// 握手不带 Cookie、不带 `Authorization`；`URLSession` 自己也不加 `Origin`（协议 6 要求没有：带着 `Origin`
/// 出示凭据的只能是拿到了凭据的网页，Provider 会拒绝）。`ProviderSocketHandshakeTests` 对着一个原始的 TCP
/// 监听核对过发出去的握手头。
nonisolated struct ProviderURLSessionConnector: ProviderSocketConnector {
    func connect(to url: URL, subprotocols: [String]) async throws -> any ProviderSocket {
        let socket = URLSessionProviderSocket(url: url, subprotocols: subprotocols)
        try await socket.open()
        return socket
    }
}

private nonisolated final class URLSessionProviderSocket: NSObject, ProviderSocket, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let expected: String?
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var opening: CheckedContinuation<Void, Error>?
    private var closeCode: Int?

    init(url: URL, subprotocols: [String]) {
        expected = subprotocols.first
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.webSocketTask(with: url, protocols: subprotocols)
        // 默认只收 1 MiB 的消息，一帧关键帧可以到 4 MiB；留出头的余量。
        task.maximumMessageSize = ProviderProtocol.maxFrameBytes + 4096
        self.session = session
        self.task = task
    }

    func open() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { opening = continuation }
                task?.resume()
            }
        } onCancel: {
            close()
        }
    }

    private func finishOpening(_ result: Result<Void, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { opening = nil }
            return opening
        }
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol selected: String?) {
        if let expected, selected != expected {
            finishOpening(.failure(ProviderSocketError.subprotocolNotSelected))
            close()
        } else {
            finishOpening(.success(()))
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith code: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.withLock { closeCode = code.rawValue }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // 握手阶段就结束：把 HTTP 状态码带出去，输入通道靠它分 401 / 403 / 429。
        let status = (task.response as? HTTPURLResponse)?.statusCode
        finishOpening(.failure(ProviderSocketError.handshake(status: status == 101 ? nil : status)))
        session.finishTasksAndInvalidate()
    }

    func send(_ text: String) async throws {
        guard let task else { throw ProviderSocketError.closed(code: nil) }
        do {
            try await task.send(.string(text))
        } catch {
            throw closedError()
        }
    }

    func send(_ data: Data) async throws {
        guard let task else { throw ProviderSocketError.closed(code: nil) }
        do {
            try await task.send(.data(data))
        } catch {
            throw closedError()
        }
    }

    func receive() async throws -> ProviderSocketMessage {
        guard let task else { throw ProviderSocketError.closed(code: nil) }
        do {
            switch try await task.receive() {
            case .string(let text): return .text(text)
            case .data(let data): return .binary(data)
            @unknown default: return .binary(Data())
            }
        } catch {
            throw closedError()
        }
    }

    /// 读失败时关闭帧的回调可能还没到，任务自己记的关闭码这时已经有了，两处取其一。
    private func closedError() -> ProviderSocketError {
        if let code = lock.withLock({ closeCode }) { return .closed(code: code) }
        if let raw = task?.closeCode.rawValue, raw > 0 { return .closed(code: raw) }
        return .closed(code: nil)
    }

    func ping() async throws {
        guard let task else { throw ProviderSocketError.closed(code: nil) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if error != nil {
                    continuation.resume(throwing: ProviderSocketError.closed(code: nil))
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
    }
}
