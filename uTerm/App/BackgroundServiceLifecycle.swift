import AppKit
import Foundation
import SwiftUI
import SwiftData

enum BackgroundLaunchMode {
    enum Presentation: Equatable { case background, foreground }

    static func presentation(arguments: [String]) -> Presentation {
        arguments.contains("--background") ? .background : .foreground
    }

    static func shouldStartHidden(arguments: [String]) -> Bool {
        presentation(arguments: arguments) == .background
    }

    static let reopenPresentation: Presentation = .foreground
    static var isRunningInTestHost: Bool { TestHostEnvironment.isActive }

    static let requestedByCLI = shouldStartHidden(arguments: ProcessInfo.processInfo.arguments)
    static var shouldStartHidden: Bool { requestedByCLI }

    /// `utermctl` 按需唤起时传 `--launch-source cli`（登录项传 `login-item`）。
    static let cliLaunchSource = "cli"

    static func launchSource(arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "--launch-source"),
              arguments.indices.contains(index + 1)
        else { return nil }
        return arguments[index + 1]
    }

    /// CLI 按需唤起由 app 自己把关，返回拒绝原因；nil 表示放行。
    ///
    /// 客户端本来会先读设置再决定唤不唤起，但 macOS 27 起没给完全磁盘访问权限的进程读不了
    /// 沙盒容器里的偏好 plist（`EPERM`）。读不到时客户端照样请求启动，由这里按用户设置决定
    /// 去留：「允许 CLI 按需启动」与「启用命令行接口」缺一不可，否则进程立刻退出，客户端靠
    /// `open -W` 看到它退出后报错。非 CLI 来源（手动打开、登录项）一律放行。
    static func cliLaunchRefusal(arguments: [String], defaults: UserDefaults) -> String? {
        guard launchSource(arguments: arguments) == cliLaunchSource else { return nil }
        guard defaults.object(forKey: BackgroundServiceSettings.Keys.allowOnDemandLaunch) as? Bool == true else {
            return "没有打开「允许 CLI 按需启动」（设置 › 命令行与技能）"
        }
        guard defaults.object(forKey: ControlSettings.Keys.enabled) as? Bool == true else {
            return "命令行接口未启用"
        }
        return nil
    }
}

@main
enum UTermEntryPoint {
    static func main() {
        if let refusal = BackgroundLaunchMode.cliLaunchRefusal(
            arguments: ProcessInfo.processInfo.arguments, defaults: .standard) {
            AppLogger.info("拒绝 CLI 按需启动：\(refusal)", category: "control")
            exit(0)
        }
        #if DEBUG
        if ToloSelfCheck.isAsked { return ToloSelfCheck.run() }
        #endif
        uTermApp.main()
    }
}

@MainActor
enum LaunchForwardingBootstrap {
    static func start(
        modelContainer: ModelContainer,
        model: GlobalForwardingModel,
        coordinator: ForwardingCoordinator,
        relay: HostKeyChallengeRelay
    ) {
        let context = modelContainer.mainContext
        let launchRules = ForwardingRuleStore(context: context).allRules().filter(\.launchAtAppStart)
        let profiles = (try? context.fetch(FetchDescriptor<ServerProfile>(
            sortBy: [SortDescriptor(\.sortOrder, order: .forward)]))) ?? []
        let items: [GlobalForwardingModel.LaunchItem] = profiles.flatMap { profile in
            launchRules
                .filter { $0.serverID == profile.id }
                .map { GlobalForwardingModel.LaunchItem(rule: $0.snapshot, server: profile) }
        }
        model.autoTriggerIfNeeded(
            items: items,
            coordinator: coordinator,
            relay: relay,
            container: context.container
        )
    }
}

/// 把 GUI 叫出来时，该让哪个窗口到最前。
///
/// 输入必须是 `NSApp.orderedWindows`：`NSApp.windows` 不保证顺序，实测欢迎窗常排第一。两个列表
/// 都留着已关闭和已隐藏的窗口，所以还要筛。有可见窗口就用最靠前的，全部最小化时才还原一个。
enum ReopenWindowPicker {
    static func pick(frontToBack windows: [NSWindow]) -> NSWindow? {
        let candidates = windows.filter { !($0 is NSPanel) }
        return candidates.first(where: \.isVisible) ?? candidates.first(where: \.isMiniaturized)
    }

    /// 后台唤起时窗口在视图出现之前就被藏起来了（`hideAll` 早于 SwiftUI 第一次布局），开窗入口因此一直没装上。
    /// 这时没有入口可调，只能把 SwiftUI 已经建好、藏着的窗口拿出来：它的视图一出现就会装上入口。
    static func pickHidden(_ windows: [NSWindow]) -> NSWindow? {
        windows.first { !($0 is NSPanel) && $0.styleMask.contains(.titled) }
    }
}

