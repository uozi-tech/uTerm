import AppKit
import Foundation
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
        let app = NSApplication.shared
        let controller = AppController()
        let delegate = UTermLifecycleDelegate(controller: controller)
        app.delegate = delegate
        controller.installMainMenu(on: app)
        // `NSApplication` 只弱引用它，运行期间由这里持有。
        withExtendedLifetime(delegate) { app.run() }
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
    /// 单测里建的实例没有它。
    private let controller: AppController?
    /// 开窗口入口装好之前没有，Dock 菜单就没有自定义项。
    var dockMenu: DockMenuController?

    init(controller: AppController? = nil) {
        self.controller = controller
        super.init()
    }

    static var openWelcome: (() -> Void)?
    /// 本人重新打开了 uTerm（点 Dock、在访达里再开一次）。由 `AppController` 装好：补上让给远端的应用锁首验。
    static var onUserReopen: (@MainActor () -> Void)?
    /// 打开 `uterm://pair` 邀请链接（另一台 Mac 设置里拷出的）：交给「我的 Mac」窗口确认。由 `AppController` 装好，早于
    /// 冷启动带来的链接。
    static var openPairingLink: ((RemotePairingInvitation) -> Void)?
    /// 打开了设备组的入组邀请（`uterm://join`）：交给设备组、开设置的「远程控制」那一页确认。
    static var openGroupInvitation: ((RemoteGroupInvitation) -> Void)?
    /// 打开了 Provider 的添加链接（`uterm://provider`）：开欢迎窗口的「Provider」页确认、走授权。
    static var openProviderLink: ((ProviderEndpoint) -> Void)?
    private static let backgroundedWindows = BackgroundedWindows()

    /// 只认配对邀请、入组邀请与 Provider 链接，别的 `uterm://` 链接不处理。
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let endpoint = ProviderEndpoint.fromLink(url) {
                Self.showGUI()
                // 链接谁都能发：先让用户看清是哪台主机、经它走的画面与输入对方看得到，点了「添加」才开始授权
                // （`ProviderEnrollment.ask`）。
                Self.openProviderLink?(endpoint)
                continue
            }
            if let invitation = RemoteGroupInvitation(scanned: url.absoluteString) {
                Self.showGUI()
                Self.openGroupInvitation?(invitation)
                continue
            }
            guard let invitation = RemotePairingInvitation(scanned: url.absoluteString) else { continue }
            Self.showGUI()
            Self.openPairingLink?(invitation)
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        dockMenu?.makeMenu()
    }

    /// 开窗口的入口在这里就绪：经链接启动、系统恢复窗口都早于 `didFinishLaunching`。
    func applicationWillFinishLaunching(_ notification: Notification) {
        if BackgroundLaunchMode.shouldStartHidden {
            NSApp.setActivationPolicy(.accessory)
        }
        dockMenu = controller?.installWindows()
    }

    /// 后台唤起不开窗口，用户打开 uTerm 时再开；系统恢复了上次的窗口也不另开欢迎窗。
    func applicationDidFinishLaunching(_ notification: Notification) {
        // iCloud 靠静默推送告诉开着的 App 有改动，收到后系统自己去拉（iOS 端同，见 `MobileAppDelegate`）。不弹授权。
        if !BackgroundLaunchMode.isRunningInTestHost { NSApp.registerForRemoteNotifications() }
        if !BackgroundLaunchMode.shouldStartHidden, controller?.windows.isEmpty == true {
            Self.openWelcome?()
        }
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AppLogger.info("远程通知已注册，CloudKit 同步推送就绪", category: "sync")
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AppLogger.warn("远程通知注册失败，iCloud 只在启动和切回前台时同步：\(error.localizedDescription)", category: "sync")
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// 退出前依次问：运行中的终端怎么办（`TerminalQuitPolicy`）；编辑器里改了没存的文件（`EditorCloseGuard`）；
    /// 「打开」出去、还没传回服务器的文件（`ExternalEditCloseGuard`）。任何一步取消都不退出。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard TerminalQuitPolicy.shared.confirmQuit() else { return .terminateCancel }
        let reply = EditorCloseGuard.shouldTerminate(sender) { ExternalEditCloseGuard.shouldTerminate($0) }
        if reply == .terminateCancel { TerminalQuitPolicy.shared.quitCancelled() }
        // 内嵌的 Tolo 开着时，等它把没发出去的内容存好（最多两秒）。
        guard reply == .terminateNow, ToloHost.isBundled, ToloHost.shared.hasUnsaved else { return reply }
        Task {
            await ToloHost.shared.saveBeforeQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        precondition(BackgroundLaunchMode.reopenPresentation == .foreground)
        Self.onUserReopen?()
        Self.showGUI()
        // 已经处理完：返回 true 时 AppKit 还会走默认流程，可能再还原一个窗口。
        return false
    }

    /// 后台唤起的实例已经被要求露出界面（用户打开了 uTerm，或远控要用终端）。
    private(set) static var hasShownGUI = false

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

    static func showGUI() {
        CLIBorrowedWindowFocus.shared.cancel()
        revealForNewWindow()
        if let window = ReopenWindowPicker.pick(frontToBack: NSApp.orderedWindows) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openWelcome?()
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
