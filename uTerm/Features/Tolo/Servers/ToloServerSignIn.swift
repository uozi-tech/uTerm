import AppKit
import AuthenticationServices
import CryptoKit
import Foundation

/// 用浏览器登录服务器支持的第三方平台。走服务器给原生客户端的那套接口（tolo 的 `backend/routers/http/auth/native.go`）：
/// 带着一次性校验值去浏览器里登，回来的凭证只有这里换得出登录。uTerm 看不到平台的密码。
struct ToloServerSignIn {
    enum Failure: Error { case cancelled, refused }

    let origin: URL
    /// 打开浏览器，等它回到 `tolo://auth/complete`。
    var authenticate: @MainActor (URL, ASPresentationAnchor?) async throws -> URL = { try await Browser.open($0, from: $1) }

    @MainActor
    func run(provider: String, from window: NSWindow?) async throws -> HTTPCookie {
        let verifier = SymmetricKey(size: .bits256).withUnsafeBytes { Self.hex($0) }
        let challenge = Self.hex(SHA256.hash(data: Data(verifier.utf8)))
        struct Started: Decodable { var url: URL }
        let started = try JSONDecoder().decode(Started.self, from: try await post("/api/auth/native/start", ["provider": provider, "challenge": challenge]).0)
        guard started.url.scheme == "https" || ToloServers.isLocal(started.url.host() ?? "") else { throw Failure.refused }

        let back = URLComponents(url: try await authenticate(started.url, window), resolvingAgainstBaseURL: false)
        func value(_ name: String) -> String? { back?.queryItems?.first { $0.name == name }?.value }
        guard back?.scheme == "tolo", back?.host == "auth", back?.path == "/complete", value("challenge") == challenge, let code = value("code") else { throw Failure.refused }

        let (_, response) = try await post("/api/auth/native/exchange", ["code": code, "verifier": verifier])
        let headers = response.allHeaderFields as? [String: String] ?? [:]
        guard let cookie = HTTPCookie.cookies(withResponseHeaderFields: headers, for: origin).first(where: { $0.name == ToloServers.loginCookie }) else { throw Failure.refused }
        return cookie
    }

    /// 让服务器作废这次登录。连不上就算了。
    func signOut(_ cookies: [HTTPCookie]) async { _ = try? await post("/api/auth/logout", [:], cookies: cookies) }

    private func post(_ path: String, _ body: [String: String], cookies: [HTTPCookie] = []) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: origin.appending(path: path))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("uTerm (macOS)", forHTTPHeaderField: "User-Agent")
        for (name, value) in HTTPCookie.requestHeaderFields(with: cookies) { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { throw Failure.refused }
        return (data, response)
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    /// 凭据只交给填的那台。
    private nonisolated final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    /// `tolo://` 只在这一次登录里归它，不用给 uTerm 登记。
    @MainActor
    private final class Browser: NSObject, ASWebAuthenticationPresentationContextProviding {
        private let anchor: ASPresentationAnchor
        private init(anchor: ASPresentationAnchor) { self.anchor = anchor }
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }

        private var session: ASWebAuthenticationSession?
        private var waiting: CheckedContinuation<URL, Error>?

        static func open(_ url: URL, from window: ASPresentationAnchor?) async throws -> URL {
            let browser = Browser(anchor: window ?? NSApp.keyWindow ?? NSWindow())
            return try await withCheckedThrowingContinuation { browser.start(url, $0) }
        }

        /// 等的时候由回调留着自己。
        private func start(_ url: URL, _ continuation: CheckedContinuation<URL, Error>) {
            waiting = continuation
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme("tolo")) { back, _ in
                Task { @MainActor in self.finish(back) }
            }
            session.presentationContextProvider = self
            self.session = session
            if !session.start() { finish(nil) }
        }

        private func finish(_ back: URL?) {
            if let back { waiting?.resume(returning: back) } else { waiting?.resume(throwing: Failure.cancelled) }
            (waiting, session) = (nil, nil)
        }
    }
}