/// 转入后台时藏起来的窗口。`orderOut` 后的窗口和已关闭的窗口外观上分不开，只能自己记。
@MainActor
final class BackgroundedWindows: NSObject {
    private var windows: [NSWindow] = []

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: nil)
    }

    func hideAll() {
        windows = NSApp.orderedWindows.filter(\.isVisible) + windows
        NSApp.windows.forEach { $0.orderOut(nil) }
    }

    func restore() {
        windows.reversed().forEach { $0.orderFront(nil) }
        windows = []
    }

    /// 后台里会话结束也会关窗口，这种窗口不能再放出来。
    @objc private func windowWillClose(_ notification: Notification) {
        windows.removeAll { $0 === notification.object as AnyObject? }
    }
}

@MainActor
final class UTermLifecycleDelegate: NSObject, NSApplicationDelegate {
    /// 开窗入口要从 Scene 环境取，由 `uTermApp` 装好后注入；此前 Dock 菜单没有自定义项。
    var dockMenu: DockMenuController?
    /// 欢迎窗关掉后它的视图就卸载了，所以入口不能挂在欢迎窗自己身上。
    static var openWelcome: (() -> Void)?
    /// 本人重新打开了 uTerm（点 Dock、在访达里再开一次）。由 `uTermApp` 装好：补上让给远端的应用锁首验。
    static var onUserReopen: (@MainActor () -> Void)?
    /// 打开 `uterm://pair` 邀请链接（另一台 Mac 设置里拷出的）：交给「我的 Mac」窗口确认。由 `uTermApp` 装好；
    /// 冷启动时链接可能比它先到，先存着，装上时再交。
    static var openPairingLink: ((RemotePairingInvitation) -> Void)? {
        didSet {
            guard let openPairingLink, let pending = pendingPairingLink else { return }
            pendingPairingLink = nil
            openPairingLink(pending)
        }
    }
    private static var pendingPairingLink: RemotePairingInvitation?
    /// 打开了设备组的入组邀请（`uterm://join`）：交给设备组、开设置的「远程控制」那一页确认。冷启动时同样先存着。
    static var openGroupInvitation: ((RemoteGroupInvitation) -> Void)? {
        didSet {
            guard let openGroupInvitation, let pending = pendingGroupInvitation else { return }
            pendingGroupInvitation = nil
            openGroupInvitation(pending)
        }
    }
    private static var pendingGroupInvitation: RemoteGroupInvitation?
    /// 打开了 Provider 的添加链接（`uterm://provider`）：开欢迎窗口的「Provider」页确认、走授权。冷启动时同样先存着。
    static var openProviderLink: ((ProviderEndpoint) -> Void)? {
        didSet {
            guard let openProviderLink, let pending = pendingProviderLink else { return }
            pendingProviderLink = nil
            openProviderLink(pending)
        }
    }
    private static var pendingProviderLink: ProviderEndpoint?
    private static let backgroundedWindows = BackgroundedWindows()

    /// 在这里接住链接，SwiftUI 就不会为它另开一个窗口。只认配对邀请、入组邀请与 Provider 链接，别的 `uterm://` 链接不处理。
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let endpoint = ProviderEndpoint.fromLink(url) {
                Self.showGUI()
                // 链接谁都能发：先让用户看清是哪台主机、经它走的画面与输入对方看得到，点了「添加」才开始授权
                // （`ProviderEnrollment.ask`）。
                if let open = Self.openProviderLink {
                    open(endpoint)
                } else {
                    Self.pendingProviderLink = endpoint
                }
                continue
            }
            if let invitation = RemoteGroupInvitation(scanned: url.absoluteString) {
                Self.showGUI()
                if let open = Self.openGroupInvitation {
                    open(invitation)
                } else {
                    Self.pendingGroupInvitation = invitation
                }
                continue
            }
            guard let invitation = RemotePairingInvitation(scanned: url.absoluteString) else { continue }
            Self.showGUI()
            if let open = Self.openPairingLink {
                open(invitation)
            } else {
                Self.pendingPairingLink = invitation
            }
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        dockMenu?.makeMenu()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if BackgroundLaunchMode.shouldStartHidden {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard BackgroundLaunchMode.shouldStartHidden else { return }
        Self.backgroundedWindows.hideAll()
    }

