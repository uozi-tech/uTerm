import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 真的外壳上：被盖住的层在容器变尺寸时不动，露出来才跟上（`MCoveredFreeze` 接到了该接的地方）。
/// 单看修饰符本身见 `MCoveredFreezeTests`；每一遍省了多少见 `ScenePassProbeTests`。
@MainActor
final class CoveredLayersFreezeTests: XCTestCase {
    @Observable
    final class Stage {
        var size: CGSize
        /// 设置里的外观（`nil` = 跟随系统）。
        var appearance: ColorScheme?
        init(_ size: CGSize) { self.size = size }
    }

    private struct Sized<Content: View>: View {
        let stage: Stage
        let content: Content

        var body: some View {
            content
                .frame(width: stage.size.width, height: stage.size.height)
                .frame(width: 1100, height: 1100, alignment: .topLeading)
                .preferredColorScheme(stage.appearance)
        }
    }

    private func settle(_ host: UIViewController, _ duration: Duration = .milliseconds(250)) async {
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        CATransaction.flush()
        try? await Task.sleep(for: duration)
        host.view.layoutIfNeeded()
        CATransaction.flush()
    }

    private func views<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
        var found: [T] = []
        func walk(_ view: UIView) {
            if let match = view as? T { found.append(match) }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found
    }

    /// 标签页外壳在 UIKit 里的那个视图（`UITabBarController` 的根视图）。
    private func tabShellView(in root: UIView) -> UIView? {
        views(UIView.self, in: root).first { $0.next is UITabBarController }
    }

    private struct Shell {
        let window: UIWindow
        let host: UIViewController
        let store: MobileStore
        let stage: Stage
    }

