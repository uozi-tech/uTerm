import AppKit
import Observation
import UserNotifications
import WebKit

/// 起不来的原因，已经是给用户看的整句。
nonisolated struct ToloFailure: LocalizedError {
    let what: String
    var errorDescription: String? { what }
}

/// 这台 Mac 上内嵌的 Tolo（docs/tolo-embed.md）：网页、登录、通知。后台程序的起停在辅助程序里（`ToloLauncher`）。
@MainActor
@Observable
final class ToloHost: NSObject {
    enum Phase: Equatable { case opening, ready, stopped, failed(String) }

    /// 窗口关着时，后台那边怎么样。
    enum Presence {
        case running
        /// 没在跑，但有定时任务或聊天渠道开着：该拉起来。
        case wanted
        case absent

        init(_ report: ToloReport?, startsByItself: Bool) {
            self = report?.pid != nil ? .running : report?.startsByItself == true && startsByItself ? .wanted : .absent
        }
    }

    /// 和外面打交道的几样；测试换成假的。
    struct Environment {
        var connect: @MainActor () async throws -> ToloLogin.Server
        var presence: @MainActor () async -> Presence
        var leave: @MainActor () -> Void
        var stopBeforeQuit: @MainActor () -> Void
        var deliver: @MainActor (UNNotificationRequest) -> Void
        var store: WKWebsiteDataStore
        var isInUse: @MainActor (NSWindow?) -> Bool = { NSApp.isActive && $0?.isKeyWindow == true }
        var refreshDelay: Duration = .seconds(30)
        var checkInterval: Duration = .seconds(30)
        /// 有 SSH 主机接着。
        var isNeededElsewhere: @MainActor () -> Bool = { false }
        var windowOpened: @MainActor () -> Void = {}
        /// 用户选了原生界面，包里也带着。
        var prefersNative: @MainActor () -> Bool = { false }

        static var live: Environment {
            let client = LocalShellService.shared.client
            return Environment(connect: { try await client.openTolo() }, presence: { Presence(try? await client.toloStatus(), startsByItself: ToloDaemon.startsByItself) },
                               leave: { client.leaveTolo() }, stopBeforeQuit: { client.stopToloBeforeQuit() },
                               deliver: AgentChatNotifier.shared.deliver, store: .default(),
                               isNeededElsewhere: { ToloSSHHosts.shared.isInUse }, windowOpened: { ToloSSHHosts.shared.resume() },
                               prefersNative: { ToloNativeView.isPreferred })
        }
    }

    static let shared = ToloHost(environment: .live)
    /// 包里带着它才有入口。
    static let isBundled = Bundle.main.resourceURL.map { FileManager.default.isExecutableFile(atPath: $0.appending(path: "tolo/uterm-tolo").path) } ?? false
    /// 打开它的窗口（App 在 Scene 环境里装）。
    static var openWindow: (() -> Void)?

    private(set) var phase = Phase.opening
    /// 这扇窗口里是原生界面。窗口关了、换成网页了它也留着，没写完的都还在。
    private(set) var isNative = false
    /// 原生界面用不了、改用网页的原因。
    private(set) var nativeProblem: String?
    @ObservationIgnored let page: ToloPage
    @ObservationIgnored private(set) lazy var native = makeNative()
    @ObservationIgnored private var hasNative = false
    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private let login: ToloLogin
    @ObservationIgnored private var feed: ToloAttentionFeed?
    @ObservationIgnored private var isWindowOpen = false
    /// 最近几次启动，按密钥换没换认。
    @ObservationIgnored private var starts: [Date] = []
    @ObservationIgnored private var key = ""
    /// 后台、网页各是哪一份。
    @ObservationIgnored private var version: String?
    @ObservationIgnored private var pageVersion: String?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var checking: Task<Void, Never>?
    /// 五分钟里起了这么多次还不行就不接着起，等用户点。
    nonisolated static let startLimit = 4

    init(environment: Environment) {
        self.environment = environment
        weak var host: ToloHost?
        login = ToloLogin(cookies: environment.store.httpCookieStore) {
            guard let host else { throw CancellationError() }
            return try await host.connect()
        }
        page = ToloPage(make: { host?.makeWebView() ?? WKWebView() }, load: { await host?.load($0) })
        super.init()
        host = self
        feed = ToloAttentionFeed(login: login, reconnect: { await host?.reconnect() ?? .giveUp }) { host?.notify($0) }
    }

    // MARK: 窗口