    /// 退出前依次问：运行中的终端怎么办（`TerminalQuitPolicy`）；编辑器里改了没存的文件（`EditorCloseGuard`）；
    /// 「打开」出去、还没传回服务器的文件（`ExternalEditCloseGuard`）。任何一步取消都不退出。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard TerminalQuitPolicy.shared.confirmQuit() else { return .terminateCancel }
        let reply = EditorCloseGuard.shouldTerminate(sender) { ExternalEditCloseGuard.shouldTerminate($0) }
        if reply == .terminateCancel { TerminalQuitPolicy.shared.quitCancelled() }
        // 内嵌的 Tolo 开着网页时，等它把没发出去的内容存好（最多两秒）。
        guard reply == .terminateNow, ToloHost.isBundled, ToloHost.shared.page.web != nil else { return reply }
        Task {
            await ToloHost.shared.saveBeforeQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        precondition(BackgroundLaunchMode.reopenPresentation == .foreground)
        Self.onUserReopen?()
        // showGUI 处理完就返回 false：返回 true 时 AppKit 还会走默认流程，可能再还原一个窗口或多开一个。
        // 例外是一扇窗口都拿不出来（后台隐藏启动时 SwiftUI 不建初始窗口，开窗入口也就没装上）：这时让 AppKit
        // 走默认流程，SwiftUI 会开欢迎窗，它的视图出现时装上入口、接回终端。
        return Self.showGUI(handlingReopen: true) == .nothingToShow
    }

    /// 后台唤起的实例已经被要求露出界面（用户打开了 uTerm，或远控要用终端）。之后装好开窗入口时要接回终端。
    private(set) static var hasShownGUI = false

    enum GUIPresentation: Equatable {
        case shown
        /// 没有窗口可露出、也没有开窗入口。
        case nothingToShow
    }

    /// 把界面露出来，接着由调用方自己开窗口 / 送标签。和 `showGUI` 的区别：不挑窗口带到前台，一扇可见窗口都没有时
    /// 也不开欢迎窗口——调用方马上要开的那扇就是。
    static func revealForNewWindow() {
        hasShownGUI = true
        LocalShellRestorer.shared.restoreIfNeeded()
        SSHSessionRestorer.shared.restoreIfNeeded()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        backgroundedWindows.restore()
    }

    @discardableResult
    static func showGUI(handlingReopen: Bool = false) -> GUIPresentation {
        CLIBorrowedWindowFocus.shared.cancel()
        revealForNewWindow()
        if let window = ReopenWindowPicker.pick(frontToBack: NSApp.orderedWindows) {
            window.makeKeyAndOrderFront(nil)
        } else if let openWelcome {
            openWelcome()
        } else if let hidden = ReopenWindowPicker.pickHidden(NSApp.windows) {
            hidden.makeKeyAndOrderFront(nil)
        } else {
            // 一扇窗口都没有：不在 reopen 里的话，请 LaunchServices 给自己发一次 reopen，走上面那条默认流程。
            if !handlingReopen { requestReopen() }
            return .nothingToShow
        }
        return .shown
    }

    /// 让系统按「用户又打开了 uTerm」给这个实例发一次 reopen（不会另起一个实例）。
    private static func requestReopen() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            if let error {
                AppLogger.info("请系统重新打开 uTerm 失败：\(error.localizedDescription)", category: "app")
            }
        }
    }

    static func moveToBackground() {
        CLIBorrowedWindowFocus.shared.cancel()
        backgroundedWindows.hideAll()
        NSApp.setActivationPolicy(.accessory)
    }

    static func quitCompletely() {
        NSApp.terminate(nil)
    }
}

/// 命令行 `terminal-open` 临时借用前台焦点的协调器。
///
/// 痛点：`utermctl terminal open` 从别的 App（编辑器、终端、浏览器）唤起窗口让用户输入密码或确认后，
/// 用户关掉这扇窗口时：
/// 1. 不能在开窗时把后台藏着的欢迎窗 / 旧会话窗口一并 `orderFront`，也不能先激活 App 再建窗口（那样会把已有的 uTerm 窗口先带到最前）；
/// 2. 关掉这扇 CLI 窗口时，不能让 AppKit 在 uTerm 内部自动挑下一扇窗口（如欢迎窗、Code 窗）顶上来挡住原先最上层的窗口，
///    而是要把焦点交还给唤起前的外部 App（若此前是 `.accessory` 且已无其它可见窗口，则一并退回 `.accessory`）。
///
/// 如果用户在这扇窗口开着期间主动点了 uTerm 的**其它**普通窗口（不含本窗口的确认 sheet 和浮动 `NSPanel`），
/// 说明用户已经留在了 uTerm 里操作，此时取消借用，关窗按常规流程走。
@MainActor
final class CLIBorrowedWindowFocus: NSObject {
    static let shared = CLIBorrowedWindowFocus()

