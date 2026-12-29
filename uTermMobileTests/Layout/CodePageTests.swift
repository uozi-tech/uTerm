import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 底部标签栏里的 Code 页（`CodeScreen`）：挂在和 App 同一个外壳里（`MobileTabShellLayer` + `WorkspaceLayer`），
/// 核入口改道、默认打开上次的设备、键盘归属、窄屏进详情时让开标签栏、外壳重建不丢、删主机关掉它的 Code。
/// 记录读假的数据源，终端接假传输，不连任何真主机。
@MainActor
final class CodePageTests: XCTestCase {

    private static let prompt = MobileFakeTerminalScript.transcript("% \u{1B}[?2004h")

    private var container: ModelContainer!
    private var host: ServerProfile!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        container = try MobileFixtures.modelContainer(seed: .smoke)
        host = try XCTUnwrap(MobileFixtures.firstServer(in: container))
        let suite = "CodePageTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    }

    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    // MARK: - 夹具

    /// 一台主机的 Code，列表读出来了；`reading` 时右边看着 Codex 那份记录。
    private func code(reading: Bool = false) async throws -> ClaudeHistoryTab {
        let code = MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source())
        addTeardownBlock { @MainActor in code.close() }
        code.start()
        let settled = await MobileFakeClaudeHistory.settle(code)
        XCTAssertTrue(settled)
        if reading { code.select(try XCTUnwrap(code.connection.history?.visibleFiles.first { $0.tool == .codex })) }
        return code
    }

    /// 配对的 Mac 的 Code，右边露着控制台的终端。
    private func codeShowingATerminal() async throws -> (ClaudeHistoryTab, TermTab) {
        let shell = UUID()
        let (code, _, _) = await consoleCode(terminal: shell)
        let term = await terminal()
        code.consoleTerminal = (try XCTUnwrap(code.selectedConsoleID), shell, term)
        return (code, term)
    }

    private func terminal() async -> TermTab {
        let (term, _) = MobileFakeTerminal.tab(host: host, Self.prompt)
        term.controller.start(profile: host, container: container, relay: HostKeyChallengeRelay())
        addTeardownBlock { @MainActor in term.controller.close() }
        _ = await MobileFakeTerminal.waitUntilConnected(term.controller)
        return term
    }

    /// 和 App 同一个外壳（不含根视图上的链接处理）。
    private func mountShell(_ store: MobileStore, _ workspace: MobileWorkspace,
                            size: CGSize = CGSize(width: 402, height: 874),
                            directory: RemoteMacDirectory? = nil) -> UIHostingController<some View> {
        let (_, host) = MobileProbeWindow.make(size: size, rootView: shell(store, workspace, directory: directory))
        return host
    }

    private func shell(_ store: MobileStore, _ workspace: MobileWorkspace, directory: RemoteMacDirectory? = nil) -> some View {
        ZStack {
            MobileTabShellLayer()
            WorkspaceLayer()
        }
        .environment(store)
        .environment(workspace)
        .environment(HostKeyChallengeRelay())
        .environment(TerminalActivityCenter())
        .environment(LANSyncCoordinator(role: .receiver, preferences: SharedPreferencesSync(),
                                        dataStore: LANSyncDataStore(container: container)))
        .environment(directory ?? RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                                                     defaults: defaults))
        .environment(CloudKitSyncMonitor())
        .modelContainer(container)
        .defaultAppStorage(defaults)
        .environment(\.mAccent, M.accentInk)
    }

    /// 外壳里的第一个这种控制器（沿子控制器往下找）。
    private func controller<T: UIViewController>(_ type: T.Type, in root: UIViewController) -> T? {
        var queue = [root]
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if let found = next as? T { return found }
            queue += next.children
        }
        return nil
    }

    private func tabBarController(in root: UIViewController) -> UITabBarController? {
        controller(UITabBarController.self, in: root)
    }

    /// Code 页导航栏此刻的标题（一台都没开着是「Code」，开了主机是主机名）。
    private func codeTitle(in root: UIViewController) -> String? {
        guard let tabs = tabBarController(in: root) else { return nil }
        return controller(UINavigationController.self, in: tabs.selectedViewController ?? tabs)?
            .navigationBar.topItem?.title
    }

    /// Code 页此刻是整页的选主机列表（它能滚，空的那一页没有滚动视图）。
    private func showsHostList(in root: UIViewController) -> Bool {
        guard let page = tabBarController(in: root)?.selectedViewController?.view else { return false }
        func scrolls(_ view: UIView) -> Bool { view is UIScrollView || view.subviews.contains(where: scrolls) }
        return scrolls(page)
    }

    /// 标签栏露着（没收起、在屏上）。
    private func tabBarShown(_ tabs: UITabBarController) -> Bool {
        !tabs.isTabBarHidden && !tabs.tabBar.isHidden && tabs.tabBar.alpha > 0.01
            && tabs.tabBar.frame.minY < tabs.view.bounds.maxY - 1
    }

    // MARK: - 控制台

    /// 外层（App 的根）此刻的前后台，用例里能改。
    @MainActor @Observable
    final class PhaseStage { var phase: ScenePhase = .active }

    private struct Phased<Content: View>: View {
        let stage: PhaseStage
        let content: Content
        var body: some View { content.environment(\.scenePhase, stage.phase) }
    }

    /// 配对的 Mac 上看着一个控制台的 Code；Mac 是假的，记下来取了几次聊天。
    private func consoleCode(terminal: UUID? = nil, runs: [RemoteConsoleInfo.Run]? = nil, items: [ConsoleChatItem] = [ConsoleChatItem(role: .claude, kind: .message, text: "在")]) async -> (code: ClaudeHistoryTab, chat: ConsoleRemoteChat, requests: () -> Int) {
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        client.adoptFeaturesForTesting([RemoteFeature.consoles])
        let console = UUID()
        client.receiveConsoles(.init(consoles: [RemoteConsoleInfo(
            id: console, name: "nginx-ui", directory: "/srv/nginx-ui", state: "running", connected: true,
            revision: 1, waiting: 0, lastActivity: nil, attention: nil, runs: runs, terminal: terminal)]))
        let tree = MobileFakeClaudeTree(home: MobileClaudeFixture.home, files: [])
        let code = ClaudeHistoryTab(host: client.filesTabHost, connection: AgentHistoryConnection(
            preferredDirectory: nil, tools: AgentHistoryTool.allCases, followsCurrentProject: false) { _ in tree },
                                    remoteMac: client)
        addTeardownBlock { @MainActor in code.close() }
        await code.connection.open()
        await MobileFakeClaudeHistory.settle(code)
        var count = 0
        let chat = ConsoleRemoteChat(consoleID: console) { request in
            count += 1
            return RemoteConsoleReply(requestID: request.requestID, revision: 1,
                                      items: items, reset: true)
        }
        code.consoleChats[console] = chat
        code.selectConsole(console)
        return (code, chat, { count })
    }

    /// 在 Code 页里打开控制台：App 在前台就去取聊天；从后台回来、先在后台挂上的也一样。
    /// 2026-12-20 用户报：一直停在转圈。
    func testConsoleOnTheCodePageLoadsItsChat() async throws {
        for startsInBackground in [true, false] {
            let (code, chat, requests) = await consoleCode()
            let store = MobileStore()
            store.tab = .code
            let workspace = MobileWorkspace()
            workspace.openHistory(code)
            let stage = PhaseStage()
            if startsInBackground { stage.phase = .background }
            let (window, _) = MobileProbeWindow.make(size: CGSize(width: 951, height: 669),
                                                     rootView: Phased(stage: stage, content: shell(store, workspace)))
            try await Task.sleep(for: .milliseconds(600))
            if startsInBackground {
                XCTAssertEqual(requests(), 0, "在后台不取")
                stage.phase = .inactive
                try await Task.sleep(for: .milliseconds(100))
                stage.phase = .active
            }
            for _ in 0 ..< 60 where chat.isLoading { try await Task.sleep(for: .milliseconds(50)) }
            print("[code-console] background-first \(startsInBackground) requests \(requests()) loading \(chat.isLoading)")
            XCTAssertFalse(chat.isLoading, "先在后台 \(startsInBackground)：取回来就不再转圈")
            XCTAssertGreaterThan(requests(), 0)
            window.isHidden = true
        }
    }

    /// bot 一轮结束了还有后台的活：列在输入框上面，点标题收起来就矮一截。`UTERM_STYLE_SHOTS_DIR` 存图。
    func testConsoleListsWhatStillRuns() async throws {
        try enableAccessibilityElements()
        let start = Date().addingTimeInterval(-85)
        let runs = [RemoteConsoleInfo.Run(id: "a", name: "查登录接口的 500", step: "运行测试 integration", isWaiting: false, startedAt: start),
                    RemoteConsoleInfo.Run(id: "b", name: "给证书签发加测试", step: "运行命令 git push", isWaiting: true, startedAt: start, approval: "q")]
        let shots = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"].map { URL(fileURLWithPath: $0) }
        for (name, runs) in [("none", nil), ("runs", runs)] {
            let (code, chat, _) = await consoleCode(runs: runs)
            let store = MobileStore(), workspace = MobileWorkspace()
            store.tab = .code
            workspace.openHistory(code)
            let (window, _) = MobileProbeWindow.make(size: CGSize(width: 402, height: 874), placement: .visibleOnScreen, rootView: Phased(stage: PhaseStage(), content: shell(store, workspace)))
            defer { window.isHidden = true }
            for _ in 0 ..< 60 where chat.isLoading { try await Task.sleep(for: .milliseconds(50)) }
            for style in [UIUserInterfaceStyle.light, .dark] {
                window.overrideUserInterfaceStyle = style
                try await Task.sleep(for: .milliseconds(1_000))
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                if let shots { try image.pngData()?.write(to: shots.appendingPathComponent("bot-\(name)-\(style == .dark ? "dark" : "light").png")) }
            }
            let labels = accessibilityLabels(in: window)
            XCTAssertEqual(labels.contains { $0.contains("查登录接口的 500") }, runs != nil, "\(labels)")
        }
    }

    /// SwiftUI 只在有读屏或自动化在用时才建朗读元素，模拟器里默认没有：按界面测试的办法打开。
    private func enableAccessibilityElements() throws {
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let symbol = try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled"))
        unsafeBitCast(symbol, to: (@convention(c) (Int32) -> Void).self)(1)
    }

    private func accessibilityLabels(in root: NSObject, depth: Int = 0) -> [String] {
        guard depth < 60 else { return [] }
        let children = (root.accessibilityElements as? [NSObject] ?? []) + ((root as? UIView)?.subviews ?? [])
        return [root.accessibilityLabel].compactMap(\.self) + children.flatMap { accessibilityLabels(in: $0, depth: depth + 1) }
    }

    @MainActor @Observable
    final class OuterEnvironment {
        var phase = ScenePhase.inactive
        var text = DynamicTypeSize.large
        var width = UserInterfaceSizeClass.compact
        var chrome = MChromeGeometry()
    }

    private struct OuterRoot<Content: View>: View {
        let outer: OuterEnvironment
        let content: Content
        var body: some View {
            content.environment(\.scenePhase, outer.phase).environment(\.dynamicTypeSize, outer.text)
                .environment(\.horizontalSizeClass, outer.width).environment(\.mChrome, outer.chrome)
        }
    }

    /// 外层环境里运行中会变的几样，一变就到标签页和工作区两层里面（两层都放在自己的 UIKit 宿主里）。
    func testEnvironmentChangesReachBothLayers() async throws {
        let outer = OuterEnvironment(), store = MobileStore()
        let (_, root) = MobileProbeWindow.make(size: CGSize(width: 402, height: 874),
                                               rootView: OuterRoot(outer: outer, content: shell(store, MobileWorkspace())))
        try await Task.sleep(for: .milliseconds(400))
        let tabs = try XCTUnwrap(controller(MobileTabShellController.self, in: root))
        let workspace = try XCTUnwrap(controller(WorkspaceSlideController.self, in: root))
        // 一次只变一样：一起变的话，传得进去的会带着传不进去的一起更新，看不出来。
        func check(_ name: String, _ change: () -> Void, _ arrived: (EnvironmentValues) -> Bool) async throws {
            change()
            try await Task.sleep(for: .milliseconds(200))
            let inTabs = arrived(tabs.hosting.rootView.environment), inWorkspace = arrived(workspace.hosting.rootView.environment)
            print("[code-env] \(name) 标签页 \(inTabs) 工作区 \(inWorkspace)")
            XCTAssertTrue(inTabs, "\(name) 没到标签页")
            XCTAssertTrue(inWorkspace, "\(name) 没到工作区")
        }
        try await check("前台", { outer.phase = .active }) { $0.scenePhase == .active }
        try await check("系统界面几何", { outer.chrome.containerMargins.leading = 33 }) { $0.mChrome.containerMargins.leading == 33 }
        try await check("文字大小", { outer.text = .xxLarge }) { $0.dynamicTypeSize == .xxLarge }
        try await check("宽窄", { outer.width = .regular }) { $0.horizontalSizeClass == .regular }
        try await check("后台", { outer.phase = .background }) { $0.scenePhase == .background }
    }

    /// 列表与详情并排时没有导航栏那一行，两栏从顶上开始；窄屏照旧有（切换主机的下拉菜单在那里）。
    func testSideBySideColumnsStartAtTheTop() async throws {
        for (size, hidden) in [(CGSize(width: 951, height: 669), true), (CGSize(width: 402, height: 874), false)] {
            let code = try await code()
            let store = MobileStore()
            store.tab = .code
            let workspace = MobileWorkspace()
            workspace.openHistory(code)
            let root = mountShell(store, workspace, size: size)
            try await Task.sleep(for: .milliseconds(700))
            let tabs = try XCTUnwrap(tabBarController(in: root))
            let navigation = try XCTUnwrap(controller(UINavigationController.self, in: tabs.selectedViewController ?? tabs))
            XCTAssertEqual(navigation.isNavigationBarHidden, hidden, "\(size)")
        }
    }

    /// Duo 展开竖握：时间、信号只占顶行右端。看会话详情时标题和它们同一行，不再另占一行（2026-12-22 用户报，控制台）；
    /// 记录、控制台都一样，右端给时间留着。普通 iPhone 顶上正中是灵动岛，标题照旧在安全区下面。
    func testDetailHeaderSharesTheStatusRowOnUnfoldedDuo() async throws {
        var duo = MChromeGeometry(root: CGRect(x: 0, y: 82, width: 669, height: 835),
                                  safeAreaInsets: EdgeInsets(top: 82, leading: 0, bottom: 34, trailing: 0))
        duo.topBar = CGRect(x: 24, y: 10, width: 621, height: 72)
        duo.isUnfoldedPhone = true
        var phone = MChromeGeometry(root: CGRect(x: 0, y: 62, width: 402, height: 778),
                                    safeAreaInsets: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0))
        phone.topBar = CGRect(x: 16, y: 10, width: 370, height: 52)
        let shots = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"].map { URL(fileURLWithPath: $0) }

        for (device, size, chrome) in [("duo", CGSize(width: 669, height: 951), duo), ("phone", CGSize(width: 402, height: 874), phone)] {
            let record = try await code(reading: true)
            let (console, chat, _) = await consoleCode()
            for (name, tab) in [("记录", record), ("控制台", console)] {
                if name == "记录" {
                    _ = await MobileFakeTerminal.waitUntil { record.connection.history?.transcript?.reachedStart == true }
                }
                let store = MobileStore(), workspace = MobileWorkspace()
                store.tab = .code
                workspace.openHistory(tab)
                let (window, root) = MobileProbeWindow.make(size: size, placement: .visibleOnScreen, rootView: shell(store, workspace)
                    .environment(\.mChrome, chrome).environment(\.scenePhase, .active))
                // 把这台模拟器自己的安全区换成要的那一份（窗口第一次排版之后才有数，Duo 的侧列也是）。
                try await Task.sleep(for: .milliseconds(200))
                let own = window.safeAreaInsets
                root.additionalSafeAreaInsets = UIEdgeInsets(top: chrome.safeAreaInsets.top - own.top, left: -own.left,
                                                             bottom: 34 - own.bottom, right: -own.right)
                window.overrideUserInterfaceStyle = .light
                try await Task.sleep(for: .milliseconds(1_000))
                if name == "控制台" { for _ in 0 ..< 40 where chat.isLoading { try await Task.sleep(for: .milliseconds(50)) } }
                // 机器忙的时候第一拍可能还是空白：等画出来，最多 5 秒。
                var image = UIImage()
                for _ in 0 ..< 10 {
                    image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                    }
                    if try inkRows(image, x: 60 ..< size.width - 130, y: 0 ..< size.height) > 12 { break }
                    try await Task.sleep(for: .milliseconds(500))
                }
                let file = ["终端": "terminal", "记录": "record", "控制台": "console"][name] ?? name
                if let shots { try image.pngData()?.write(to: shots.appendingPathComponent("code-row-\(device)-\(file).png")) }
                let top = chrome.safeAreaInsets.top, clock = size.width - 130
                let left = try inkRows(image, x: 60 ..< clock, y: 0 ..< top)
                let right = try inkRows(image, x: clock ..< size.width, y: 0 ..< top)
                print("[code-row] \(device) \(name) 左 \(left) 右 \(right)")
                XCTAssertGreaterThan(try inkRows(image, x: 60 ..< clock, y: 0 ..< size.height), 12, "\(name)：没画出来")
                if device == "duo" {
                    XCTAssertGreaterThan(left, 12, "\(name)：标题要在时间那一行")
                    XCTAssertEqual(right, 0, "\(name)：右端留给时间和信号")
                } else {
                    XCTAssertEqual(left + right, 0, "\(name)：普通 iPhone 的标题在安全区下面")
                }
                window.isHidden = true
            }
        }
    }

    /// 这一块里有几行（按点）画了东西：和左上角的底色比。
    private func inkRows(_ image: UIImage, x: Range<CGFloat>, y: Range<CGFloat>) throws -> Int {
        let area = CGRect(x: x.lowerBound, y: y.lowerBound, width: x.upperBound - x.lowerBound, height: y.upperBound - y.lowerBound)
        let width = Int(area.width), height = Int(area.height)
        var gray = [UInt8](repeating: 0, count: width * height)
        let context = try XCTUnwrap(CGContext(data: &gray, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let crop = try XCTUnwrap(image.cgImage?.cropping(to: area.applying(.init(scaleX: image.scale, y: image.scale))))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        let base = Int(gray[0])
        return (0 ..< height).count { row in (0 ..< width).contains { abs(Int(gray[row * width + $0]) - base) > 40 } }
    }

    // MARK: - 入口

    func testTabListAndStoreSwitchToTheCodePage() {
        XCTAssertEqual(MTab.allCases.firstIndex(of: .code), 1, "Code 排第二")
        let store = MobileStore()
        store.showWorkspace = true
        store.tab = .home
        store.showCodePage()
        XCTAssertEqual(store.tab, .code)
        XCTAssertFalse(store.showWorkspace, "收起工作区（会话不断）")
    }

    /// 第一次用：整页是选主机的列表；打开一台就成了当前主机。之后全关掉也不再回到那个列表，是中间一个下拉菜单的空页。
    func testFirstUseIsTheHostListAndLaterTheMenuPage() async throws {
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        let shell = mountShell(store, workspace)
        let picker = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { self.codeTitle(in: shell) == "Code" }
        XCTAssertTrue(picker, "选主机的列表：\(String(describing: codeTitle(in: shell)))")
        XCTAssertNil(workspace.activeCode)
        XCTAssertTrue(showsHostList(in: shell))

        let code = try await code()
        workspace.openHistory(code)
        let hostPage = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { self.codeTitle(in: shell) == self.host.name }
        XCTAssertTrue(hostPage, "开了主机：页头是主机名（切换主机的菜单）：\(String(describing: codeTitle(in: shell)))")

        workspace.closeCodeByUser(code.id)
        let backToPicker = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { self.codeTitle(in: shell) == "Code" }
        XCTAssertTrue(backToPicker, "关掉最后一台：空的那一页")
        let menuPage = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { !self.showsHostList(in: shell) }
        XCTAssertTrue(menuPage, "打开过了：不再是整页列表")
    }

    // MARK: - 上次的设备

    private func mac(_ name: String = "测试 Mac") throws -> (RemoteMacDirectory, RemoteMacDirectory.Mac) {
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try identity.trust(RemotePeer(id: UUID(), name: name, publicKey: Data(repeating: 3, count: 32), pairedAt: .now))
        let directory = RemoteMacDirectory(identity: identity, defaults: defaults, accountDevices: nil)
        return (directory, try XCTUnwrap(directory.macs.first))
    }

    /// 只挂 Code 页，打开主机时接假的记录，不连真主机。
    private func mountCodeScreen(_ store: MobileStore, _ workspace: MobileWorkspace, directory: RemoteMacDirectory? = nil) {
        var screen = CodeScreen()
        screen.makeServerCode = { host, _ in MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source()) }
        _ = MobileProbeWindow.make(size: CGSize(width: 402, height: 874), rootView: screen
            .environment(store).environment(workspace).environment(directory)
            .environment(HostKeyChallengeRelay()).environment(TerminalActivityCenter())
            .modelContainer(container).defaultAppStorage(defaults)
            .environment(\.mAccent, M.accent))
        addTeardownBlock { @MainActor in workspace.codes.forEach { $0.close() } }
    }

    private var lastDevice: String? { defaults.string(forKey: DefaultsKey.mobileCodeLastDevice) }

    private func opens(_ workspace: MobileWorkspace, _ device: AgentHistoryPinHost) async -> Bool {
        await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { workspace.activeCode?.device == device }
    }

    /// 进 Code 页打开上次看的主机，不用再选。关掉它之后停在空的那一页，下次进来还是它。
    func testOpensTheLastHostWhenThePageShows() async throws {
        let device = AgentHistoryPinHost.server(host.id)
        defaults.set(device.stored, forKey: DefaultsKey.mobileCodeLastDevice)
        let store = MobileStore()
        let workspace = MobileWorkspace()
        mountCodeScreen(store, workspace)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(workspace.codes.isEmpty, "还没进 Code 页：不去连")

        store.tab = .code
        let opened = await opens(workspace, device)
        XCTAssertTrue(opened)

        workspace.closeCodeByUser(try XCTUnwrap(workspace.activeCode?.id))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(workspace.activeCode, "用户关的：不马上又开出来")

        store.tab = .home
        try await Task.sleep(for: .milliseconds(100))
        store.tab = .code
        let again = await opens(workspace, device)
        XCTAssertTrue(again, "下次进来还是上次的")
    }

    /// 上次看的是配对的 Mac：此刻没看到它在线也打开它（先等它被找到，连不上再说明原因）。
    func testOpensTheLastMacEvenWhileItIsNotFoundYet() async throws {
        let (directory, mac) = try mac()
        XCTAssertFalse(mac.canConnect)
        let device = AgentHistoryPinHost.pairedMac(try XCTUnwrap(mac.deviceID))
        defaults.set(device.stored, forKey: DefaultsKey.mobileCodeLastDevice)
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        mountCodeScreen(store, workspace, directory: directory)
        let opened = await opens(workspace, device)
        XCTAssertTrue(opened)
        XCTAssertTrue(workspace.activeCode?.remoteMac === directory.existingClient(macID: mac.id))
        XCTAssertNil(workspace.activeCode?.connection.failureMessage, "还在等它，不先报不在线")
    }

    /// 重新打开 App：等上次的标签页和 Code 开回来之后才打开上次的设备。
    func testWaitsForTheRestoreBeforeOpeningTheLastHost() async throws {
        let device = AgentHistoryPinHost.server(host.id)
        defaults.set(device.stored, forKey: DefaultsKey.mobileCodeLastDevice)
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace(awaitsRestore: true)
        mountCodeScreen(store, workspace)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(workspace.codes.isEmpty)

        _ = MobileProbeWindow.make(size: CGSize(width: 10, height: 10), rootView: MobileTerminalTabRestorer()
            .environment(store).environment(workspace).environment(HostKeyChallengeRelay()).modelContainer(container))
        let opened = await opens(workspace, device)
        XCTAssertTrue(opened, "恢复完（这里没有要恢复的）就打开")
    }

    // MARK: - 重新打开 App 后恢复接管

    /// Mac 推来终端列表。
    private func push(_ client: RemoteMacClient, _ shells: [UUID]) {
        client.receiveSessions(shells.enumerated().map { index, id in
            RemoteSessionInfo(id: id, serverID: RemoteConstants.localShellServerID, serverName: "本机", title: "zsh", windowKind: "terminal", order: index)
        })
    }

    /// 重新打开 App、直接进 Code 页（上次看的是这台 Mac），Mac 推来列表。`subscribed` 为 false = 订阅过期了。
    private func relaunch(_ directory: RemoteMacDirectory, _ mac: RemoteMacDirectory.Mac, shells: [UUID],
                          subscribed: Bool = true) async throws -> (MobileStore, MobileWorkspace, ClaudeHistoryTab) {
        let store = MobileStore()
        if !subscribed {
            // `MobileStore` 只弱引用它。
            let subscriptions = SubscriptionStore(fixed: .inactive)
            store.subscription = subscriptions
            addTeardownBlock { @MainActor in _ = subscriptions }
        }
        store.tab = .code
        let workspace = MobileWorkspace(takeoverMemory: MobileTakeoverMemory(defaults: defaults))
        _ = mountShell(store, workspace, directory: directory)
        if !subscribed { workspace.openHistory(ClaudeHistoryTab(pairedMac: directory.client(for: mac))) }
        let opened = await opens(workspace, .pairedMac(try XCTUnwrap(mac.deviceID)))
        XCTAssertTrue(opened)
        let code = try XCTUnwrap(workspace.activeCode)
        addTeardownBlock { @MainActor in
            workspace.terminalTabs.forEach { $0.controller.close() }
            code.close()
        }
        XCTAssertTrue(workspace.followedClients.isEmpty, "Mac 的列表还没到：先不接管")
        push(directory.client(for: mac), shells)
        return (store, workspace, code)
    }

    /// 恢复上次的接管：终端都在工作区后台，人留在 Code 页。
    func testReopeningTheAppRestoresTheTakeoverOfTheLastMac() async throws {
        let (directory, mac) = try mac()
        let device = AgentHistoryPinHost.pairedMac(try XCTUnwrap(mac.deviceID))
        defaults.set(device.stored, forKey: DefaultsKey.mobileCodeLastDevice)
        let (shell, second) = (UUID(), UUID())
        // 上一次运行：接管着，没有断开，App 就没了。
        let before = MobileWorkspace(takeoverMemory: MobileTakeoverMemory(defaults: defaults))
        _ = before.takeOver(MRemoteTakeover(client: directory.client(for: mac), sessionIDs: [shell], focus: shell))

        let again = try reopened(mac)
        let (store, workspace, _) = try await relaunch(again, mac, shells: [shell, second])

        let live = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { workspace.terminalTabs.count == 2 }
        XCTAssertTrue(live)
        XCTAssertEqual(workspace.followedClients.count, 1)
        XCTAssertEqual(workspace.terminalTabs.compactMap { $0.remote?.sessionID }, [shell, second])
        XCTAssertEqual(store.tab, .code)
        XCTAssertFalse(store.showWorkspace, "人留在 Code 页")
    }

    /// 手动断开过的、从没接管过的、没订阅的：只读记录，不替用户接管。
    func testReopeningTheAppDoesNotTakeOverWhatWasDisconnected() async throws {
        let (directory, mac) = try mac()
        let device = AgentHistoryPinHost.pairedMac(try XCTUnwrap(mac.deviceID))
        defaults.set(device.stored, forKey: DefaultsKey.mobileCodeLastDevice)
        let (shell, second) = (UUID(), UUID())
        let before = MobileWorkspace(takeoverMemory: MobileTakeoverMemory(defaults: defaults))
        let client = directory.client(for: mac)
        let takeover = MRemoteTakeover(client: client, sessionIDs: [shell], focus: shell)

        _ = before.takeOver(takeover)
        _ = before.endTakeover(of: client)
        let disconnected = try reopened(mac)
        let (_, workspace, _) = try await relaunch(disconnected, mac, shells: [shell, second])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(workspace.followedClients.isEmpty, "手动断开过")
        XCTAssertTrue(workspace.terminalTabs.isEmpty)
        MobileProbeWindow.closeAll()

        _ = before.takeOver(takeover)
        let locked = try reopened(mac)
        let (_, other, _) = try await relaunch(locked, mac, shells: [shell, second], subscribed: false)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(other.followedClients.isEmpty, "没订阅")
    }

    /// 重新打开 App 之后的名册：同一台 Mac，新的客户端（还没连过）。
    private func reopened(_ mac: RemoteMacDirectory.Mac) throws -> RemoteMacDirectory {
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try identity.trust(RemotePeer(id: try XCTUnwrap(mac.deviceID), name: mac.name,
                                      publicKey: Data(repeating: 3, count: 32), pairedAt: .now))
        return RemoteMacDirectory(identity: identity, defaults: defaults, accountDevices: nil)
    }

    /// 没订阅时不替用户去连；上次的主机已经删了就停在空的那一页。
    func testDoesNotOpenWithoutEntitlementOrWhenTheHostIsGone() async throws {
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        defaults.set(AgentHistoryPinHost.server(UUID()).stored, forKey: DefaultsKey.mobileCodeLastDevice)
        mountCodeScreen(store, workspace)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(workspace.codes.isEmpty, "那台主机已经不在了")

        let subscriptions = SubscriptionStore(fixed: .inactive)
        let locked = MobileStore()
        locked.subscription = subscriptions
        locked.tab = .code
        let other = MobileWorkspace()
        defaults.set(AgentHistoryPinHost.server(host.id).stored, forKey: DefaultsKey.mobileCodeLastDevice)
        mountCodeScreen(locked, other)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(subscriptions.isEntitled)
        XCTAssertTrue(other.codes.isEmpty)
    }

    /// 切到哪台就记哪台；接管时在后台开出来的先不记，下次进 Code 页看到的还是它才算。
    func testRemembersOnlyTheChosenDevice() async throws {
        let (directory, mac) = try mac()
        let store = MobileStore()
        let workspace = MobileWorkspace()
        mountCodeScreen(store, workspace, directory: directory)
        let onMac = workspace.openHistory(ClaudeHistoryTab(pairedMac: directory.client(for: mac)), activate: false)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(workspace.activeCode === onMac, "只有它，露着的是它")
        XCTAssertNil(lastDevice, "人还在主机页，没看到它")
        store.tab = .code
        let shown = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { self.lastDevice == onMac.device?.stored }
        XCTAssertTrue(shown, "没有上次的：进来看到的这台就算")

        let code = try await code()
        workspace.openHistory(code)
        let server = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) {
            self.lastDevice == AgentHistoryPinHost.server(self.host.id).stored
        }
        XCTAssertTrue(server)
        workspace.activateCode(onMac.id)
        let switched = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { self.lastDevice == onMac.device?.stored }
        XCTAssertTrue(switched)
        XCTAssertEqual(onMac.device, mac.deviceID.map(AgentHistoryPinHost.pairedMac))
    }

    /// 下拉菜单里列哪些：不在线的 Mac、仅 SFTP 的主机也列；体验主机和已经开着的不重复列。
    func testDeviceMenuListsEverythingNotOpenedYet() throws {
        let (directory, mac) = try mac()
        let files = ServerProfile()
        files.name = "files"
        files.sftpOnly = true
        container.mainContext.insert(files)
        var choices = CodeDeviceChoices(hosts: [host, files], directory: directory, opened: [])
        XCTAssertEqual(choices.macs.map(\.id), [mac.id])
        XCTAssertEqual(Set(choices.layout.topLevel), [host.id, files.id])
        XCTAssertTrue(choices.host(files.id) === files)

        let onMac = ClaudeHistoryTab(pairedMac: directory.client(for: mac))
        let onHost = MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source())
        choices = CodeDeviceChoices(hosts: [host, files], directory: directory, opened: [onMac, onHost])
        XCTAssertTrue(choices.macs.isEmpty)
        XCTAssertEqual(choices.layout.topLevel, [files.id])
        XCTAssertFalse(choices.isEmpty)
        XCTAssertTrue(CodeDeviceChoices(hosts: [], directory: nil, opened: []).isEmpty)
    }

    /// 切换主机的菜单：挂上时一项都不建，点开才建，列的是那一刻没开着的；点一台就打开它。
    func testHostMenuIsBuiltWhenOpened() async throws {
        let code = try await code()
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        workspace.openHistory(code)
        // 弹菜单要窗口真的可见、能点。
        let (_, root) = MobileProbeWindow.make(placement: .visibleOnScreen, rootView: shell(store, workspace))
        func button(in view: UIView) -> MLazyMenuUIButton? {
            (view as? MLazyMenuUIButton) ?? view.subviews.lazy.compactMap { button(in: $0) }.first
        }
        let found = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { button(in: root.view) != nil }
        XCTAssertTrue(found, "页头要有切换主机的按钮")
        let menu = try XCTUnwrap(button(in: root.view))
        XCTAssertEqual(menu.accessibilityValue, code.displayHostName)
        XCTAssertTrue(menu.menu?.children.allSatisfy { $0 is UIDeferredMenuElement } ?? false, "没点开就把菜单项建好了")

        func titles(_ elements: [UIMenuElement]) -> [String] {
            elements.flatMap { [$0.title] + titles(($0 as? UIMenu)?.children ?? []) }
        }
        let late = ServerProfile()
        late.name = "late-host"
        // 主机多了按分组收进子菜单，置顶的才在第一层。
        late.isPinned = true
        container.mainContext.insert(late)
        try container.mainContext.save()
        let items = menu.items()
        XCTAssertTrue(titles(items).contains("late-host"), "刚加的主机也要列出来：\(titles(items))")
        XCTAssertEqual(titles(items).filter { $0 == code.displayHostName }.count, 1, "开着的那台只在已开的里面")
        XCTAssertEqual(titles(items).last, String(localized: "关闭这台主机"))

        // 真的点开：系统弹出来的菜单里看得到它。
        menu.performPrimaryAction()
        func labels(_ view: UIView) -> [String] { [(view as? UILabel)?.text].compactMap { $0 } + view.subviews.flatMap(labels) }
        let shown = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
                .flatMap(labels).contains("late-host")
        }
        XCTAssertTrue(shown, "点开后菜单里要有主机")
        menu.contextMenuInteraction?.dismissMenu()
    }

    /// 等 Mac 被找到：找得到了马上返回，一直找不到到点返回。
    func testWaitingForAMacEndsWhenItIsFoundOrTimesOut() async throws {
        let (directory, mac) = try mac()
        let clock = ContinuousClock()
        let timedOut = await clock.measure { await directory.waitUntilReachable(macID: mac.id, timeout: .milliseconds(200)) }
        XCTAssertGreaterThanOrEqual(timedOut, .milliseconds(200))

        let waiting = Task { await clock.measure { await directory.waitUntilReachable(macID: mac.id, timeout: .seconds(30)) } }
        try directory.setCustomAddress("192.0.2.1", for: mac)
        let found = await waiting.value
        XCTAssertLessThan(found, .seconds(10))
    }

    // MARK: - 键盘

    /// 键盘归属只在工作区屏裁决：Code 页在前时给它露着的终端；工作区盖上来交给工作区的终端，收起时交回；
    /// 切到别的标签时谁都不给。
    func testKeyboardGoesToTheCodePageTerminalOnlyWhileItIsInFront() async throws {
        let store = MobileStore()
        store.tab = .home
        let workspace = MobileWorkspace()
        let shellTerm = await terminal()
        workspace.open(.terminal(shellTerm))
        let (code, runTerm) = try await codeShowingATerminal()
        workspace.openHistory(code)
        XCTAssertTrue(code.keyboardTerminal === runTerm)
        _ = mountShell(store, workspace)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(runTerm.controller.ownsKeyboard, "Code 页不在前：不给")

        store.tab = .code
        let toCode = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { runTerm.controller.ownsKeyboard }
        XCTAssertTrue(toCode, "切到 Code 页：键盘归它露着的终端")
        XCTAssertFalse(shellTerm.controller.ownsKeyboard)

        store.showWorkspace = true
        let toWorkspace = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) {
            shellTerm.controller.ownsKeyboard && !runTerm.controller.ownsKeyboard
        }
        XCTAssertTrue(toWorkspace, "工作区盖上来：交给工作区前台的终端")

        store.showWorkspace = false
        let back = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) {
            runTerm.controller.ownsKeyboard && !shellTerm.controller.ownsKeyboard
        }
        XCTAssertTrue(back, "收起工作区（Code 页在下面）：交回 Code 页的终端")

        store.tab = .home
        let away = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { !runTerm.controller.ownsKeyboard }
        XCTAssertTrue(away, "切到别的标签：收回")
    }

    /// 工作区盖着、底部标签层定住期间，Code 页里跑着的终端照常收输出、连着，露出来后还是同一个终端。
    func testCodePageTerminalSurvivesTheFrozenTabLayer() async throws {
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        workspace.open(.terminal(await terminal()))
        let (code, runTerm) = try await codeShowingATerminal()
        workspace.openHistory(code)
        _ = mountShell(store, workspace)
        try await Task.sleep(for: .milliseconds(500))

        store.showWorkspace = true
        try await Task.sleep(for: WorkspaceLayer.slideSettle + .milliseconds(500))
        XCTAssertEqual(runTerm.controller.state, .connected, "被盖住期间不断")
        XCTAssertFalse(runTerm.controller.isForeground, "看不见：不算前台")

        store.showWorkspace = false
        let foreground = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { runTerm.controller.isForeground }
        XCTAssertTrue(foreground, "露出来又是前台")
        XCTAssertTrue(code.shownConsoleTerminal === runTerm, "还是同一个终端")
        XCTAssertEqual(runTerm.controller.state, .connected)
    }

    // MARK: - 窄屏的标签栏

    /// 窄屏进到一份记录：底部标签栏让开；回列表露出来。整个外壳重建（换了根视图）后还停在原来那一份。
    func testNarrowDetailHidesTheTabBarAndSurvivesAShellRebuild() async throws {
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        let code = try await code(reading: true)
        workspace.openHistory(code)
        var shell = mountShell(store, workspace)
        let tabs = try await XCTUnwrapAsync { self.tabBarController(in: shell) }
        let hidden = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { !self.tabBarShown(tabs) }
        XCTAssertTrue(hidden, "看着记录：标签栏让开")

        code.backToList()
        let shown = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { self.tabBarShown(tabs) }
        XCTAssertTrue(shown, "回到列表：标签栏回来")

        let model = try XCTUnwrap(code.connection.history)
        let file = try XCTUnwrap(model.visibleFiles.first { $0.tool == .claude })
        code.select(file)
        let recordHides = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { !self.tabBarShown(tabs) }
        XCTAssertTrue(recordHides, "再看一份：标签栏同样让开")

        // 外壳整个重建（size class 翻转、换外壳）：状态在根视图持有的工作区里，不丢。
        MobileProbeWindow.closeAll()
        shell = mountShell(store, workspace)
        let rebuilt = try await XCTUnwrapAsync { self.tabBarController(in: shell) }
        let stillHidden = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { !self.tabBarShown(rebuilt) }
        XCTAssertTrue(stillHidden, "重建后还停在那份记录上")
        XCTAssertTrue(workspace.activeCode === code)
        XCTAssertEqual(model.selectedFile?.path, file.path)
    }

    /// 宽屏（列表与详情并排）进详情不收标签栏。
    func testWideLayoutKeepsTheTabBarWhileReading() async throws {
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        let code = try await code(reading: true)
        workspace.openHistory(code)
        let shell = mountShell(store, workspace, size: CGSize(width: 820, height: 1180))
        let tabs = try await XCTUnwrapAsync { self.tabBarController(in: shell) }
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertFalse(tabs.isTabBarHidden, "并排时不收")
    }

    // MARK: - 深链接、控制台通知、接管

    /// 灵动岛 / 通知的深链接：展开工作区、切到那个终端。
    func testDeepLinkOpensTheTerminalInTheWorkspace() async throws {
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        let first = await terminal(), second = await terminal()
        workspace.open(.terminal(first))
        workspace.open(.terminal(second))
        let center = TerminalActivityCenter()
        _ = MobileProbeWindow.make(size: CGSize(width: 10, height: 10), rootView:
            Color.clear.modifier(TerminalActivityLinkHandler())
                .environment(center).environment(store).environment(workspace))
        try await Task.sleep(for: .milliseconds(200))

        center.open(TerminalActivityAttributes.link(tab: first.id))
        let shown = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { store.showWorkspace }
        XCTAssertTrue(shown)
        XCTAssertEqual(workspace.activeTab?.id, first.id)
    }

    /// 控制台的通知：在 Code 页上打开那台 Mac、选中那个控制台、切到 Code 页（不再展开工作区）。
    func testConsoleNotificationOpensTheMacOnTheCodePage() async throws {
        let store = MobileStore()
        store.tab = .home
        let workspace = MobileWorkspace()
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let directory = RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                                           defaults: defaults)
        _ = MobileProbeWindow.make(size: CGSize(width: 10, height: 10), rootView:
            Color.clear.modifier(MobileConsoleLinkHandler())
                .environment(store).environment(workspace).environment(directory))
        try await Task.sleep(for: .milliseconds(200))

        let console = UUID()
        MobileConsoleNotifier.shared.pendingOpen = .init(client: client, mac: "test-mac", target: .console(console))
        let opened = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { store.tab == .code }
        XCTAssertTrue(opened)
        XCTAssertFalse(store.showWorkspace)
        let mac = try XCTUnwrap(workspace.activeCode)
        XCTAssertTrue(mac.remoteMac === client)
        XCTAssertEqual(mac.selectedConsoleID, console)
        XCTAssertTrue(workspace.tabs.isEmpty, "不往工作区里开标签")
        mac.close()
    }

    /// 旧版 Mac 的 Code 里有会话在终端里跑（63 号消息）：接管时它们和别的终端一样，各是工作区里的一个标签页，看得到、接得上。
    func testSessionsInAnOldMacsCodeAreOrdinaryTerminals() async throws {
        let store = MobileStore()
        store.tab = .home
        let workspace = MobileWorkspace()
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let (shell, inCode) = (UUID(), UUID())
        client.receiveSessions([shell, inCode].enumerated().map { index, id in
            RemoteSessionInfo(id: id, serverID: RemoteConstants.localShellServerID, serverName: "本机", title: "zsh", windowKind: "terminal", order: index)
        })
        _ = mountShell(store, workspace)
        try await Task.sleep(for: .milliseconds(400))
        store.takeOver(client, focus: inCode)
        let shown = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { store.showWorkspace && workspace.terminalTabs.count == 2 }
        XCTAssertTrue(shown)
        XCTAssertEqual(workspace.terminalTabs.compactMap { $0.remote?.sessionID }, [shell, inCode])
        XCTAssertEqual(workspace.activeTab?.terminal?.remote?.sessionID, inCode)
        XCTAssertTrue(workspace.codes.isEmpty)
        workspace.stopFollowing(client)
        workspace.terminalTabs.forEach { $0.controller.close() }
    }

    // MARK: - 删主机

    /// 删主机（本机删、或者同步删掉）：它的 Code 跟着关；配对的 Mac 不受影响。
    func testDeletingAHostClosesItsCode() async throws {
        let workspace = MobileWorkspace()
        let code = try await code()
        workspace.openHistory(code)
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let mac = workspace.openHistory(ClaudeHistoryTab(pairedMac: client))
        addTeardownBlock { @MainActor in mac.close() }
        XCTAssertEqual(workspace.codesOnSavedHosts.map(\.id), [code.id], "配对的 Mac 挂的是不入库的主机：不算")

        let closed = workspace.closeSessions(ofHost: host.persistentModelID)
        XCTAssertEqual(closed, [code.id])
        XCTAssertEqual(workspace.codes.map(\.id), [mac.id])
        XCTAssertTrue(workspace.activeCode === mac, "当前主机换成剩下的那台")
    }

    // MARK: - 工具

    private func XCTUnwrapAsync<T>(timeout: Duration = .seconds(3), _ find: @escaping () -> T?) async throws -> T {
        var value: T?
        _ = await MobileFakeTerminal.waitUntil(timeout: timeout) {
            value = find()
            return value != nil
        }
        return try XCTUnwrap(value)
    }
}