    func windowOpened() {
        isWindowOpen = true
        if phase == .stopped { phase = .opening }
        (isNative, nativeProblem) = (environment.prefersNative(), nil)
        if hasNative, !isNative { native.close() } // 上次换成网页时留着的。
        if isNative || page.web != nil { retry() }
        environment.windowOpened()
        checking?.cancel()
        checking = Task { [weak self, interval = environment.checkInterval] in
            while (try? await Task.sleep(for: interval)) != nil { await self?.checkSupervisor() }
        }
    }

    /// 设置里换了界面：开着的窗口马上换。原来的那个留着，换回来时没写完的还在；网页照旧由 `ToloPage` 存好再释放。
    func interfaceChosen() {
        guard isWindowOpen else { return }
        let prefersNative = environment.prefersNative()
        guard prefersNative != isNative else { return }
        (isNative, nativeProblem) = (prefersNative, nil)
        guard phase != .stopped else { return }
        // 没加载过的网页，露出来时自己加载。
        if isNative || page.web != nil { retry() } else { phase = .opening }
    }

    /// `uterm-tolo` 单独被强制结束时，后端还在，网页察觉不到，但没有人再管它们的起停。再起一次，它会先收走留下的。
    private func checkSupervisor() async {
        guard phase == .ready, await environment.presence() != .running, phase == .ready else { return }
        _ = try? await login.signIn()
    }

    /// 没做完的照做，做完了照样通知；闲下来后台自己退出。
    func windowClosed() {
        isWindowOpen = false
        checking?.cancel()
        leaveIfUnused()
    }

    /// 窗口关着、也没有 SSH 主机接着：手上的事做完，后台自己退出。
    func leaveIfUnused() {
        if !isWindowOpen, !environment.isNeededElsewhere() { environment.leave() }
    }

    /// 再接一次。网页还在就不重新加载，没写完的留着；释放了的由 `ToloPage` 在露出来时加载。
    func retry() {
        starts = []
        if phase == .stopped { phase = .opening }
        if isNative { return showNative() }
        guard let web = page.web, let shown = web.url else { return page.reload() }
        Task {
            guard let origin = try? await login.signIn(), page.web === web else { return }
            phase = .ready
            feed?.start()
            // 端口被别的程序占了，换了地址。
            if shown.port != origin.port { web.load(URLRequest(url: address(origin))) }
        }
    }

    /// 窗口还没开时 `isNative` 还是上一次的。
    private var opensNative: Bool { isWindowOpen ? isNative : environment.prefersNative() }

    /// 各处「Code」的入口。`directory`：新会话开在哪，能对应到 Tolo 的项目才有用。
    func show(directory: String?) {
        Self.openWindow?()
        if let directory, opensNative { native.open(directory: directory) }
    }

    /// 点了通知。
    func show(session: String) {
        Self.openWindow?()
        if opensNative { native.open(session: session) } else { page.open(session: session) }
    }

    /// 有界面开着，退出前要等它存一下。
    var hasUnsaved: Bool { page.web != nil || hasNative && native.isStarted }
    func saveBeforeQuit() async {
        if hasNative { await native.save() }
        await page.save()
    }

    /// 用户选了「全部结束并退出」。没用过它就什么也不做。
    func stopBeforeQuit() {
        guard login.origin != nil else { return }
        environment.stopBeforeQuit()
    }

    // MARK: 连接

    /// uTerm 启动时：上次留下的还在跑就接着听，它要批准、做完了才有人知道；没在跑，但有定时任务或聊天渠道开着，就拉起来。
    func resume() async {
        if await reconnect() == .connected { feed?.start() }
    }

    private func reconnect() async -> ToloAttentionFeed.Reconnection {
        guard phase != .stopped else { return .giveUp }
        // 窗口开着：没在跑就拉起来，登录失效就再登；起不来时窗口里说明，不接着试。
        if isWindowOpen { return (try? await login.signIn()) == nil ? .giveUp : .connected }
        let presence = await environment.presence()
        guard presence != .absent else { return .missing }
        let signedIn = (try? await login.signIn()) != nil
        leaveIfUnused() // 只是听着，不让它因此留下。
        return signedIn ? .connected : presence == .wanted ? .giveUp : .missing
    }

    /// 用户要停下后台。之后谁都不再把它拉起来，直到点「启动」。
    func willStop() {
        phase = .stopped
        if hasNative { native.close() }
        feed?.stop()
    }

