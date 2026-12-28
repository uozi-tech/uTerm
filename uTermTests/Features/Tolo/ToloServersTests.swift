import CryptoKit
import WebKit
import XCTest
@testable import uTerm

/// 登录别处的 Tolo 服务器（docs/tolo-servers.md）。
@MainActor
final class ToloServersTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "ToloServersTests"

    override func setUp() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws { UserDefaults().removePersistentDomain(forName: suite) }

    // MARK: 地址

    func testAddressKeepsOnlyTheOrigin() throws {
        for (text, origin) in [(" tolo.example.com ", "https://tolo.example.com"), ("HTTPS://Tolo.Example.com:443/login?a=1#b", "https://tolo.example.com"),
                               ("tolo.example.com:8443", "https://tolo.example.com:8443"), ("http://192.168.1.4:8088/", "http://192.168.1.4:8088"),
                               ("http://localhost", "http://localhost"), ("http://mac.local:80", "http://mac.local"), ("http://[::1]:8088", "http://[::1]:8088")] {
            XCTAssertEqual(try ToloServers.address(text).absoluteString, origin, text)
        }
    }

    func testPlainHTTPIsOnlyForTheLocalNetwork() {
        for text in ["http://tolo.example.com", "http://8.8.8.8", "http://172.32.0.1", "http://192.168.1.4.example.com", "http://localhost.example.com", "http://10.0.0"] {
            XCTAssertThrowsError(try ToloServers.address(text), text) { XCTAssertEqual($0 as? ToloServers.AddressError, .needsHTTPS, text) }
        }
        for text in ["", "ftp://a.com", "file:///etc", "javascript:alert(1)", "https://user:pw@a.com", "https://"] {
            XCTAssertThrowsError(try ToloServers.address(text), text) { XCTAssertEqual($0 as? ToloServers.AddressError, .invalid, text) }
        }
    }

    // MARK: 网页能去哪

    private func decide(_ url: String, main: Bool = true, link: Bool = false, origin: String = "https://tolo.example.com") -> ToloServerRules.Decision {
        ToloServerRules.decide(URL(string: url)!, isMainFrame: main, isUserLink: link, origin: URL(string: origin)!)
    }

    func testThePageStaysOnItsServer() {
        XCTAssertEqual(decide("https://tolo.example.com/login"), .allow)
        XCTAssertEqual(decide("https://tolo.example.com:443/login"), .allow)
        XCTAssertEqual(decide("https://example.org/", link: true), .browser)
        XCTAssertEqual(decide("https://example.org/"), .blocked, "不是用户点的，不替它开浏览器")
        XCTAssertEqual(decide("http://tolo.example.com/"), .blocked, "不降成不加密的")
        XCTAssertEqual(decide("https://tolo.example.com.evil.org/"), .blocked)
        XCTAssertEqual(decide("https://tolo.example.com:8443/"), .blocked)
        XCTAssertEqual(decide("https://challenges.cloudflare.com/x", main: false), .allow, "人机验证在框架里")
    }

    func testThePageCannotReachUTermOrOtherApps() {
        for url in ["uterm://pair?x=1", "tolo://auth/complete?code=1", "file:///etc/passwd", "ssh://host", "javascript:1", "data:text/html,x"] {
            XCTAssertEqual(decide(url), .ignore, url)
            XCTAssertEqual(decide(url, link: true), .ignore, url)
        }
        XCTAssertEqual(decide("uterm://pair", main: false), .ignore)
        XCTAssertEqual(decide("mailto:a@b.c", link: true), .browser)
        XCTAssertEqual(decide("mailto:a@b.c"), .ignore)
    }

    func testThirdPartySignInIsRecognisedByWhereItReturns() {
        func platform(_ back: String) -> String { "https://github.com/login/oauth/authorize?client_id=1&redirect_uri=" + back.addingPercentEncoding(withAllowedCharacters: .alphanumerics)! }
        XCTAssertEqual(decide(platform("https://tolo.example.com/api/auth/oauth/github/callback")), .signIn(provider: "github"))
        for back in ["https://evil.org/api/auth/oauth/github/callback", "https://tolo.example.com/other", "https://tolo.example.com/api/auth/oauth/../callback", "https://tolo.example.com/api/auth/oauth/github/callback/x"] {
            XCTAssertEqual(decide(platform(back)), .blocked, back)
        }
    }

    /// 网页的脚本碰不到这台 Mac 上的服务；自己的服务器照常。
    func testThePageCannotReachServicesOnThisMac() async throws {
        let own = try server("自己"), other = try server("别的")
        defer { own.stop(); other.stop() }
        let servers = ToloServers(defaults: defaults), page = ToloServerPage(server: servers.add(own.origin), servers: servers, store: .nonPersistent())
        await page.open()
        try await wait("打开") { !page.isLoading }
        let web = try XCTUnwrap(page.web)
        func fetch(_ url: String) async throws -> String? {
            try await web.callAsyncJavaScript("try { return await (await fetch(url)).text() } catch (e) { return 'blocked' }", arguments: ["url": url], contentWorld: .page) as? String
        }
        let mine = try await fetch(own.origin.absoluteString + "/x"), theirs = try await fetch(other.origin.absoluteString + "/x"), named = try await fetch("http://localhost:\(other.origin.port!)/x")
        XCTAssertEqual([mine, theirs, named], ["自己", "blocked", "blocked"])
        let handlers = try await web.callAsyncJavaScript("return typeof window.webkit?.messageHandlers", contentWorld: .page) as? String
        XCTAssertNotEqual(handlers, "object", "网页里没有能叫 uTerm 的口子")
        page.close()
    }

    // MARK: 登录

    func testEachServerKeepsItsOwnDataAndSignOutClearsOnlyOne() async throws {
        let a = try server("a"), b = try server("b")
        defer { a.stop(); b.stop() }
        let servers = ToloServers(defaults: defaults), first = servers.add(a.origin), second = servers.add(b.origin)
        XCTAssertEqual(servers.add(a.origin).id, first.id, "同一个地址只有一台")
        for server in [first, second] {
            let page = ToloServerPage(server: server, servers: servers)
            servers.pages[server.id] = page
            await page.open()
            try await wait("登录") { servers.all.first { $0.id == server.id }?.isSignedIn == true }
        }
        XCTAssertTrue(ToloServers(defaults: defaults).all.allSatisfy(\.isSignedIn), "重开后还记得")

        await servers.signOut(first.id)
        XCTAssertEqual(servers.all.map(\.id), [second.id])
        XCTAssertNil(servers.pages[first.id])
        XCTAssertTrue(a.requests.contains { $0.hasPrefix("POST /api/auth/logout") }, "服务器那边也作废")
        XCTAssertFalse(b.requests.contains { $0.contains("logout") })
        let left = await WKWebsiteDataStore(forIdentifier: first.id).httpCookieStore.allCookies(), kept = await WKWebsiteDataStore(forIdentifier: second.id).httpCookieStore.allCookies()
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(kept.map(\.name), [ToloServers.loginCookie])
        await servers.signOut(second.id)
        for id in [first.id, second.id] { try? await WKWebsiteDataStore.remove(forIdentifier: id) }
    }

    func testBrowserSignInExchangesAOneTimeCode() async throws {
        let server = try server("x")
        defer { server.stop() }
        var signIn = ToloServerSignIn(origin: server.origin)
        signIn.authenticate = { url, _ in
            XCTAssertEqual(url.host(), "platform.example")
            let challenge = try XCTUnwrap(server.bodies["/api/auth/native/start"]?["challenge"])
            return URL(string: "tolo://auth/complete?challenge=\(challenge)&code=abc")!
        }
        let cookie = try await signIn.run(provider: "github", from: nil)
        XCTAssertEqual(cookie.value, "fresh")
        let sent = try XCTUnwrap(server.bodies["/api/auth/native/exchange"]), verifier = try XCTUnwrap(sent["verifier"])
        XCTAssertEqual(sent["code"], "abc")
        XCTAssertEqual(verifier.count, 64)
        XCTAssertEqual(SHA256.hash(data: Data(verifier.utf8)).map { String(format: "%02x", $0) }.joined(), server.bodies["/api/auth/native/start"]?["challenge"])

        // 不是这一次的、没带凭证的都不认。
        for back in ["tolo://auth/complete?challenge=other&code=abc", "tolo://auth/complete?error=denied", "https://auth/complete?code=abc"] {
            signIn.authenticate = { _, _ in URL(string: back)! }
            do { _ = try await signIn.run(provider: "github", from: nil); XCTFail(back) } catch { XCTAssertEqual(error as? ToloServerSignIn.Failure, .refused, back) }
        }
    }

    func testABadCertificateIsAStop() {
        for code in [NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid] {
            XCTAssertEqual(ToloServerPage.problem(NSError(domain: NSURLErrorDomain, code: code)), .certificate)
        }
        XCTAssertNil(ToloServerPage.problem(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        guard case .unreachable = ToloServerPage.problem(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)) else { return XCTFail() }
    }

    // MARK: 辅助

    private func server(_ text: String) throws -> FakeServer { try FakeServer(text) }

    private func wait(_ what: String, until isDone: () -> Bool) async throws {
        for _ in 0..<200 where !isDone() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(isDone(), what)
    }

    /// 打开首页就算登录了的假服务器，记下收到的请求。
    private nonisolated final class FakeServer: @unchecked Sendable {
        private let lock = NSLock()
        private var state = (requests: [String](), bodies: [String: [String: String]]())
        private var server: TinyHTTPServer!
        var origin: URL { server.origin }
        var requests: [String] { lock.withLock { state.requests } }
        var bodies: [String: [String: String]] { lock.withLock { state.bodies } }

        init(_ text: String) throws {
            server = try TinyHTTPServer { [unowned self] request in
                lock.withLock {
                    state.requests.append(request.method + " " + request.path)
                    state.bodies[request.path] = try? JSONDecoder().decode([String: String].self, from: request.body)
                }
                switch request.path {
                case "/", "/login": return ("200 OK\r\nContent-Type: text/html\r\nSet-Cookie: tolo_session=\(text); Path=/; Max-Age=600; HttpOnly", "<p>\(text)</p>")
                case "/api/auth/native/start": return ("200 OK", #"{"url":"https://platform.example/authorize"}"#)
                case "/api/auth/native/exchange": return ("200 OK\r\nSet-Cookie: tolo_session=fresh; Path=/; HttpOnly", "{}")
                default: return ("200 OK\r\nAccess-Control-Allow-Origin: *\r\nContent-Type: text/plain; charset=utf-8", text)
                }
            }
        }

        func stop() { server.stop() }
    }
}
