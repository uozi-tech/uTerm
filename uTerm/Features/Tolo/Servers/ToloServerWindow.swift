import SwiftUI
import UDesignKit
import WebKit

/// 填服务器地址的窗口（`server` 为空），或者一台服务器的网页。每台一扇。
nonisolated struct ToloServerWindowID: Codable, Hashable, Sendable {
    var server: UUID?
    /// 开窗口（App 在 Scene 环境里装）。
    @MainActor static var open: ((ToloServerWindowID) -> Void)?
}

struct ToloServerWindow: View {
    let id: ToloServerWindowID
    @State private var servers = ToloServers.shared
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        if let server = servers.all.first(where: { $0.id == id.server }) {
            ToloServerView(server: server, servers: servers)
        } else {
            RemoteFilesWindowFrame(title: String(localized: "登录 Tolo 服务器")) {
                ToloServerForm(servers: servers) { server in
                    ToloServerWindowID.open?(.init(server: server.id))
                    dismissWindow(value: id)
                }
            }
            // 退出登录后，那台的窗口跟着关。
            .onAppear { if id.server != nil { dismissWindow(value: id) } }
        }
    }
}

struct ToloServerForm: View {
    let servers: ToloServers
    let open: (ToloServers.Server) -> Void
    @State private var text = ""
    @State private var error: String?
    @State private var plain: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("会话、文件和设置在那台服务器上，和这台电脑上的 Tolo 互不相通。").font(.system(size: 12)).foregroundStyle(UD.text2).fixedSize(horizontal: false, vertical: true)
            UDTextField(label: String(localized: "服务器地址"), placeholder: "https://tolo.example.com", text: $text, errorMessage: error, autoFocus: true).onSubmit(submit)
            HStack(spacing: 8) {
                UDButton(title: String(localized: "打开"), action: submit)
                UDButton(title: String(localized: "官方平台"), style: .secondary) { open(servers.add(ToloServers.official)) }
            }
            if !servers.all.isEmpty {
                Divider()
                ForEach(servers.all) { server in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.name).font(.system(size: 13)).foregroundStyle(UD.text)
                            Text(server.isSignedIn ? String(localized: "已登录") : String(localized: "未登录")).font(.system(size: 11)).foregroundStyle(UD.text3)
                        }
                        Spacer()
                        UDButton(title: String(localized: "打开"), style: .secondary, height: 26) { open(server) }
                        UDButton(title: server.isSignedIn ? String(localized: "退出登录") : String(localized: "移除"), style: .secondary, height: 26) { Task { await servers.signOut(server.id) } }
                    }
                }
            }
        }
        .frame(width: 400)
        .onChange(of: text) { error = nil }
        .alert(String(localized: "这个地址没有加密"), isPresented: Binding(get: { plain != nil }, set: { if !$0 { plain = nil } }), presenting: plain) { origin in
            Button("仍然打开") { open(servers.add(origin)) }
            Button("取消", role: .cancel) {}
        } message: { origin in
            Text("同一个网络里的人能看到你的密码和会话内容：\(ToloServers.name(of: origin))")
        }
    }

    private func submit() {
        do {
            let origin = try ToloServers.address(text)
            if ToloServers.isPlain(origin) { plain = origin } else { open(servers.add(origin)) }
        } catch .needsHTTPS {
            error = String(localized: "要用 https:// 开头的地址。只有本机和局域网里的服务器能用 http。")
        } catch {
            self.error = String(localized: "地址不对")
        }
    }
}

private struct ToloServerView: View {
    let server: ToloServers.Server
    let servers: ToloServers
    @State private var page: ToloServerPage

    init(server: ToloServers.Server, servers: ToloServers) {
        (self.server, self.servers) = (server, servers)
        _page = State(initialValue: servers.pages[server.id] ?? ToloServerPage(server: server, servers: servers))
    }

    var body: some View {
        RemoteFilesWindowFrame(title: "Tolo — \(server.name)", badge: ToloServers.isPlain(server.origin) ? String(localized: "未加密") : nil) {
            ZStack {
                if let web = page.web { ToloServerSurface(web: web).opacity(page.problem == nil && !page.isSigningIn ? 1 : 0) }
                if let problem = page.problem {
                    RemoteMacStateView(systemImage: "exclamationmark.triangle", title: title(problem), detail: detail(problem)) { UDButton(title: String(localized: "重新加载")) { page.reload() } }
                } else if page.isSigningIn {
                    RemoteMacStateView(systemImage: "safari", title: String(localized: "请在浏览器里登录"), detail: String(localized: "登录后会回到这里。")) { EmptyView() }
                } else if page.isLoading {
                    UDIndeterminateBar().frame(width: 140)
                }
            }
        }
        .task {
            servers.pages[server.id] = page
            await page.open()
        }
        .onDisappear {
            page.close()
            if servers.pages[server.id] === page { servers.pages[server.id] = nil }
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

private struct ToloServerSurface: NSViewRepresentable {
    let web: WKWebView
    func makeNSView(context: Context) -> WKWebView { web }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