    private func connect() async throws -> ToloLogin.Server {
        guard phase != .stopped else { throw CancellationError() }
        starts.removeAll { $0.timeIntervalSinceNow < -300 }
        do {
            guard starts.count < Self.startLimit else { throw ToloFailure(what: String(localized: "Tolo 反复退出")) }
            let server = try await environment.connect()
            if server.key != key {
                key = server.key
                starts.append(Date())
            }
            if let shown = pageVersion, shown != server.version { refreshPage() }
            version = server.version
            return server
        } catch {
            fail(error)
            throw error
        }
    }

    /// 后台换成了新的一份，开着的网页还是旧的那一份：存好之后重新加载。用户正用着这扇窗口就等他离开。
    private func refreshPage() {
        guard refreshing == nil else { return }
        refreshing = Task {
            defer { refreshing = nil }
            while page.web != nil, pageVersion != version {
                if !environment.isInUse(page.window), case .released = await page.release(evenIfShown: true) { return page.reloadIfShown() }
                try? await Task.sleep(for: environment.refreshDelay)
            }
        }
    }

    private func fail(_ error: Error) {
        if phase != .stopped { phase = .failed(error.localizedDescription) }
    }

    private func load(_ web: WKWebView) async {
        guard phase != .stopped else { return }
        // 释放之后再来的那次不改：盖着的图还露在外面。
        if phase != .ready { phase = .opening }
        do {
            let origin = try await login.signIn()
            guard page.web === web else { return }
            web.load(URLRequest(url: address(origin)))
            pageVersion = version
            phase = .ready
            feed?.start()
        } catch { fail(error) }
    }

    // MARK: 原生界面

    private func makeNative() -> ToloNativeView {
        let view = ToloNativeView()
        hasNative = true
        view.signIn = { [weak self] in
            guard let self, (try? await self.login.signIn()) != nil else { return nil }
            return await self.login.cookieHeader()
        }
        view.onGiveUp = { [weak self] in self?.useWebPage(because: $0) }
        return view
    }

    private func showNative() {
        Task {
            if phase != .ready { phase = .opening }
            guard let origin = try? await login.signIn(), isNative, isWindowOpen else { return }
            native.show(.init(origin: origin, locale: Bundle.main.preferredLocalizations.first ?? "en"))
            phase = .ready
            feed?.start()
        }
    }

    /// 这扇窗口改用网页，用户的设置不动。
    private func useWebPage(because reason: String) {
        nativeProblem = reason
        isNative = false // 窗口换上网页，露出来时自己加载。
    }

    private func address(_ origin: URL) -> URL { origin.appending(path: "/workspace") }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = environment.store
        configuration.userContentController.addScriptMessageHandler(login, contentWorld: .page, name: "toloSession")
        let web = ToloWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = self
        web.uiDelegate = self
        return web
    }

    // MARK: 通知

    nonisolated static let sessionKey = "toloSession"

    private func notify(_ event: ToloAttentionFeed.Event) {
        if NSApp.isActive, (isNative ? native.window : page.window)?.isKeyWindow == true { return }
        let content = UNMutableNotificationContent()
        content.title = event.title
        let name = "Tolo"
        content.subtitle = switch event.kind {
        case .approval: String(localized: "要你确认", comment: "控制台通知：工具权限确认")
        case .finished: String(localized: "\(name) 做完了", comment: "Code 会话的通知：一轮做完；参数是 Claude Code / Codex")
        case .failed: String(localized: "\(name) 没有做完", comment: "Code 会话的通知：一轮出错停下；参数是 Claude Code / Codex")
        }
        content.sound = .default
        content.userInfo = [Self.sessionKey: event.session]
        // 同一个会话后来的顶掉先前的。
        environment.deliver(UNNotificationRequest(identifier: "tolo-\(event.session)", content: content, trigger: nil))
    }
}

// MARK: 浏览器本来会做的几件事

extension ToloHost: WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if action.shouldPerformDownload { return .download }
        // 整页只能是 Tolo 自己；别的网站交给浏览器。
        guard action.targetFrame?.isMainFrame == true, let url = action.request.url, let origin = login.origin,
              ["http", "https"].contains(url.scheme), url.host() != origin.host() || url.port != origin.port else { return .allow }
        NSWorkspace.shared.open(url)
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        response.canShowMIMEType ? .allow : .download
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        guard let window = page.window, await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return nil }
        // 用户在面板里已经同意替换；WebKit 遇到已有的文件会直接失败。
        try? FileManager.default.removeItem(at: url)
        return url
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        guard let window = page.window else { return nil }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, ["http", "https"].contains(url.scheme) { NSWorkspace.shared.open(url) }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { page.reload() }
}
