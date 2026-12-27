import Darwin
import Foundation

/// 到 `agentd` 的一条连接。读、写各在自己的队列上，不占主线程。
nonisolated final class AgentdSocket: @unchecked Sendable {
    private let handle: FileHandle
    private let reading = DispatchQueue(label: "com.uozi.uTerm.agentd.read")
    private let writing = DispatchQueue(label: "com.uozi.uTerm.agentd.write")
    private let lock = NSLock()
    private var isClosed = false

    init(_ handle: FileHandle) {
        self.handle = handle
        var on: Int32 = 1
        _ = setsockopt(handle.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close() }

    /// 读一段；读到末尾、出错为 nil。一次只能有一个在读。
    func read() async -> Data? {
        await withCheckedContinuation { continuation in
            reading.async { [handle] in
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                var count: Int
                repeat { count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count) } while count < 0 && errno == EINTR
                continuation.resume(returning: count > 0 ? Data(buffer[..<count]) : nil)
            }
        }
    }

    /// 排队写一行。写不出去说明那头没了，读的一边会知道。
    func send(_ line: Data) { sendRaw(line + Data([0x0A])) }

    /// 原样写：搬别处来的字节流用。
    func sendRaw(_ bytes: Data) {
        writing.async { [handle] in Self.write(bytes, to: handle) }
    }

    @discardableResult
    private static func write(_ bytes: Data, to handle: FileHandle) -> Bool {
        bytes.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(handle.fileDescriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    /// 写完才回来；写不出去为 false。对方收得慢时，来的那一头也就跟着停。
    func write(_ bytes: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            writing.async { continuation.resume(returning: Self.write(bytes, to: self.handle)) }
        }
    }

    var isClosedLocally: Bool { lock.withLock { isClosed } }

    /// 断开。`agentd` 手上的活照旧。卡在读、写上的随之返回；文件描述符等都用完了再关（`handle` 释放时）。
    func close() {
        lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            shutdown(handle.fileDescriptor, SHUT_RDWR)
        }
    }
}

/// 把收到的字节切成行。
nonisolated struct AgentdLineSplitter: Sendable {
    private var pending = Data()
    /// `pending` 里已经找过、没有换行的长度：一行很长时不反复从头找。
    private var scanned = 0

    mutating func append(_ chunk: Data) throws -> [Data] {
        pending.append(chunk)
        var lines: [Data] = []
        var start = pending.startIndex
        while let newline = pending[(max(start, pending.startIndex + scanned))...].firstIndex(of: 0x0A) {
            if newline > start { lines.append(Data(pending[start..<newline])) }
            start = newline + 1
            scanned = start - pending.startIndex
        }
        pending = Data(pending[start...])
        scanned = pending.count
        guard pending.count <= AgentdWire.maxLineBytes else { throw AgentdWire.Failure.lineTooLong }
        return lines
    }
}

/// 请求与事件：发请求等它答复，别的消息按先后交给 `onMessage`。断开（进程退出、协议对不上）只报一次 `onEnd`。
@MainActor
final class AgentdClient {
    private let socket: AgentdSocket
    private var reader: Task<Void, Never>?
    private var waiting: [String: CheckedContinuation<AgentdWire.Reply, any Error>] = [:]
    private var readyWaiter: CheckedContinuation<Void, any Error>?
    private var isReady = false
    private(set) var capabilities: Set<String> = []
    /// 正在跑的那一份的版本；早先的不报，为 0。
    private(set) var build = 0
    private var end: AgentdWire.Failure?
    private var nextID = 0

    var onMessage: (AgentdWire.Message) -> Void = { _ in }
    var onEnd: (AgentdWire.Failure) -> Void = { _ in }

    init(socket: AgentdSocket) {
        self.socket = socket
        // 解析在主线程外；一条处理完再读下一条，来得太快时由 socket 挡住对面，不在内存里堆。
        reader = Task.detached { [socket, weak self] in
            var splitter = AgentdLineSplitter()
            var decoder = AgentdWire.Decoder()
            var failure = AgentdWire.Failure.disconnected
            do {
                while let chunk = await socket.read() {
                    for line in try splitter.append(chunk) {
                        let message = try decoder.decode(line)
                        guard let self else { return socket.close() }
                        await self.receive(message)
                    }
                }
            } catch {
                failure = error as? AgentdWire.Failure ?? .malformed
            }
            socket.close()
            await self?.finish(failure)
        }
    }

    deinit { socket.close() }

    /// 等它报 `ready`。
    func waitUntilReady(timeout: Duration = .seconds(15)) async throws {
        if let end { throw end }
        guard !isReady else { return }
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            self?.finish(.notReady)
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { readyWaiter = $0 }
    }

    /// bot 用之前核对：少了能力就不开，别让会话在没有工具、没有规则的样子下跑起来。
    func requireHostTools(for tool: AgentHistoryTool) throws {
        guard capabilities.contains(AgentdWire.hostToolsCapability), tool.takesTools(capabilities) else { throw AgentdWire.Failure.outdated }
    }

    /// 发一个请求，等它的答复。
    @discardableResult
    func request(_ method: String, _ params: [String: Any] = [:]) async throws -> AgentdWire.Reply {
        if let end { throw end }
        nextID += 1
        let id = String(nextID)
        let line = try AgentdWire.request(id: id, method: method, params: params)
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            socket.send(line)
        }
    }

    func close() { finish(.disconnected) }

    private func receive(_ message: AgentdWire.Message) {
        guard end == nil else { return }
        switch message.event {
        case .ready(let build, let capabilities):
            self.build = build
            self.capabilities = capabilities
            isReady = true
            readyWaiter?.resume()
            readyWaiter = nil
        case .response(let id, let reply):
            waiting.removeValue(forKey: id)?.resume(returning: reply)
        case .rejected(let id, let code, let message):
            waiting.removeValue(forKey: id)?.resume(throwing: AgentdWire.Failure.rejected(code: code, message: message))
        default:
            onMessage(message)
        }
    }

    private func finish(_ failure: AgentdWire.Failure) {
        guard end == nil else { return }
        end = failure
        socket.close()
        readyWaiter?.resume(throwing: failure)
        readyWaiter = nil
        let pending = waiting.values
        waiting = [:]
        for continuation in pending { continuation.resume(throwing: failure) }
        onEnd(failure)
    }
}
