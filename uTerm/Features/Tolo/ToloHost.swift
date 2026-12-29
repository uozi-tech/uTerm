import AppKit
import Observation
import UserNotifications

/// 起不来的原因，已经是给用户看的整句。
nonisolated struct ToloFailure: LocalizedError {
    let what: String
    var errorDescription: String? { what }
}

/// 这台 Mac 上内嵌的 Tolo（docs/tolo-embed.md）：界面、登录、通知。后台程序的起停在辅助程序里（`ToloLauncher`）。
@MainActor
@Observable
final class ToloHost: NSObject {
    enum Phase: Equatable {
        case opening, ready, stopped, failed(String)
        /// 后台好好的，界面起不来或者反复断开。
        case interfaceLost(String)
    }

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
        var checkInterval: Duration = .seconds(30)
        /// 有 SSH 主机接着。
        var isNeededElsewhere: @MainActor () -> Bool = { false }
        var windowOpened: @MainActor () -> Void = {}
        var prepare: @MainActor (ToloNativeView) -> Void = { $0.prepare() }
        var show: @MainActor (ToloNativeView, ToloNativeView.Start) -> Void = { $0.show($1) }
        /// 后台好了；换了一份时为 true。
        var ready: @MainActor (ToloNativeView, Bool) -> Void = { $0.serverReady(isNew: $1) }
        /// uTerm 启动后先把界面准备好：最近用过，用户也没有停过它。
        var warmsUp: @MainActor () async -> Bool = { false }

