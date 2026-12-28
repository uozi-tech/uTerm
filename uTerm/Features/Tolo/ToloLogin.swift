import Foundation

/// 登录到本机的 Tolo。界面说登录失效时再登一次，没发出去的东西都还在。cookie 只在内存里。
@MainActor
final class ToloLogin {
    nonisolated struct Server: Equatable, Sendable {
        var origin: URL
        var key: String
        /// 哪一份程序。
        var version: String?

        init(origin: URL, key: String, version: String? = nil) { (self.origin, self.key, self.version) = (origin, key, version) }

        init?(_ report: ToloReport) {
            guard let origin = report.address.flatMap(URL.init(string:)), let key = report.key else { return nil }
            self.init(origin: origin, key: key, version: report.version)
        }
    }

    private let connect: () async throws -> Server
    private(set) var origin: URL?
    /// `tolo_session=…`
    private(set) var cookie: String?
    private var ongoing: Task<URL, Error>?

    init(connect: @escaping () async throws -> Server) { self.connect = connect }

    /// 接上（没在跑就拉起来）、换一张一次性的票、再换登录 cookie。密钥和票都不给界面。同时来的几次合成一次。
    @discardableResult
    func signIn() async throws -> URL {
        if let ongoing { return try await ongoing.value }
        let task = Task { try await self.exchange() }
        ongoing = task
        defer { ongoing = nil }
        return try await task.value
    }

    private func exchange() async throws -> URL {
        let server = try await connect()
        let session = URLSession(configuration: .ephemeral, delegate: KeepRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: server.origin.appending(path: "/api/auth/local/ticket"), timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("Bearer " + server.key, forHTTPHeaderField: "Authorization")
        let ticket = try JSONDecoder().decode([String: String].self, from: try await session.data(for: request).0)["ticket"]

        let login = server.origin.appending(path: "/api/auth/local").appending(queryItems: [URLQueryItem(name: "ticket", value: ticket)])
        guard let response = try await session.data(from: login).1 as? HTTPURLResponse, response.statusCode == 303,
              let cookie = HTTPCookie.cookies(withResponseHeaderFields: response.allHeaderFields as? [String: String] ?? [:], for: server.origin).first
        else { throw URLError(.userAuthenticationRequired) }
        (origin, self.cookie) = (server.origin, "\(cookie.name)=\(cookie.value)")
        return server.origin
    }
}

/// 票换 cookie 的那一步回的是跳转，只要 cookie、不跟过去。用回调的写法：`async` 的那种会让编译器崩溃（Swift 6.4.4）。
private nonisolated final class KeepRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}
