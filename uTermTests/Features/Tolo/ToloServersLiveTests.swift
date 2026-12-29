import WebKit
import XCTest
@testable import uTerm

/// 对着一台真的 tolo 服务器走一遍。要设 `TOLO_SERVER_LIVE`（服务器地址，配了 OIDC，平台直接放行）；`TOLO_SERVER_BAD` 是证书不对的 https 地址。
@MainActor
final class ToloServersLiveTests: XCTestCase {
    func testSignInWorkAndSignOut() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["TOLO_SERVER_LIVE"], let origin = URL(string: address) else { throw XCTSkip("没设 TOLO_SERVER_LIVE") }
        let suite = "ToloServersLiveTests", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let servers = ToloServers(defaults: defaults), server = servers.add(origin), page = ToloServerPage(server: server, servers: servers)
        servers.pages[server.id] = page
        let window = NSWindow(contentRect: .init(x: 20_000, y: 0, width: 1180, height: 780), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        page.browserSignIn.authenticate = { url, _ in try await Follower().follow(url) }
        await page.open()
        let web = try XCTUnwrap(page.web)
        window.contentView = web
        window.orderFrontRegardless()

        try await wait("登录页") { try await self.text(web).count > 20 }
        try await picture(web, "login")
        XCTAssertFalse(servers.all[0].isSignedIn)

        // 和网页上的按钮做的一样：要来平台的地址，整页过去。
        let loaded = try await web.callAsyncJavaScript("""
        const r = await fetch('/api/auth/oauth/oidc/start', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' })
        const { url } = await r.json(); setTimeout(() => { location.href = url }, 0); return url
        """, contentWorld: .page) as? String
        XCTAssertNotNil(loaded)
        try await wait("登录成功") { servers.all.first?.isSignedIn == true && !page.isSigningIn }
        XCTAssertNil(page.problem)
        try await wait("进到工作区") { try await web.callAsyncJavaScript("return (await fetch('/api/auth/me')).status", contentWorld: .page) as? Int == 200 && web.url?.path() != "/login" && !page.isLoading }
        try await Task.sleep(for: .seconds(3))
        try await picture(web, "workspace")

        let kept = await WKWebsiteDataStore(forIdentifier: server.id).httpCookieStore.allCookies().first { $0.name == ToloServers.loginCookie }
        let cookie = try XCTUnwrap(kept)
        let before = try await status(origin, cookie)
        await servers.signOut(server.id)
        let after = try await status(origin, cookie)
        XCTAssertEqual([before, after], [200, 401], "旧的登录在服务器上也作废了")
        XCTAssertTrue(servers.all.isEmpty)
        try? await WKWebsiteDataStore.remove(forIdentifier: server.id)
    }

    func testABadCertificateIsNotOpened() async throws {
        guard let address = ProcessInfo.processInfo.environment["TOLO_SERVER_BAD"], let origin = URL(string: address) else { throw XCTSkip("没设 TOLO_SERVER_BAD") }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ToloServersLiveTests")), servers = ToloServers(defaults: defaults)
        defer { UserDefaults().removePersistentDomain(forName: "ToloServersLiveTests") }
        let page = ToloServerPage(server: servers.add(origin), servers: servers, store: .nonPersistent())
        await page.open()
        try await wait("说明证书有问题") { page.problem == .certificate }
        page.close()
    }

    private func status(_ origin: URL, _ cookie: HTTPCookie) async throws -> Int? {
        var request = URLRequest(url: origin.appending(path: "/api/auth/me"))
        request.httpShouldHandleCookies = false
        request.setValue("\(cookie.name)=\(cookie.value)", forHTTPHeaderField: "Cookie")
        return (try await URLSession(configuration: .ephemeral).data(for: request).1 as? HTTPURLResponse)?.statusCode
    }

    private func text(_ web: WKWebView) async throws -> String { try await web.evaluateJavaScript("document.body?.innerText ?? ''") as? String ?? "" }

    private func picture(_ web: WKWebView, _ name: String) async throws {
        let image = try await web.takeSnapshot(configuration: nil)
        guard let data = image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]) else { return }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.lifetime = .keepAlways
        add(attachment)
        let file = FileManager.default.temporaryDirectory.appending(path: "tolo-server-\(name).png")
        try data.write(to: file)
        print("PICTURE \(file.path)")
    }

    private func wait(_ what: String, until isDone: () async throws -> Bool) async throws {
        for _ in 0..<150 {
            if (try? await isDone()) == true { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("没有等到：" + what)
    }

    /// 顶替浏览器：跟着跳转走，到 `tolo://` 为止。
    private final class Follower: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private var last: URL?
        func follow(_ url: URL) async throws -> URL {
            _ = try? await URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil).data(from: url)
            return try XCTUnwrap(last)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            last = request.url
            completionHandler(request.url?.scheme == "tolo" ? nil : request)
        }
    }
}
