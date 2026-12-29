import AppKit
import SwiftUI
import UDesignKit
import WebKit

/// 填服务器地址的窗口（`server` 为空），或者一台服务器的网页。每台一扇。
nonisolated struct ToloServerWindowID: Codable, Hashable, Sendable {
    var server: UUID?
    /// 开窗口（`AppController` 装）。
    @MainActor static var open: ((ToloServerWindowID) -> Void)?
}

struct ToloServerWindow: View {
    let id: ToloServerWindowID
    var servers: ToloServers = .shared
    @Environment(\.closeWindow) private var closeWindow

    var body: some View {
        AppKitHost { () -> NSView in
            if let server = servers.all.first(where: { $0.id == id.server }) { return ToloServerWindowPage(server: server, servers: servers, close: { closeWindow() }) }
            return ToloServerFormPage(servers: servers, isStale: id.server != nil, close: { closeWindow() })
        }
        .windowPageFrame(minWidth: 760, minHeight: 460)
    }
}

/// 填地址，或者从登录过的里挑一台。
final class ToloServerFormPage: WindowPage {
    private let servers: ToloServers
    /// 窗口要的那台已经退出了，不留着。
    private let isStale: Bool
    private let close: () -> Void
    private let address: UDTextFieldView
    private let problem = FormParts.problem()

    init(servers: ToloServers, isStale: Bool = false, close: @escaping () -> Void) {
        self.servers = servers
        self.isStale = isStale
        self.close = close
        address = UDTextFieldView(placeholder: "https://tolo.example.com")
        super.init()
        let title = String(localized: "登录 Tolo 服务器"), list = SlotView()
        address.onChange = { [weak self] _ in self.map { FormParts.show(nil, in: $0.problem) } }
        address.onSubmit = { [weak self] in self?.submit() }
        let buttons = UDDialogStack.row([
            UDButtonView(String(localized: "打开")) { [weak self] in self?.submit() },
            UDButtonView(String(localized: "官方平台"), style: .secondary) { [weak self] in self?.open(ToloServers.official) },
            UDDialogStack.spacer(),
        ], spacing: 8)
        let form = UDDialogStack.group([
            UDLabel(String(localized: "会话、文件和设置在那台服务器上，和这台电脑上的 Tolo 互不相通。"), style: .note, color: UDNSColor.text2, yieldsWidth: true),
            FormParts.field(String(localized: "服务器地址"), address), problem, buttons, list,
        ], spacing: 14)
        layOut(titleBar: Self.titleBar(title), content: CenteredView(form.pinned(width: 400)))
        wire([WorkspaceWindowChrome.ChromeView(background: WS.canvasNSColor)])
        bindTitle { title }
        observe(distinct: { servers.all }, apply: { [weak self] all in
            list.show(all.isEmpty ? nil : UDDialogStack.group([FillView.hairline()] + all.compactMap { self?.row($0) }, spacing: 12))
        })
    }

    private func row(_ server: ToloServers.Server) -> NSView {
        let names = UDDialogStack.group([UDLabel(server.name, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true),
                                         UDLabel(server.isSignedIn ? String(localized: "已登录") : String(localized: "未登录"), style: .label, color: UDNSColor.text3, lines: 1)], spacing: 2)
        return UDDialogStack.row([
            names, UDDialogStack.spacer(),
            UDButtonView(String(localized: "打开"), style: .secondary, height: 26) { [weak self] in self?.open(server.origin) },
            UDButtonView(server.isSignedIn ? String(localized: "退出登录") : String(localized: "移除"), style: .secondary, height: 26) { [servers] in Task { await servers.signOut(server.id) } },
        ], spacing: 8)
    }

    override func appeared() {
        if isStale { return DispatchQueue.main.async { [close] in close() } }
        address.focus()
    }

