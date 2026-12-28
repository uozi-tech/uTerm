import Foundation
import Network

/// 一问一答的本机 HTTP，给假后端用。
nonisolated final class TinyHTTPServer: @unchecked Sendable {
    struct Request { var method, path: String; var body: Data; var authorization = "" }
    let origin: URL
    private let listener: NWListener

    init(answer: @escaping @Sendable (Request) -> (head: String, body: String)) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Self.read(connection, Data()) { request in
                let (head, body) = answer(request)
                connection.send(content: Data("HTTP/1.1 \(head)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        ready.wait()
        origin = URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")!
    }

    func stop() { listener.cancel() }

    /// 头和正文可能分几段来。
    private static func read(_ connection: NWConnection, _ collected: Data, done: @escaping @Sendable (Request) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            let all = collected + (data ?? Data())
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                if error == nil, !isComplete { read(connection, all, done: done) }
                return
            }
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self).split(separator: "\r\n")
            let length = head.lazy.compactMap { $0.lowercased().hasPrefix("content-length:") ? Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) : nil }.first ?? 0
            let body = all[end.upperBound...]
            guard body.count >= length || isComplete || error != nil else { return read(connection, all, done: done) }
            let words = (head.first ?? "").split(separator: " ").map(String.init)
            let authorization = head.first { $0.lowercased().hasPrefix("authorization:") }.map { $0.dropFirst(14).trimmingCharacters(in: .whitespaces) } ?? ""
            if words.count > 1 { done(Request(method: words[0], path: words[1], body: Data(body), authorization: authorization)) }
        }
    }
}

/// 只会登录的假后端。
final class FakeToloServer {
    private let server: TinyHTTPServer
    var origin: URL { server.origin }

    init() throws {
        server = try TinyHTTPServer { request in
            if request.path.hasPrefix("/api/auth/local/ticket") { return ("200 OK", #"{"ticket":"t"}"#) }
            if request.path.hasPrefix("/api/auth/local") { return ("303 See Other\r\nLocation: /workspace\r\nSet-Cookie: tolo_session=x; Path=/", "") }
            // 接得上，只是没有消息：不会反复重新登录。
            if request.path.hasPrefix("/api/state/events") { return ("200 OK\r\nContent-Type: text/event-stream", "") }
            return ("404 Not Found", "")
        }
    }

    func stop() { server.stop() }
}

/// 登记、撤销电脑的假后端。没登录的一律不认。
nonisolated final class FakeToloAPI: @unchecked Sendable {
    static let setup = String(repeating: "ab", count: 32)
    private let lock = NSLock()
    private var state = (computers: [String](), bodies: [String: [String: String]](), requests: [String]())
    private var server: TinyHTTPServer!
    var origin: URL { server.origin }
    var computers: [String] {
        get { lock.withLock { state.computers } }
        set { lock.withLock { state.computers = newValue } }
    }
    var bodies: [String: [String: String]] { lock.withLock { state.bodies } }
    var requests: [String] { lock.withLock { state.requests } }

    init() throws {
        server = try TinyHTTPServer { [unowned self] request in
            lock.withLock {
                state.requests.append(request.method + " " + request.path)
                state.bodies[request.path] = try? JSONDecoder().decode([String: String].self, from: request.body)
                switch (request.method, request.path.split(separator: "?").first.map(String.init) ?? "") {
                case ("POST", "/api/auth/local/ticket"): return ("200 OK", #"{"ticket":"t"}"#)
                case ("GET", "/api/auth/local"): return ("200 OK\r\nSet-Cookie: tolo_session=x; Path=/", "")
                // 只认本机密钥，登录了也不给。
                case ("POST", "/api/connector/install-ticket") where !request.authorization.hasPrefix("Bearer "): return ("403 Forbidden", "{}")
                case ("POST", "/api/connector/install-ticket"): return ("200 OK", #"{"command":"curl -H 'Authorization: Tolo-Setup \#(Self.setup)' x"}"#)
                case ("POST", "/api/connect/claim"):
                    state.computers.append("pc1")
                    return ("200 OK", #"{"runtimeId":"pc1","ownerName":"Local"}"#)
                case ("GET", "/api/runtimes"): return ("200 OK", "[" + state.computers.map { #"{"id":"\#($0)"}"# }.joined(separator: ",") + "]")
                case ("DELETE", let path):
                    let id = path.split(separator: "/").last.map(String.init) ?? ""
                    guard state.computers.contains(id) else { return ("404 Not Found", "{}") }
                    state.computers.removeAll { $0 == id }
                    return ("204 No Content", "")
                default: return ("404 Not Found", "{}")
                }
            }
        }
    }

    func stop() { server.stop() }
}
