import Foundation
import WebKit

/// 让网页登录到本机的 Tolo；它说登录失效时再登一次，不重新加载网页，没发出去的东西都还在。
@MainActor
final class ToloLogin: NSObject, WKScriptMessageHandlerWithReply {
    nonisolated struct Server: Equatable, Sendable {
        var origin: URL
        var key: String
        /// 哪一份程序；换新之后网页也要跟着换。
        var version: String?

        init(origin: URL, key: String, version: String? = nil) { (self.origin, self.key, self.version) = (origin, key, version) }

        init?(_ report: ToloReport) {
            guard let origin = report.address.flatMap(URL.init(string:)), let key = report.key else { return nil }
            self.init(origin: origin, key: key, version: report.version)
        }
    }

    static let cookieName = "tolo_session"
    private let connect: () async throws -> Server
    private let cookies: WKHTTPCookieStore
    private(set) var origin: URL?
    private var ongoing: Task<URL, Error>?

    init(cookies: WKHTTPCookieStore, connect: @escaping () async throws -> Server) {
        (self.cookies, self.connect) = (cookies, connect)
    }

    /// 接上（没在跑就拉起来）、换一张一次性的票、再换登录 cookie。密钥和票都不给网页。同时来的几次合成一次。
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
        await cookies.setCookie(cookie)
        origin = server.origin
        return server.origin
    }

    func cookieHeader() async -> String? {
        guard let host = origin?.host() else { return nil }
        return await cookies.allCookies().first { $0.domain == host && $0.name == Self.cookieName }.map { "\($0.name)=\($0.value)" }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        // 网页里能预览别的网站，只有 Tolo 自己的页面可以要。
        let source = message.frameInfo.securityOrigin
        guard let origin, source.protocol == origin.scheme, source.host == origin.host(), source.port == origin.port ?? 0 else { return (false, nil) }
        return ((try? await signIn()) != nil, nil)
    }
}

/// 票换 cookie 的那一步回的是跳转，只要 cookie、不跟过去。用回调的写法：`async` 的那种会让编译器崩溃（Swift 6.4.4）。
private nonisolated final class KeepRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}