    /// 两层外壳（标签页 + 工作区）挂上，工作区里开着一个终端标签页、先收着。
    private func mountShell(_ size: CGSize) async throws -> Shell {
        addTeardownBlock { @MainActor in MobileProbeWindow.closeAll() }
        let suite = "CoveredLayersFreezeTests.shell.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let profile = try XCTUnwrap(MobileFixtures.firstServer(in: container))
        let relay = HostKeyChallengeRelay()
        let workspace = MobileWorkspace()
        let (tab, _) = MobileFakeTerminal.tab(host: profile, .transcript("ready\r\n"))
        tab.controller.start(profile: profile, container: container, relay: relay)
        workspace.open(.terminal(tab))
        await MobileFakeTerminal.waitUntilConnected(tab.controller)
        addTeardownBlock { @MainActor in tab.controller.close() }
        let store = MobileStore()
        store.tab = .hosts

        let stage = Stage(size)
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 1100, height: 1100), rootView: Sized(stage: stage, content:
            ZStack {
                MobileTabShellLayer()
                WorkspaceLayer()
            }
            .environment(store)
            .environment(workspace)
            .environment(relay)
            .environment(TerminalActivityCenter())
            .environment(LANSyncCoordinator(role: .receiver, preferences: SharedPreferencesSync(),
                                            dataStore: LANSyncDataStore(container: container)))
            .environment(RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                                            defaults: defaults))
            .environment(CloudKitSyncMonitor())
            .modelContainer(container)
            .defaultAppStorage(defaults)
            .environment(\.mAccent, M.accentInk)))
        await settle(host)
        return Shell(window: window, host: host, store: store, stage: stage)
    }

    /// 工作区展开并停稳之后容器变了尺寸（系统转向）：底下的标签页不动；收起工作区，它跟上此刻的尺寸。
    func testTabShellUnderExpandedWorkspaceIsNotResized() async throws {
        let mounted = try await mountShell(CGSize(width: 440, height: 900))
        let (window, host, store, stage) = (mounted.window, mounted.host, mounted.store, mounted.stage)
        let shell = try XCTUnwrap(tabShellView(in: host.view), "找不到标签页外壳的视图")
        XCTAssertEqual(shell.bounds.width, 440, accuracy: 1)

        // 没被盖住时照常跟着容器。
        stage.size = CGSize(width: 500, height: 900)
        await settle(host)
        XCTAssertEqual(shell.bounds.width, 500, accuracy: 1, "工作区收着：标签页跟着容器")

        store.showWorkspace = true
        await settle(host, WorkspaceLayer.slideSettle + .milliseconds(400))
        stage.size = CGSize(width: 900, height: 440)
        await settle(host)
        XCTAssertEqual(shell.bounds.size.width, 500, accuracy: 1, "被工作区盖住：不跟着转向重排")
        XCTAssertEqual(shell.bounds.size.height, 900, accuracy: 1)
        stage.size = CGSize(width: 440, height: 900)
        await settle(host)
        XCTAssertEqual(shell.bounds.size.width, 500, accuracy: 1, "再转一次也不动")

        // 系统换外观（离开 App 拍快照时深浅各拍一遍）：标签控制器和它里面在屏上那一页的宿主都看不到。
        // （没选中的页视图不在窗口上，UIKit 等它们上屏才更新 trait，不看它们。）
        let tabs = try XCTUnwrap(shell.next as? UITabBarController)
        func styles() -> [UIUserInterfaceStyle] {
            var found = [tabs.traitCollection.userInterfaceStyle]
            var queue = tabs.children
            while !queue.isEmpty {
                let controller = queue.removeFirst()
                guard controller.viewIfLoaded?.window != nil else { continue }
                found.append(controller.traitCollection.userInterfaceStyle)
                queue.append(contentsOf: controller.children)
            }
            return found
        }
        let before = try XCTUnwrap(styles().first)
        let flipped: UIUserInterfaceStyle = before == .dark ? .light : .dark
        window.overrideUserInterfaceStyle = flipped
        await settle(host)
        XCTAssertGreaterThan(styles().count, 1, "标签控制器里有各页的宿主")
        XCTAssertEqual(Set(styles()), [before], "被工作区盖住：不跟着换外观")

        stage.size = CGSize(width: 900, height: 440)
        await settle(host)
        store.showWorkspace = false
        await settle(host, .milliseconds(500))
        XCTAssertEqual(shell.bounds.size.width, 900, accuracy: 1, "收起工作区：露出来的是此刻的尺寸")
        XCTAssertEqual(shell.bounds.size.height, 440, accuracy: 1)
        XCTAssertEqual(Set(styles()), [flipped], "露出来的是此刻的外观")
    }

    /// 设置里换主题：标签页这一层当场跟上，不用等它被工作区盖住一次再露出来。
    /// 用户反馈（iPad，2026-12-15 录屏）：选了深色，状态栏和弹出的抽屉都变了，主机页、设置页还是浅色；
    /// 打开一次终端再返回才变深，之后再选浅色又不动。
    func testTabShellFollowsAppearancePreference() async throws {
        for size in [CGSize(width: 1032, height: 1000), CGSize(width: 440, height: 900)] {
            let mounted = try await mountShell(size)
            let (host, store, stage) = (mounted.host, mounted.store, mounted.stage)
            let shell = try XCTUnwrap(tabShellView(in: host.view), "找不到标签页外壳的视图")
            func check(_ scheme: ColorScheme, _ step: String) {
                let wanted: UIUserInterfaceStyle = scheme == .dark ? .dark : .light
                // 两层宿主（标签页、工作区）里在窗口上的每个控制器。
                var stale: [String] = []
                func walk(_ controller: UIViewController) {
                    guard controller.viewIfLoaded?.window != nil else { return }
                    if controller.traitCollection.userInterfaceStyle != wanted { stale.append("\(type(of: controller))") }
                    controller.children.forEach(walk)
                }
                walk(host)
                XCTAssertEqual(stale, [], "\(Int(size.width))pt，\(step)：这些控制器停在旧外观")
                XCTAssertEqual(isDark(shell), scheme == .dark, "\(Int(size.width))pt，\(step)：画出来的底色")
            }
            for (tab, scheme) in [(MTab.hosts, ColorScheme.dark), (.settings, .light), (.settings, .dark), (.settings, .light)] {
                store.tab = tab
                await settle(host)
                stage.appearance = scheme
                await settle(host, .milliseconds(500))
                check(scheme, "\(tab) 选 \(scheme)")
            }
            // 开过一次终端（定住、放开）之后再换也一样；盖着的时候换，露出来就是新外观。
            store.showWorkspace = true
            await settle(host, WorkspaceLayer.slideSettle + .milliseconds(400))
            stage.appearance = .dark
            await settle(host, .milliseconds(500))
            store.showWorkspace = false
            await settle(host, .milliseconds(500))
            check(.dark, "盖着时选 dark，收起之后")
            for scheme in [ColorScheme.light, .dark] {
                stage.appearance = scheme
                await settle(host, .milliseconds(500))
                check(scheme, "开过终端之后选 \(scheme)")
            }
            // 跟随系统：系统换外观也当场跟上。
            stage.appearance = nil
            for scheme in [ColorScheme.light, .dark, .light] {
                mounted.window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
                await settle(host, .milliseconds(500))
                check(scheme, "跟随系统，系统换成 \(scheme)")
            }
            MobileProbeWindow.closeAll()
        }
    }

    /// 画出来的底色是不是深色：左下角一小块（避开标签条、卡片）。
    private func isDark(_ view: UIView) -> Bool {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let spot = CGPoint(x: 4, y: view.bounds.height * 0.6)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format).image { _ in
            view.drawHierarchy(in: CGRect(x: -spot.x, y: -spot.y, width: view.bounds.width, height: view.bounds.height),
                               afterScreenUpdates: true)
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        if let cg = image.cgImage { context?.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1)) }
        return pixel[0] < 128
    }

    /// App 刚进后台的一小段时间：系统为切换器拍快照，把窗口转向、换外观各做一遍再改回。人在工作区里时，
    /// 工作区（连同里面的终端）和底下的标签页都不跟着排；系统改回去之后回前台，什么都没动过。
    func testWorkspaceHoldsStillRightAfterBackgrounding() async throws {
        let mounted = try await mountShell(CGSize(width: 440, height: 900))
        let (window, host, store, stage) = (mounted.window, mounted.host, mounted.store, mounted.stage)
        store.showWorkspace = true
        await settle(host, WorkspaceLayer.slideSettle + .milliseconds(400))
        let workspace = try XCTUnwrap(views(UIView.self, in: host.view).compactMap { $0.next as? WorkspaceSlideController }.first)
        let tabs = try XCTUnwrap(views(UIView.self, in: host.view).compactMap { $0.next as? MobileTabShellController }.first)
        let terminal = try XCTUnwrap(views(UIScrollView.self, in: host.view)
            .first { String(describing: type(of: $0)).contains("TerminalScrollDriver") })
        let portrait = terminal.bounds.size
        stage.size = CGSize(width: 500, height: 900)
        await settle(host)
        XCTAssertEqual(terminal.bounds.width, portrait.width + 60, accuracy: 2, "在前台：终端跟着容器")

        // 进后台，系统转向、换外观。
        workspace.setBackgroundHold(true)
        tabs.setBackgroundHold(true)
        let held = terminal.bounds.size
        let style = workspace.hosting.traitCollection.userInterfaceStyle
        stage.size = CGSize(width: 900, height: 440)
        window.overrideUserInterfaceStyle = style == .dark ? .light : .dark
        await settle(host)
        XCTAssertEqual(terminal.bounds.size.width, held.width, accuracy: 1, "刚进后台：终端不跟着转向重排")
        XCTAssertEqual(terminal.bounds.size.height, held.height, accuracy: 1)
        XCTAssertEqual(workspace.hosting.view.bounds.width, 500, accuracy: 1)
        XCTAssertEqual(workspace.hosting.traitCollection.userInterfaceStyle, style, "也不跟着换外观")
        // 系统改回去，然后回前台：和离开时一样。
        stage.size = CGSize(width: 500, height: 900)
        window.overrideUserInterfaceStyle = .unspecified
        await settle(host)
        workspace.setBackgroundHold(false)
        tabs.setBackgroundHold(false)
        await settle(host)
        XCTAssertEqual(terminal.bounds.size.width, held.width, accuracy: 1, "回前台：尺寸没变过")
        XCTAssertEqual(terminal.bounds.size.height, held.height, accuracy: 1)

        // 后台期间真的转了向（人把手机转过来了）再回前台：跟上此刻的尺寸。
        workspace.setBackgroundHold(true)
        tabs.setBackgroundHold(true)
        stage.size = CGSize(width: 900, height: 440)
        await settle(host)
        XCTAssertEqual(terminal.bounds.size.width, held.width, accuracy: 1)
        workspace.setBackgroundHold(false)
        tabs.setBackgroundHold(false)
        await settle(host, .milliseconds(500))
        XCTAssertEqual(workspace.hosting.view.bounds.width, 900, accuracy: 1, "回前台：工作区跟上此刻的尺寸")
        XCTAssertEqual(terminal.bounds.size.width, held.width + 400, accuracy: 2, "终端也跟上")
    }

    /// 同上，人在主机页（工作区收着）：标签页这一层看得见，刚进后台时照样不跟着排，回前台跟上。
    func testTabShellHoldsStillRightAfterBackgrounding() async throws {
        let mounted = try await mountShell(CGSize(width: 440, height: 900))
        let (host, stage) = (mounted.host, mounted.stage)
        let shell = try XCTUnwrap(tabShellView(in: host.view), "找不到标签页外壳的视图")
        let tabs = try XCTUnwrap(views(UIView.self, in: host.view).compactMap { $0.next as? MobileTabShellController }.first)
        let workspace = try XCTUnwrap(views(UIView.self, in: host.view).compactMap { $0.next as? WorkspaceSlideController }.first)
        XCTAssertEqual(shell.bounds.width, 440, accuracy: 1)

        tabs.setBackgroundHold(true)
        workspace.setBackgroundHold(true)
        stage.size = CGSize(width: 900, height: 440)
        await settle(host)
        XCTAssertEqual(shell.bounds.width, 440, accuracy: 1, "刚进后台：标签页不跟着转向重排")
        XCTAssertEqual(shell.bounds.height, 900, accuracy: 1)
        XCTAssertEqual(workspace.hosting.view.bounds.width, 440, accuracy: 1, "收着的工作区也不排")

        tabs.setBackgroundHold(false)
        workspace.setBackgroundHold(false)
        await settle(host, .milliseconds(500))
        XCTAssertEqual(shell.bounds.width, 900, accuracy: 1, "回前台：跟上此刻的尺寸")
        XCTAssertEqual(shell.bounds.height, 440, accuracy: 1)
        XCTAssertEqual(workspace.hosting.view.bounds.width, 900, accuracy: 1)
    }

    /// Code 页里右边看着跑着的会话的终端，它的记录压在下面：容器变尺寸时记录不动；切回记录，它跟上。
    func testRecordUnderRunningTerminalIsNotResized() async throws {
        defer { MobileProbeWindow.closeAll() }
        let suite = "CoveredLayersFreezeTests.record.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let profile = try XCTUnwrap(MobileFixtures.firstServer(in: container))
        let relay = HostKeyChallengeRelay()
        let workspace = MobileWorkspace()
        let tab = workspace.openHistory(MobileAgentHistoryFixture.tab(host: profile, source: MobileAgentHistoryFixture.source()))
        tab.runTerminalFactory = { MobileFakeTerminal.tab(host: $0, MobileFakeTerminalScript.transcript("working\r\n")).0 }
        _ = await MobileFakeClaudeHistory.settle(tab)
        let model = try XCTUnwrap(tab.connection.history)
        let file = try XCTUnwrap(model.visibleFiles.first { $0.tool == .codex })
        tab.select(file)
        _ = await MobileFakeTerminal.waitUntil { model.transcript?.reachedStart == true }
        defer { tab.close() }
        let store = MobileStore()
        store.tab = .code

        let stage = Stage(CGSize(width: 1000, height: 700))
        let (_, host) = MobileProbeWindow.make(size: CGSize(width: 1100, height: 1100), rootView: Sized(stage: stage, content:
            CodeScreen()
                .environment(store)
                .environment(relay)
                .environment(workspace)
                .modelContainer(container)
                .defaultAppStorage(defaults)
                .environment(\.horizontalSizeClass, .regular)
                .environment(\.mAccent, M.accentInk)))
        await settle(host, .milliseconds(600))
        // 记录是面积最大的那个滚动视图（列表 300pt 宽，顶上的导航栏很矮）。之后一直盯这同一个视图——
        // 终端自己也有滚动视图，和记录占同一块地方、照常跟着容器走。
        func area(_ view: UIView) -> CGFloat { view.bounds.width * view.bounds.height }
        let record = try XCTUnwrap(views(UIScrollView.self, in: host.view).max { area($0) < area($1) })
        func recordWidth() -> CGFloat { record.window == nil ? -1 : record.bounds.width }
        let shownWidth = recordWidth()
        XCTAssertGreaterThan(shownWidth, 500, "记录在右边，比列表宽")
        stage.size = CGSize(width: 900, height: 700)
        await settle(host)
        XCTAssertEqual(recordWidth(), shownWidth - 100, accuracy: 2, "看着记录：跟着容器")

        // 继续这个会话：右边换成终端，记录压在下面。
        let plan = try XCTUnwrap(model.resumeCommand(for: file))
        tab.resumeInPlace(file, command: plan.command, directory: plan.directory, container: container, relay: relay)
        let run = try XCTUnwrap(tab.runs.focused)
        _ = await MobileFakeTerminal.waitUntilConnected(run.terminal.controller)
        await settle(host, .milliseconds(600))
        let coveredWidth = recordWidth()
        XCTAssertEqual(coveredWidth, shownWidth - 100, accuracy: 2, "记录还挂着（同一个视图），停在被盖住那一刻的宽度")
        stage.size = CGSize(width: 1000, height: 700)
        await settle(host)
        XCTAssertEqual(recordWidth(), coveredWidth, accuracy: 1, "压在终端下面：不跟着容器重排")
        stage.size = CGSize(width: 800, height: 700)
        await settle(host)
        XCTAssertEqual(recordWidth(), coveredWidth, accuracy: 1, "再变一次也不动")
        // 终端不定住：它的网格要跟着尺寸走。
        let terminal = try XCTUnwrap(views(UIScrollView.self, in: host.view)
            .first { String(describing: type(of: $0)).contains("TerminalScrollDriver") })
        let terminalNarrow = terminal.bounds.width
        stage.size = CGSize(width: 900, height: 700)
        await settle(host)
        XCTAssertEqual(terminal.bounds.width, terminalNarrow + 100, accuracy: 2, "盖在上面的终端照常跟着容器")
        XCTAssertEqual(recordWidth(), coveredWidth, accuracy: 1)
        stage.size = CGSize(width: 800, height: 700)
        await settle(host)

        // 切回记录：跟上此刻的宽度（比被盖住前窄了 100）。
        tab.setShowsTerminal(run.id, false)
        await settle(host, .milliseconds(600))
        XCTAssertEqual(recordWidth(), coveredWidth - 100, accuracy: 2, "露出来：跟上此刻的宽度")
    }

    /// 终端标签页的 Agent 对话：第一次切到 Agent 才挂上（多数标签页从没用过它），之后常驻；切回终端后它藏在下面，
    /// 容器变尺寸时不动，再切到 Agent 才跟上。
    /// 实机录制里它是每一遍重排中排在最前面的我们自己的视图（`MAgentComposer` / `MobileAgentChat`）：
    /// 每个终端标签页、Code 标签页里每个跑着的会话都挂着一份。
    func testAgentChatIsMountedOnFirstUseAndFrozenWhileHidden() async throws {
        defer { MobileProbeWindow.closeAll() }
        let suite = "CoveredLayersFreezeTests.agent.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        container.mainContext.insert(MobileFakeAgent.provider())
        try container.mainContext.save()
        let profile = try XCTUnwrap(MobileFixtures.firstServer(in: container))
        let relay = HostKeyChallengeRelay()
        let (tab, _) = MobileFakeTerminal.tab(host: profile, .transcript("ready\r\n"))
        tab.controller.start(profile: profile, container: container, relay: relay)
        await MobileFakeTerminal.waitUntilConnected(tab.controller)
        defer { tab.controller.close() }
        let store = MobileStore()
        store.showWorkspace = true

        let stage = Stage(CGSize(width: 440, height: 700))
        let (_, host) = MobileProbeWindow.make(size: CGSize(width: 1100, height: 1100), rootView: Sized(stage: stage, content:
            TerminalSessionBody(tab: tab, isActive: true, isFocused: false, onClose: {})
                .environment(store)
                .environment(relay)
                .environment(MobileWorkspace())
                .modelContainer(container)
                .defaultAppStorage(defaults)
                .environment(\.agentCommandExecutorFactory, .none)
                .environment(\.mAccent, M.accentInk)))
        await settle(host, .milliseconds(500))
        // Agent 对话的消息列表：不是终端自己的滚动视图、又有一屏那么大的（键盘条的横向滚动条很矮）。
        func isTerminal(_ view: UIView) -> Bool { String(describing: type(of: view)).contains("TerminalScrollDriver") }
        func chatList() -> UIScrollView? {
            views(UIScrollView.self, in: host.view).first { !isTerminal($0) && $0.bounds.height > 200 }
        }
        let terminal = try XCTUnwrap(views(UIScrollView.self, in: host.view).first(where: isTerminal))
        XCTAssertNil(chatList(), "没用过 Agent：对话这一层不挂")

        tab.mode = .agent
        await settle(host, .milliseconds(500))
        let chat = try XCTUnwrap(chatList(), "切到 Agent：对话挂上了")
        XCTAssertEqual(chat.bounds.width, 440, accuracy: 1)
        stage.size = CGSize(width: 500, height: 700)
        await settle(host)
        XCTAssertEqual(chat.bounds.width, 500, accuracy: 1, "看着 Agent：跟着容器")

        // 切回终端：对话还挂着（滚动位置、展开的块都在），但不跟着容器重排。
        tab.mode = .terminal
        await settle(host, .milliseconds(500))
        XCTAssertNotNil(chat.window, "切回终端：对话还挂着，是同一个视图")
        stage.size = CGSize(width: 800, height: 400)
        await settle(host)
        XCTAssertEqual(chat.bounds.width, 500, accuracy: 1, "藏在终端下面：不跟着容器重排")
        XCTAssertGreaterThan(terminal.bounds.width, 700, "看着的终端照常跟着容器")
        stage.size = CGSize(width: 600, height: 700)
        await settle(host)
        XCTAssertEqual(chat.bounds.width, 500, accuracy: 1, "再变一次也不动")

        tab.mode = .agent
        await settle(host, .milliseconds(500))
        XCTAssertNotNil(chat.window, "还是同一个视图")
        XCTAssertEqual(chat.bounds.width, 600, accuracy: 1, "露出来：跟上此刻的宽度")
    }

    /// 工作区盖在 Code 页上（人在看终端）：Code 页的列表与记录都看不见，容器变尺寸时不动；收起工作区，它们跟上。
    /// 底部标签不在 Code、Code 页上的这台主机不是当前主机时走的是同一个开关（`isActive`）。
    func testCodePageOffScreenIsNotResized() async throws {
        defer { MobileProbeWindow.closeAll() }
        let suite = "CoveredLayersFreezeTests.offscreen.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let profile = try XCTUnwrap(MobileFixtures.firstServer(in: container))
        let relay = HostKeyChallengeRelay()
        let workspace = MobileWorkspace()
        let tab = workspace.openHistory(MobileAgentHistoryFixture.tab(host: profile, source: MobileAgentHistoryFixture.source()))
        _ = await MobileFakeClaudeHistory.settle(tab)
        let model = try XCTUnwrap(tab.connection.history)
        let file = try XCTUnwrap(model.visibleFiles.first { $0.tool == .codex })
        tab.select(file)
        _ = await MobileFakeTerminal.waitUntil { model.transcript?.reachedStart == true }
        defer { tab.close() }
        let store = MobileStore()
        store.tab = .code

        let stage = Stage(CGSize(width: 1000, height: 700))
        let (_, host) = MobileProbeWindow.make(size: CGSize(width: 1100, height: 1100), rootView: Sized(stage: stage, content:
            CodeScreen()
                .environment(store)
                .environment(relay)
                .environment(workspace)
                .modelContainer(container)
                .defaultAppStorage(defaults)
                .environment(\.horizontalSizeClass, .regular)
                .environment(\.mAccent, M.accentInk)))
        await settle(host, .milliseconds(600))
        // 面积最大的两个滚动视图：记录（右边，宽）和会话列表（左边 300pt 宽）。
        func area(_ view: UIView) -> CGFloat { view.bounds.width * view.bounds.height }
        let scrolls = views(UIScrollView.self, in: host.view).sorted { area($0) > area($1) }
        let record = try XCTUnwrap(scrolls.first)
        let list = try XCTUnwrap(scrolls.dropFirst().first { abs($0.bounds.width - 300) < 2 }, "找不到会话列表")
        let shown = (record: record.bounds.size, list: list.bounds.size)

        store.showWorkspace = true
        await settle(host)
        stage.size = CGSize(width: 900, height: 500)
        await settle(host)
        XCTAssertEqual(record.bounds.width, shown.record.width, accuracy: 1, "工作区盖着：记录不跟着容器重排")
        XCTAssertEqual(list.bounds.height, shown.list.height, accuracy: 1, "工作区盖着：列表不跟着容器重排")
        stage.size = CGSize(width: 800, height: 600)
        await settle(host)
        XCTAssertEqual(record.bounds.width, shown.record.width, accuracy: 1, "再变一次也不动")
        XCTAssertEqual(list.bounds.height, shown.list.height, accuracy: 1)

        store.showWorkspace = false
        await settle(host, .milliseconds(500))
        XCTAssertEqual(record.bounds.width, shown.record.width - 200, accuracy: 2, "收起工作区：记录跟上此刻的宽度")
        XCTAssertEqual(list.bounds.height, shown.list.height - 100, accuracy: 2, "收起工作区：列表跟上此刻的高度")
    }
}
