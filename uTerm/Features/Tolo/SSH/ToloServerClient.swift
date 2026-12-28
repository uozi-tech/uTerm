import Foundation

/// 在本机的 Tolo 后端登记、撤销一台电脑。用的是它给界面的那套接口，登录同 `ToloLogin`，但不碰界面的登录状态；
/// 登记只认本机密钥，登录了也不行：界面里不能替这台 Mac 加电脑。
@MainActor
struct ToloServerClient {
    /// 接上后端，没在跑就拉起来。
    var connect: () async throws -> ToloLogin.Server

    struct Registration: Equatable, Sendable {
        var id: String
        var configuration: ToloHostPackage.Configuration
    }

    /// 令牌两边各自算，后端只存它的摘要；这里交给主机之后也不留。
    func register(name: String) async throws -> Registration {
        struct Ticket: Decodable { let command: String }
        struct Claim: Decodable { let runtimeId: String }
        let server = try await connect(), session = Session(origin: server.origin)
        defer { session.end() }
        let ticket: Ticket = try await session.send("POST", "/api/connector/install-ticket", ["platform": "darwin-arm64"], key: server.key)
        guard let match = ticket.command.firstMatch(of: /Tolo-Setup ([0-9a-f]{64})/) else { throw URLError(.cannotParseResponse) }
        let setup = String(match.1), client = Self.secret(), device = Self.secret()
        // 名字最多 80 字节。
        var short = name
        while short.utf8.count > 80 { short.removeLast() }
        let claim: Claim = try await session.send("POST", "/api/connect/claim", ["setupToken": setup, "clientKey": client, "deviceId": device, "name": short.isEmpty ? "SSH" : short])
        return Registration(id: claim.runtimeId, configuration: .init(token: ToloHostPackage.token(setup: setup, client: client, device: device)))
    }

    /// 还登记着没有：用户可能在 Tolo 里删掉了它。
    func isRegistered(_ id: String) async throws -> Bool {
        struct Computer: Decodable { let id: String }
        let session = try await signIn()
        defer { session.end() }
        let computers: [Computer] = try await session.send("GET", "/api/runtimes")
        return computers.contains { $0.id == id }
    }

    /// 撤销：令牌立刻作废，它手上的会话标成中断。已经没有了也算成。
    func unregister(_ id: String) async throws {
        let session = try await signIn()
        defer { session.end() }
        try await session.delete("/api/runtimes/" + id)
    }

    private static func secret() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined() // 系统的随机源，够做密钥。
    }

    private func signIn() async throws -> Session {
        struct Ticket: Decodable { let ticket: String }
        let server = try await connect()
        let session = Session(origin: server.origin)
        do {
            let ticket: Ticket = try await session.send("POST", "/api/auth/local/ticket", key: server.key)
            try await session.open("/api/auth/local", ticket: ticket.ticket)
            return session
        } catch {
            session.end()
            throw error
        }
    }

    /// 一次登录，Cookie 只在内存里。
    private struct Session {
        let origin: URL
        private let session = URLSession(configuration: .ephemeral)

        func end() { session.finishTasksAndInvalidate() }

        func send<Reply: Decodable>(_ method: String, _ path: String, _ body: [String: String]? = nil, key: String? = nil) async throws -> Reply {
            var request = URLRequest(url: origin.appending(path: path), timeoutInterval: 10)
            request.httpMethod = method
            if let body { request.httpBody = try JSONEncoder().encode(body) }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(Reply.self, from: data)
        }

        func open(_ path: String, ticket: String) async throws {
            // 跟着跳转去的网页用不上，但 Cookie 已经收下了。
            _ = try await session.data(from: origin.appending(path: path).appending(queryItems: [URLQueryItem(name: "ticket", value: ticket)]))
        }

        func delete(_ path: String) async throws {
            var request = URLRequest(url: origin.appending(path: path), timeoutInterval: 10)
            request.httpMethod = "DELETE"
            let status = (try await session.data(for: request).1 as? HTTPURLResponse)?.statusCode
            guard status == 204 || status == 404 else { throw URLError(.badServerResponse) }
        }
    }
}