    struct RunningAppTarget: Equatable {
        let pid: pid_t
        let isTerminated: () -> Bool
        let yieldAndActivate: @MainActor () -> Void

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.pid == rhs.pid }
    }

    struct Environment {
        var myPID: pid_t
        var isAppActive: @MainActor () -> Bool
        var currentExternalApp: @MainActor () -> RunningAppTarget?
        var activationPolicy: @MainActor () -> NSApplication.ActivationPolicy
        var setActivationPolicy: @MainActor (NSApplication.ActivationPolicy) -> Void
        var activateSelf: @MainActor () -> Void
        var deactivateSelf: @MainActor () -> Void
        var activateExternal: @MainActor (RunningAppTarget) -> Void
        var visibleRegularWindows: @MainActor () -> [NSWindow]
        var now: () -> ContinuousClock.Instant
    }

    private struct WeakWindow {
        weak var window: NSWindow?
    }

    private struct BorrowSession {
        var targetApp: RunningAppTarget?
        var wasAccessory: Bool
        var pendingSince: [UUID: ContinuousClock.Instant]
        var attachedWindows: [UUID: WeakWindow]
    }

    static let pendingAttachTimeout: Duration = .seconds(5)

    private var env: Environment
    private let notificationCenter: NotificationCenter
    private var workspaceObserver: NSObjectProtocol?
    private weak var lastRegularExternalApp: NSRunningApplication?
    private var session: BorrowSession?

    var hasActiveBorrow: Bool { session != nil }

    init(
        environment: Environment? = nil,
        notificationCenter: NotificationCenter = .default,
        observeWorkspace: Bool = true
    ) {
        self.notificationCenter = notificationCenter
        self.env = environment ?? Environment(
            myPID: ProcessInfo.processInfo.processIdentifier,
            isAppActive: { NSApp.isActive },
            currentExternalApp: { nil },
            activationPolicy: { NSApp.activationPolicy() },
            setActivationPolicy: { NSApp.setActivationPolicy($0) },
            activateSelf: { NSApp.activate(ignoringOtherApps: true) },
            deactivateSelf: { NSApp.deactivate() },
            activateExternal: { $0.yieldAndActivate() },
            visibleRegularWindows: { NSApp.windows.filter { $0.isVisible && !($0 is NSPanel) } },
            now: { ContinuousClock.now }
        )
        super.init()
        if environment == nil {
            self.env.currentExternalApp = { [weak self] in self?.resolveLiveExternalApp() }
        }
        installObservers(observeWorkspace: observeWorkspace)
    }

    isolated deinit {
        notificationCenter.removeObserver(self)
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    func beginWindow(windowID: UUID) {
        pruneSession()
        if !env.isAppActive() {
            let external = env.currentExternalApp()
            if session == nil {
                session = BorrowSession(
                    targetApp: external,
                    wasAccessory: env.activationPolicy() != .regular,
                    pendingSince: [windowID: env.now()],
                    attachedWindows: [:]
                )
            } else {
                if let external { session?.targetApp = external }
                session?.pendingSince[windowID] = env.now()
            }
            if env.activationPolicy() != .regular {
                env.setActivationPolicy(.regular)
            }
        } else if session != nil {
            session?.pendingSince[windowID] = env.now()
        }
    }

    func attach(window: NSWindow, windowID: UUID) {
        guard session != nil else { return }
        guard session?.pendingSince[windowID] != nil || session?.attachedWindows[windowID] != nil else { return }
        if session?.attachedWindows[windowID]?.window === window { return }
        session?.pendingSince.removeValue(forKey: windowID)
        session?.attachedWindows[windowID] = WeakWindow(window: window)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeMain()
        window.makeKeyAndOrderFront(nil)
        env.activateSelf()
    }

    func noteExternalRegularAppActivated(_ target: RunningAppTarget) {
        if session != nil {
            session?.targetApp = target
        }
    }

    func cancel() {
        session = nil
    }

    // MARK: - 观察与收尾

    private func installObservers(observeWorkspace: Bool) {
        notificationCenter.addObserver(
            self, selector: #selector(handleWindowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification, object: nil)
        notificationCenter.addObserver(
            self, selector: #selector(handleWindowWillClose(_:)),
            name: NSWindow.willCloseNotification, object: nil)
        guard observeWorkspace else { return }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, let pid, pid != self.env.myPID,
                      let app = NSRunningApplication(processIdentifier: pid),
                      !app.isTerminated,
                      app.activationPolicy == .regular else { return }
                self.lastRegularExternalApp = app
                self.noteExternalRegularAppActivated(Self.makeTarget(app))
            }
        }
    }

    @objc private func handleWindowDidBecomeKey(_ note: Notification) {
        guard let current = session, let keyWindow = note.object as? NSWindow else { return }
        if keyWindow is NSPanel { return }
        if current.attachedWindows.values.contains(where: { $0.window === keyWindow || $0.window === keyWindow.sheetParent }) {
            return
        }
        let now = env.now()
        if current.pendingSince.values.contains(where: { now - $0 < Self.pendingAttachTimeout }) {
            return
        }
        cancel()
    }

    @objc private func handleWindowWillClose(_ note: Notification) {
        guard let closingWindow = note.object as? NSWindow, var current = session else { return }
        guard let matchedID = current.attachedWindows.first(where: { $0.value.window === closingWindow })?.key else {
            return
        }
        current.attachedWindows.removeValue(forKey: matchedID)
        current.pendingSince.removeValue(forKey: matchedID)
        prune(&current)
        if !current.attachedWindows.isEmpty || !current.pendingSince.isEmpty {
            session = current
            return
        }
        session = nil
        if env.isAppActive() {
            let target = (current.targetApp.flatMap { !$0.isTerminated() ? $0 : nil }) ?? env.currentExternalApp()
            if let target {
                env.activateExternal(target)
            }
            env.deactivateSelf()
        }
        if current.wasAccessory, !env.visibleRegularWindows().contains(where: { $0 !== closingWindow }) {
            let env = self.env
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard self?.session == nil, env.visibleRegularWindows().isEmpty else { return }
                    env.setActivationPolicy(.accessory)
                }
            }
        }
    }

    private func pruneSession() {
        guard var current = session else { return }
        prune(&current)
        if current.attachedWindows.isEmpty && current.pendingSince.isEmpty {
            session = nil
        } else {
            session = current
        }
    }

    private func prune(_ current: inout BorrowSession) {
        let now = env.now()
        current.attachedWindows = current.attachedWindows.filter { entry in
            guard let window = entry.value.window else { return false }
            return window.isVisible
        }
        current.pendingSince = current.pendingSince.filter { now - $0.value < Self.pendingAttachTimeout }
    }

    private func resolveLiveExternalApp() -> RunningAppTarget? {
        let myPID = env.myPID
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.processIdentifier != myPID, !front.isTerminated, front.activationPolicy == .regular {
            return Self.makeTarget(front)
        }
        if let last = lastRegularExternalApp, !last.isTerminated {
            return Self.makeTarget(last)
        }
        if let topmost = Self.topmostOnScreenExternalRegularApp(excludingPID: myPID) {
            return topmost
        }
        if let front, front.processIdentifier != myPID, !front.isTerminated {
            return Self.makeTarget(front)
        }
        return nil
    }

    private static func makeTarget(_ app: NSRunningApplication) -> RunningAppTarget {
        RunningAppTarget(
            pid: app.processIdentifier,
            isTerminated: { app.isTerminated },
            yieldAndActivate: {
                NSApp.yieldActivation(to: app)
                _ = app.activate(from: .current, options: [])
            }
        )
    }

    private static func topmostOnScreenExternalRegularApp(excludingPID myPID: pid_t) -> RunningAppTarget? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  pid != myPID,
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated,
                  app.activationPolicy == .regular else { continue }
            return makeTarget(app)
        }
        return nil
    }
}

/// 挂在 `TerminalWindowID` Scene 外层（应用锁之外）：窗口建好即通知 `CLIBorrowedWindowFocus` 只把这扇窗口带到最前并登记关窗收尾。
struct CLIBorrowedWindowProbe: NSViewRepresentable {
    let windowID: UUID?

    func makeNSView(context: Context) -> ProbeView { ProbeView(windowID: windowID) }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.windowID = windowID
        nsView.attachIfNeeded()
    }

    final class ProbeView: NSView {
        var windowID: UUID?

        init(windowID: UUID?) {
            self.windowID = windowID
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard let window, let windowID else { return }
            CLIBorrowedWindowFocus.shared.attach(window: window, windowID: windowID)
        }
    }
}

struct BackgroundLifecycleCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .appTermination) {
            Button("转入后台") { UTermLifecycleDelegate.moveToBackground() }
            Divider()
            Button("完全退出 uTerm") { UTermLifecycleDelegate.quitCompletely() }
                .keyboardShortcut("q", modifiers: .command)
        }
    }
}