        static var live: Environment {
            let client = LocalShellService.shared.client
            return Environment(connect: { try await client.openTolo() }, presence: { Presence(try? await client.toloStatus(), startsByItself: ToloDaemon.startsByItself) },
                               leave: { client.leaveTolo() }, stopBeforeQuit: { client.stopToloBeforeQuit() },
                               deliver: AgentChatNotifier.shared.deliver,
                               isNeededElsewhere: { ToloSSHHosts.shared.isInUse },
                               windowOpened: {
                                   UserDefaults.standard.set(Date(), forKey: DefaultsKey.toloLastOpened)
                                   ToloSSHHosts.shared.resume()
                               },
                               warmsUp: {
                                   guard let last = UserDefaults.standard.object(forKey: DefaultsKey.toloLastOpened) as? Date, last.timeIntervalSinceNow > -warmUpDays * 86400 else { return false }
                                   return (try? await client.toloStatus())?.isStopped == false
                               })
        }
    }

    static let shared = ToloHost(environment: .live)
    /// 包里带着后台和界面才有入口。
    static let isBundled = ToloNativeView.isBundled
        && Bundle.main.resourceURL.map { FileManager.default.isExecutableFile(atPath: $0.appending(path: "tolo/uterm-tolo").path) } ?? false
    /// 后台自己的日志；在用户的主目录里，不在沙盒里。
    static var log: URL {
        SkillTarget.realHomeDirectoryURL.appending(path: "Library/Application Support/\(AppIdentity.base == AppIdentity.officialBase ? "uTerm" : AppIdentity.base)/tolo/uterm-tolo.log")
    }
    /// 打开它的窗口（App 在 Scene 环境里装）。
    static var openWindow: (() -> Void)?

    private(set) var phase = Phase.opening
    /// 窗口关了它也留着，没写完的都还在。
    @ObservationIgnored private(set) lazy var interface = makeInterface()
    @ObservationIgnored private var hasInterface = false
    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private let login: ToloLogin
    @ObservationIgnored private var feed: ToloAttentionFeed?
    @ObservationIgnored private var isWindowOpen = false
    /// 最近几次启动，按密钥换没换认。
    @ObservationIgnored private var starts: [Date] = []
    @ObservationIgnored private var key = ""
    /// 告诉过界面的是哪一次启动。
    @ObservationIgnored private var announced = ""
    @ObservationIgnored private var checking: Task<Void, Never>?
    /// 五分钟里起了这么多次还不行就不接着起，等用户点。
    nonisolated static let startLimit = 4

    init(environment: Environment) {
        self.environment = environment
        weak var host: ToloHost?
        login = ToloLogin {
            guard let host else { throw CancellationError() }
            return try await host.connect()
        }
        super.init()
        host = self
        feed = ToloAttentionFeed(login: login, reconnect: { await host?.reconnect() ?? .giveUp }) { host?.notify($0) }
    }

    // MARK: 窗口

    func windowOpened() {
        isWindowOpen = true
        if hasInterface { interface.isOpen = true }
        retry()
        environment.windowOpened()
        checking?.cancel()
        checking = Task { [weak self, interval = environment.checkInterval] in
            while (try? await Task.sleep(for: interval)) != nil { await self?.checkSupervisor() }
        }
    }

    /// `uterm-tolo` 单独被强制结束时，后端还在，界面察觉不到，但没有人再管它们的起停。再起一次，它会先收走留下的。
    private func checkSupervisor() async {
        guard phase == .ready, await environment.presence() != .running, phase == .ready else { return }
        _ = try? await signIn()
    }

    /// 没做完的照做，做完了照样通知；闲下来后台自己退出。
    func windowClosed() {
        isWindowOpen = false
        if hasInterface { interface.isOpen = false }
        checking?.cancel()
        leaveIfUnused()
    }

    /// 窗口关着、也没有 SSH 主机接着：手上的事做完，后台自己退出。
    func leaveIfUnused() {
        if !isWindowOpen, !environment.isNeededElsewhere() { environment.leave() }
    }

    /// 几天没开过就不提前准备。
    nonisolated static let warmUpDays = 7.0

    /// uTerm 启动后，用户还没开窗口：先把后台和界面起好，开的时候就在那里。后台照样闲置后自己退出，留下的只有界面。
    func warmUp() async {
        guard !isWindowOpen, phase != .stopped, !(hasInterface && interface.isStarted), await environment.warmsUp() else { return }
        guard let origin = try? await signIn(), !isWindowOpen, phase != .stopped else { return leaveIfUnused() }
        environment.show(interface, start(at: origin))
        phase = .ready
        leaveIfUnused()
    }

    private func start(at origin: URL) -> ToloNativeView.Start { .init(origin: origin, locale: Bundle.main.preferredLocalizations.first ?? "en") }

    /// 接上后台，把界面放出来。界面还在就不重来，没写完的留着。
    func retry() {
        starts = []
        if phase != .ready { phase = .opening }
        if isWindowOpen { environment.prepare(interface) }
        Task {
            do {
                let origin = try await signIn()
                guard isWindowOpen, phase != .stopped else { return }
                environment.show(interface, start(at: origin))
                phase = .ready
                feed?.start()
            } catch { fail(error) }
        }
    }

    /// 各处「Code」的入口。`directory`：新会话开在哪，能对应到 Tolo 的项目才有用。
    func show(directory: String?) {
        Self.openWindow?()
        if let directory { interface.open(directory: directory) }
    }

    /// 点了通知。
    func show(session: String) {
        Self.openWindow?()
        interface.open(session: session)
    }

    /// 有界面开着，退出前要等它存一下。
    var hasUnsaved: Bool { hasInterface && interface.isStarted }
    func saveBeforeQuit() async { if hasInterface { await interface.save() } }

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
        if isWindowOpen { return (try? await signIn()) == nil ? .giveUp : .connected }
        let presence = await environment.presence()
        guard presence != .absent else { return .missing }
        let signedIn = (try? await signIn()) != nil
        leaveIfUnused() // 只是听着，不让它因此留下。
        return signedIn ? .connected : presence == .wanted ? .giveUp : .missing
    }

    /// 用户要停下后台。之后谁都不再把它拉起来，直到点「启动」。
    func willStop() {
        phase = .stopped
        if hasInterface { interface.close() }
        feed?.stop()
    }

    /// 登录；后台是新起的，就叫开着的界面马上接上：窗口关着时后台闲置退出过，再打开就是这样。
    private func signIn() async throws -> URL {
        let origin = try await login.signIn()
        if hasInterface { environment.ready(interface, key != announced) }
        announced = key
        return origin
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
            return server
        } catch {
            fail(error)
            throw error
        }
    }

    private func fail(_ error: Error) {
        if hasInterface {
            if interface.isStarted { interface.serverReady(isNew: false) } else { interface.close() } // 先起好了、没用上的扩展不留着。
        }
        if phase != .stopped { phase = .failed(error.localizedDescription) }
    }

    private func makeInterface() -> ToloNativeView {
        let view = ToloNativeView()
        hasInterface = true
        view.isOpen = isWindowOpen
        view.signIn = { [weak self] in
            guard let self, (try? await self.login.signIn()) != nil else { return nil }
            return self.login.cookie
        }
        ToloServers.shared.onChange = { [weak view] in view?.showServers() }
        view.register = { await LocalShellService.shared.client.registerApp() }
        view.end = { await LocalShellService.shared.client.endToloInterface($0) }
        view.onGiveUp = { [weak self] in if self?.phase != .stopped { self?.phase = .interfaceLost($0) } }
        return view
    }

    // MARK: 通知

    nonisolated static let sessionKey = "toloSession"

    private func notify(_ event: ToloAttentionFeed.Event) {
        if NSApp.isActive, hasInterface, interface.window?.isKeyWindow == true { return }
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
