import AppKit
import Observation
import WebKit

/// 一台服务器的网页。它是别人的页面：不装任何脚本接口，去哪由 `ToloServerRules` 定，证书不对就停，没有「仍然继续」。
@MainActor @Observable
final class ToloServerPage: NSObject {
    enum Problem: Equatable {
        case certificate, unreachable(String), leaves(String), signInFailed, linking
    }

    let server: ToloServers.Server
    private(set) var web: WKWebView?
    private(set) var isLoading = true
    /// 正在浏览器里登录。
    private(set) var isSigningIn = false
    var problem: Problem?
    /// 测试里不开真的浏览器。
    @ObservationIgnored var browserSignIn: ToloServerSignIn
    @ObservationIgnored private let servers: ToloServers
    @ObservationIgnored private let store: WKWebsiteDataStore

    init(server: ToloServers.Server, servers: ToloServers, store: WKWebsiteDataStore? = nil) {
        self.server = server
        self.servers = servers
        browserSignIn = ToloServerSignIn(origin: server.origin)
        self.store = store ?? WKWebsiteDataStore(forIdentifier: server.id)
        super.init()
    }

    func open() async {
        guard web == nil else { return }
        // 拦本机地址的规则没编成就不打开。
        guard let rules = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "tolo-server-\(server.id.uuidString)", encodedContentRuleList: ToloServerRules.contentRules(origin: server.origin)) else {
            problem = .unreachable("")
            isLoading = false
            return
        }
        guard web == nil else { return }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.userContentController.add(rules)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        self.web = web
        store.httpCookieStore.add(self)
        reload()
        await noteSignIn()
    }

    func reload() {
        problem = nil
        isLoading = true
        web?.load(URLRequest(url: server.origin.appending(path: "login"))) // 登录着的会自己进工作台；首页是产品介绍。
    }

    func close() {
        store.httpCookieStore.remove(self)
        web?.stopLoading()
        web?.navigationDelegate = nil
        web?.uiDelegate = nil
        web?.removeFromSuperview()
        web = nil
    }

    private func noteSignIn() async {
        let cookies = await store.httpCookieStore.allCookies()
        servers.setSignedIn(server.id, cookies.contains { $0.name == ToloServers.loginCookie && !$0.value.isEmpty })
    }

    /// 网页要去第三方平台登录：换成在浏览器里登，回来把登录放进这台服务器自己的那份数据。
    private func signIn(_ provider: String) {
        // 已经登录了还去，是在账号里关联第三方账号，那套接口不一样。
        guard servers.all.first(where: { $0.id == server.id })?.isSignedIn != true else { return problem = .linking }
        guard !isSigningIn else { return }
        isSigningIn = true
        Task {
            defer { isSigningIn = false }
            do {
                let cookie = try await browserSignIn.run(provider: provider, from: web?.window)
                guard web != nil else { return }
                await store.httpCookieStore.setCookie(cookie)
                reload()
            } catch ToloServerSignIn.Failure.cancelled {
                web?.reload() // 登录页还停在「正在跳转」。
            } catch {
                problem = .signInFailed
            }
        }
    }

    nonisolated static func problem(_ error: Error) -> Problem? {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return error.domain == "WebKitErrorDomain" ? nil : .unreachable(error.localizedDescription) } // 自己拦下的、变成下载的。
        switch error.code {
        case NSURLErrorCancelled: return nil
        case NSURLErrorSecureConnectionFailed ... NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected: return .certificate
        default: return .unreachable(error.localizedDescription)
        }
    }
}

extension ToloServerPage: WKHTTPCookieStoreObserver {
    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { Task { await noteSignIn() } }
}

extension ToloServerPage: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        // 没有目标框架的是要开新窗口，按整页算。
        let decision = ToloServerRules.decide(url, isMainFrame: action.targetFrame?.isMainFrame ?? true, isUserLink: action.navigationType == .linkActivated, origin: server.origin)
        if action.shouldPerformDownload, decision == .allow || url.scheme == "blob" || url.scheme == "data" { return .download }
        return follow(decision, url) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let isAttachment = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true
        return response.canShowMIMEType && !isAttachment ? .allow : .download
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { isLoading = false }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        if let found = Self.problem(error) { problem = found }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    /// 能在这里打开时为 true。
    private func follow(_ decision: ToloServerRules.Decision, _ url: URL) -> Bool {
        switch decision {
        case .allow: return true
        case .browser: NSWorkspace.shared.open(url)
        case .signIn(let provider): signIn(provider)
        case .blocked: problem = .leaves(url.host() ?? "")
        case .ignore: break
        }
        return false
    }
}

extension ToloServerPage: WKUIDelegate {
    /// 网页要开新窗口：自己的页面就在这里打开，别处的给浏览器。只有用户点了才会来（`javaScriptCanOpenWindowsAutomatically`）。
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = action.request.url, follow(ToloServerRules.decide(url, isMainFrame: true, isUserLink: true, origin: server.origin), url) else { return nil }
        if url.absoluteString != "about:blank" { webView.load(action.request) }
        return nil
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        guard let window = webView.window else { return nil }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async { _ = await ask(message, cancels: false) }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool { await ask(message, cancels: true) }

    private func ask(_ message: String, cancels: Bool) async -> Bool {
        guard let window = web?.window else { return false }
        let alert = NSAlert()
        alert.messageText = server.name // 谁说的要写清楚。
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "好"))
        if cancels { alert.addButton(withTitle: String(localized: "取消")) }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }
}

extension ToloServerPage: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let window = web?.window else { return nil }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return nil }
        try? FileManager.default.removeItem(at: url) // 面板里已经问过要不要替换；下载不肯写到已有的文件上。
        return url
    }
}