    private func submit() {
        do {
            let origin = try ToloServers.address(address.text)
            guard ToloServers.isPlain(origin) else { return open(origin) }
            confirm(String(localized: "这个地址没有加密"), String(localized: "同一个网络里的人能看到你的密码和会话内容：\(ToloServers.name(of: origin))"),
                    action: String(localized: "仍然打开"), destructive: true) { [weak self] in self?.open(origin) }
        } catch .needsHTTPS {
            FormParts.show(String(localized: "要用 https:// 开头的地址。只有本机和局域网里的服务器能用 http。"), in: problem)
        } catch {
            FormParts.show(String(localized: "地址不对"), in: problem)
        }
    }

    private func open(_ origin: URL) {
        ToloServerWindowID.open?(.init(server: servers.add(origin).id))
        close()
    }
}

/// 一台服务器的网页。退出登录后窗口跟着关。
final class ToloServerWindowPage: WindowPage {
    private enum Shown: Equatable { case page, loading, signingIn, problem(ToloServerPage.Problem) }

    private let server: ToloServers.Server
    private let servers: ToloServers
    private let page: ToloServerPage

    init(server: ToloServers.Server, servers: ToloServers, close: @escaping () -> Void) {
        self.server = server
        self.servers = servers
        page = servers.pages[server.id] ?? ToloServerPage(server: server, servers: servers)
        super.init()
        let title = "Tolo — \(server.name)", content = NSView(), web = PageSlot(), message = PageSlot(), page = page
        content.fill(with: web)
        content.fill(with: message)
        layOut(titleBar: Self.titleBar(title, badge: ToloServers.isPlain(server.origin) ? String(localized: "未加密") : nil), content: content)
        wire([WorkspaceWindowChrome.ChromeView(background: WS.canvasNSColor)])
        bindTitle { title }
        observe({ page.web }, apply: { web.show($0) })
        observe(distinct: { page.problem.map(Shown.problem) ?? (page.isSigningIn ? .signingIn : page.isLoading ? .loading : .page) }, apply: { [weak self] (shown: Shown) in
            // 出了问题、去浏览器登录时盖住网页；正在加载时照样露着。
            web.isHidden = shown != .page && shown != .loading
            message.isHidden = shown == .page
            message.show(self?.message(shown))
        })
        observe(changes: { servers.all.contains { $0.id == server.id } }, apply: { if !$0 { close() } })
    }

    override func appeared() {
        servers.pages[server.id] = page
        Task { [page] in await page.open() }
    }

    override func closed() {
        page.close()
        if servers.pages[server.id] === page { servers.pages[server.id] = nil }
    }

    private func message(_ shown: Shown) -> NSView? {
        switch shown {
        case .page: nil
        case .loading: CenteredView(UDIndeterminateBarView().pinned(width: 140))
        case .signingIn: StatusMessage.view(symbol: "safari", title: String(localized: "请在浏览器里登录"), detail: String(localized: "登录后会回到这里。"))
        case .problem(let problem):
            StatusMessage.view(symbol: "exclamationmark.triangle", title: title(problem), detail: detail(problem),
                               buttons: [UDButtonView(String(localized: "重新加载")) { [page] in page.reload() }])
        }
    }

    private func title(_ problem: ToloServerPage.Problem) -> String {
        switch problem {
        case .certificate: String(localized: "服务器的证书有问题，没有打开")
        case .unreachable: String(localized: "连不上服务器")
        case .leaves: String(localized: "页面要转到别的网站，已经拦下")
        case .signInFailed: String(localized: "没有登录成功")
        case .linking: String(localized: "这里不能关联第三方账号")
        }
    }

    private func detail(_ problem: ToloServerPage.Problem) -> String {
        switch problem {
        case .certificate: String(localized: "可能有人冒充这台服务器。请联系管理员换上有效的证书，再重新加载。")
        case .unreachable(let why): why
        case .leaves(let host): host
        case .signInFailed: String(localized: "服务器没有接受这次登录，可以重新加载后再试。")
        case .linking: String(localized: "请在浏览器里打开 \(server.name)，在那里关联。")
        }
    }
}
