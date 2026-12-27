import AppKit
import CoreGraphics
import SwiftUI
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 窗口模式里的「打开 App」：搜索排序、等窗口、扫盘，以及经真服务端与真客户端的整条路。
@MainActor
final class RemoteDesktopAppsTests: XCTestCase {
    private let calculator = RemoteDesktopApp(id: "/System/Applications/Calculator.app", name: "计算器", aliases: ["Calculator"])
    private let wechat = RemoteDesktopApp(id: "/Applications/WeChat.app", name: "微信", aliases: ["WeChat"], running: true)

    // MARK: - 端到端

    func test_lists_launches_and_streams_the_new_window() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.apps = [calculator, wechat]
        mac.appIcons = [wechat.id: Data([1, 2]), calculator.id: Data([3])]
        mac.windowsOnLaunch[calculator.id] = calculatorWindow
        XCTAssertTrue(client.supportsDesktopApps)

        let list = try await client.desktopApps()
        XCTAssertEqual(list.apps, [calculator, wechat])
        XCTAssertNil(list.icons, "图标另要，不随列表来")
        let icons = try await client.desktopAppIcons([wechat.id])
        XCTAssertEqual(icons, [wechat.id: Data([1, 2])], "只回要的那几个")

        let session = RemoteDesktopSession(client: client, maxWidth: 2007, maxHeight: 2853)
        defer { session.stop() }
        await session.start()
        XCTAssertTrue(session.supportsApps)

        let launcher = RemoteAppLauncher(client: client)
        await launcher.load()
        launcher.query = "jsq"
        XCTAssertEqual(launcher.results.first, calculator)
        let launched = await launcher.launch(calculator, activate: false)
        let window = try XCTUnwrap(launched, launcher.note ?? "")
        XCTAssertEqual(window.id, 77)
        XCTAssertNil(launcher.launching)
        XCTAssertEqual(mac.launchedApps.map(\.id), [calculator.id])
        XCTAssertEqual(mac.launchedApps.map(\.activate), [false])
        await session.switchWindow(to: window.id)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(session.info?.windowID, 77)
    }

    func test_app_without_window_and_failure_explain_themselves() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.apps = [wechat]
        let launcher = RemoteAppLauncher(client: client)
        var window = await launcher.launch(wechat, activate: true)
        XCTAssertNil(window)
        XCTAssertTrue(launcher.note?.contains("没有显示窗口") == true, launcher.note ?? "nil")

        mac.launchFailure = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "已损坏"])
        window = await launcher.launch(wechat, activate: true)
        XCTAssertNil(window)
        XCTAssertTrue(launcher.note?.contains("已损坏") == true, launcher.note ?? "nil")
    }

    func test_mac_refuses_when_off_view_only_locked_or_unknown_path() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.apps = [wechat]

        // 只认自己列得出来的：不能拿任意路径让它打开。
        var result = try await client.launchDesktopApp("/tmp/evil.app", activate: true)
        XCTAssertTrue(result.message?.contains("找不到") == true, result.message ?? "nil")
        mac.screenLocked = true
        result = try await client.launchDesktopApp(wechat.id, activate: true)
        XCTAssertTrue(result.message?.contains("已锁定") == true, result.message ?? "nil")
        mac.screenLocked = false
        mac.canControl = false
        result = try await client.launchDesktopApp(wechat.id, activate: true)
        XCTAssertEqual(result.message, RemoteDesktopPermissions.viewOnlyNote)
        mac.canControl = true
        mac.enabled = false
        result = try await client.launchDesktopApp(wechat.id, activate: true)
        XCTAssertTrue(result.message?.contains("未开启远程桌面") == true, result.message ?? "nil")
        let list = try await client.desktopApps()
        XCTAssertTrue(list.apps.isEmpty)
        XCTAssertNotNil(list.message)
        XCTAssertTrue(mac.launchedApps.isEmpty, "四种情况都不该真的去打开")
    }

    func test_old_mac_gets_no_app_request() async throws {
        let (server, _, client) = try await makeRig(features: RemoteConstants.localFeatures.filter { $0 != RemoteFeature.desktopApps })
        defer { server.stop() }
        XCTAssertFalse(client.supportsDesktopApps)
        do {
            _ = try await client.desktopApps()
            XCTFail("老 Mac 上应直接报版本太旧")
        } catch RemoteAttachError.rejected(let message) {
            XCTAssertTrue(message.contains("版本太旧"), message)
        }
        XCTAssertEqual(client.state, .connected, "没发出去，连接不会被老 Mac 断开")
    }

    // MARK: - 窗口墙

    /// 墙上摆什么：没打字时是窗口加在跑但没有窗口的 App，打了字把没启动的也找出来（2026-12-19 user）。
    func test_wall_offers_apps_without_windows() {
        let tool = RemoteDesktopApp(id: "/Applications/Tool.app", name: "小工具", running: true, menuBarOnly: true)
        let notes = RemoteDesktopApp(id: "/System/Applications/Notes.app", name: "备忘录", aliases: ["Notes"], running: true)
        let apps = [calculator, wechat, tool, notes]
        let search = RemoteAppSearch(apps)
        let windows = [RemoteDesktopWindowSummary(id: 1, app: "微信", title: "聊天", width: 800, height: 600),
                       RemoteDesktopWindowSummary(id: 2, app: "Xcode", title: "calc.swift", width: 800, height: 600),
                       RemoteDesktopWindowSummary(id: 3, app: "微信", title: "图片", width: 400, height: 300)]
        func items(_ query: String) -> [RemoteWindowWallContent.Item] {
            RemoteWindowWallContent(windows: windows, matched: search.results(query), query: query).items
        }
        XCTAssertEqual(items(""), [.window(1), .window(3), .window(2), .app(notes.id)],
                       "有窗口的、没启动的、菜单栏小工具都不单摆")
        XCTAssertEqual(items("  "), items(""))
        XCTAssertEqual(items("calc"), [.window(2), .app(calculator.id)], "标题对得上的窗口在前，没启动的 App 在后")
        XCTAssertEqual(items("wx"), [.window(1), .window(3)], "窗口也能按拼音、别名找到；已经有窗口就不再单摆 App")
        XCTAssertEqual(items("小工具"), [.app(tool.id)], "指名要找的照给")
        XCTAssertEqual(items("没有这个"), [])
        XCTAssertEqual(RemoteWindowWallContent(windows: windows, matched: [], query: "xcode").items, [.window(2)], "老 Mac 列不出 App 时照常搜窗口")

        // 同名的两个（正式版和测试版）按进程认：一个有窗口，不能把另一个也藏了。
        let release = RemoteDesktopApp(id: "/Applications/Xcode.app", name: "Xcode", running: true, pid: 10)
        let beta = RemoteDesktopApp(id: "/Applications/Xcode-beta.app", name: "Xcode", running: true, pid: 11)
        let one = [RemoteDesktopWindowSummary(id: 9, app: "Xcode", title: "", width: 800, height: 600, pid: 10)]
        XCTAssertEqual(RemoteWindowWallContent(windows: one, matched: [release, beta], query: "").items, [.window(9), .app(beta.id)])
    }

    /// 打开就能直接打字，搜到没启动的 App，回车打开它、拿到它的窗口。
    func test_wall_types_finds_and_opens_an_app_that_is_not_running() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.apps = [calculator, wechat]
        mac.windows = [(id: 42, app: "微信", title: "聊天", bounds: CGRect(x: 0, y: 30, width: 900, height: 600))]
        mac.windowsOnLaunch[calculator.id] = calculatorWindow
        let wall = try makeWall(client)
        defer { wall.panel.dismiss() }
        let ready = await waitUntil { !wall.model.launcher.results.isEmpty && wall.panel.firstResponder is NSTextView }
        XCTAssertTrue(ready, "只有一个窗口也有搜索框，焦点在 \(String(describing: wall.panel.firstResponder))")
        XCTAssertEqual(wall.model.selection, .window(42))
        let top = wall.panel.frame.maxY

        let editor = try XCTUnwrap(wall.panel.firstResponder as? NSTextView)
        editor.insertText("jsq", replacementRange: NSRange(location: NSNotFound, length: 0))
        let found = await waitUntil { wall.model.selection == .app(self.calculator.id) }
        XCTAssertTrue(found, "\(wall.model.content.items)")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wall.panel.frame.maxY, top, accuracy: 0.5, "筛选时上沿不动，搜索框不跳")
        try press(36, in: wall.panel)
        let opened = await waitUntil { wall.picked() == [77] }
        XCTAssertTrue(opened, "\(wall.picked()) \(wall.model.launcher.note ?? "")")
        XCTAssertEqual(mac.launchedApps.map(\.id), [calculator.id])
        XCTAssertFalse(wall.panel.isVisible, "拿到窗口就收起")
    }

    /// 等窗口的时候进度条在动；按 Esc 先是不等了、回到列表，再按一次才收起。
    func test_wall_escape_cancels_the_launch_first() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.apps = [calculator]
        mac.launchDelay = .milliseconds(1000)
        mac.windowsOnLaunch[calculator.id] = calculatorWindow
        let wall = try makeWall(client)
        defer { wall.panel.dismiss() }
        _ = await waitUntil { !wall.model.launcher.results.isEmpty }
        wall.model.query = "calc"
        func animated(_ layer: CALayer?) -> Bool {
            guard let layer else { return false }
            return layer.animationKeys()?.isEmpty == false || (layer.sublayers ?? []).contains(where: animated)
        }
        try press(36, in: wall.panel)
        let launching = await waitUntil { wall.model.launcher.launching == self.calculator && animated(wall.panel.contentView?.layer) }
        XCTAssertTrue(launching, "等待时进度条要在动")
        try press(53, in: wall.panel)
        XCTAssertNil(wall.model.launcher.launching)
        XCTAssertTrue(wall.panel.isVisible)
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(wall.picked(), [], "迟到的窗口不作数")
        try press(53, in: wall.panel)
        XCTAssertFalse(wall.panel.isVisible)
    }

    /// 真的 App 列表与图标摆出来的样子，挂成附件给人眼验收：没打字、打了字、什么都没搜到。
    func test_wall_renders_windows_and_apps() async throws {
        let original = NSApp.appearance
        defer { NSApp.appearance = original }
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.apps = await RemoteDesktopApps.list()
        mac.appIcons = await RemoteDesktopApps.icons(for: mac.apps.map(\.id))
        mac.windows = [(id: 42, app: "Chrome", title: "一个标题特别特别长的窗口用来看截断是什么样子的", bounds: CGRect(x: 0, y: 30, width: 900, height: 600)),
                       (id: 43, app: "Xcode", title: "", bounds: CGRect(x: 0, y: 30, width: 1400, height: 800)),
                       (id: 44, app: "设置", title: "蓝牙", bounds: CGRect(x: 0, y: 30, width: 740, height: 1200))]
        for (theme, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            NSApp.appearance = NSAppearance(named: theme)
            let model = RemoteWindowWallModel(client: client)
            var height: CGFloat = 0
            let actions = RemoteWindowWallActions(current: .window(43), onPick: { _ in }, onOpenScreen: {}, onOpenInNewWindow: { _ in })
            let host = NSHostingView(rootView: RemoteWindowWall(model: model, width: 1400, maxHeight: 900, actions: actions,
                                                                onChoose: { _, _ in }, onOpenScreen: {}, onHeight: { height = $0 }))
            let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
                                          styleMask: [.titled], contentView: host, placement: .offScreen)
            defer { window.orderOut(nil) }
            model.reload()
            _ = await waitUntil { !model.launcher.results.isEmpty }
            for (query, label) in [("", "blank"), ("c", "query"), ("zzzz", "none")] {
                model.query = query
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertGreaterThan(height, 100)
                window.setContentSize(NSSize(width: 1400, height: height))
                try await Task.sleep(for: .milliseconds(200))
                attach(host, "wall-\(label)-\(name)")
            }
        }
    }

    /// 四周的留白画自己的淡阴影，点在上面等于点在墙外面。
    func test_wall_draws_its_own_shadow_and_closes_on_a_click_there() async throws {
        let (server, _, client) = try await makeRig()
        defer { server.stop() }
        let wall = try makeWall(client)
        defer { wall.panel.dismiss() }
        XCTAssertFalse(wall.panel.hasShadow, "系统的窗口阴影自带一圈深色的线，边框会显得很重")
        func click(_ point: NSPoint) throws {
            wall.panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: wall.panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        try click(NSPoint(x: RemoteOverlayShadow.insets.left + 30, y: RemoteOverlayShadow.insets.bottom + 5))
        XCTAssertTrue(wall.panel.isVisible)
        try click(NSPoint(x: 5, y: wall.panel.frame.height / 2))
        XCTAssertFalse(wall.panel.isVisible)
    }

    private let calculatorWindow = (id: UInt32(77), app: "计算器", title: "", bounds: CGRect(x: 10, y: 40, width: 400, height: 500))

    private func makeWall(_ client: RemoteMacClient) throws -> (panel: RemoteWindowWallPanel, model: RemoteWindowWallModel, picked: () -> [UInt32]) {
        let model = RemoteWindowWallModel(client: client)
        var picked: [UInt32] = []
        let panel = RemoteWindowWallPanel(model: model, screen: try XCTUnwrap(NSScreen.main),
                                          actions: .init(onPick: { picked.append($0.id) }, onOpenScreen: {}))
        panel.alphaValue = 0 // 面板自己摆在屏幕正中，别闪到人眼前
        panel.ignoresMouseEvents = true
        panel.orderFront(nil)
        model.reload()
        return (panel, model, { picked })
    }

    private func press(_ code: UInt16, in panel: RemoteWindowWallPanel) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: panel.windowNumber, context: nil, characters: "",
                                                   charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        XCTAssertTrue(panel.handle(event))
    }

    func test_wire_numbers() {
        XCTAssertEqual(RemoteMessage.Kind.desktopApps.rawValue, 81)
        XCTAssertEqual(RemoteMessage.Kind.desktopAppList.rawValue, 82)
        XCTAssertEqual(RemoteMessage.Kind.desktopAppLaunch.rawValue, 83)
        XCTAssertEqual(RemoteMessage.Kind.desktopAppLaunchResult.rawValue, 84)
        XCTAssertEqual(RemoteFeature.desktopApps, "desktop-apps")
    }

    // MARK: - 搜索

    func test_search_ranks_like_spotlight() {
        func app(_ name: String, _ aliases: String...) -> RemoteDesktopApp {
            RemoteDesktopApp(id: "/Applications/\(aliases.first ?? name).app", name: name, aliases: aliases)
        }
        let search = RemoteAppSearch([app("Barcode"), app("Visual Studio Code"), app("Xcode"), app("Codex"),
                                      app("微信", "WeChat"), app("企业微信", "WeCom"), app("DingTalk"), app("Café")])
        func names(_ query: String) -> [String] { search.results(query).map(\.name) }
        XCTAssertEqual(names("code"), ["Codex", "Visual Studio Code", "Barcode", "Xcode"], "开头 → 后面某个词 → 中间")
        XCTAssertEqual(names("xcode").first, "Xcode")
        XCTAssertEqual(names("vsc"), ["Visual Studio Code"], "首字母")
        XCTAssertEqual(names("studio c"), ["Visual Studio Code"], "空格不碍事")
        XCTAssertEqual(names("wx"), ["微信"], "拼音首字母")
        XCTAssertEqual(names("weixin"), ["微信", "企业微信"], "全拼，开头的在前")
        XCTAssertEqual(names("微信"), ["微信", "企业微信"])
        XCTAssertEqual(names("wechat"), ["微信"], "文件名也能搜到")
        XCTAssertEqual(names("talk"), ["DingTalk"], "驼峰")
        XCTAssertEqual(names("cafe"), ["Café"])
        XCTAssertEqual(names("  ").count, 8, "空白查询给全部")
        XCTAssertTrue(names("zzz").isEmpty)
    }

    // MARK: - 等窗口

    private let fast = RemoteDesktopApps.WaitTiming(poll: .milliseconds(5), activateAfter: .milliseconds(60), limit: .milliseconds(400))

    private func window(_ id: UInt32) -> RemoteDesktopWindowSummary {
        RemoteDesktopWindowSummary(id: id, app: "App", title: "", width: 800, height: 600)
    }

    func test_wait_skips_splash_window() async throws {
        var polls = 0
        let found = try await RemoteDesktopApps.waitForWindow(activate: true, timing: fast, open: { _ in }, windows: {
            polls += 1
            return polls < 3 ? [] : polls == 3 ? [self.window(1)] : [self.window(2)]
        })
        XCTAssertEqual(found?.id, 2, "闪一下就换掉的窗口不算")
    }

    func test_wait_activates_when_background_launch_shows_nothing() async throws {
        var activations: [Bool] = []
        let found = try await RemoteDesktopApps.waitForWindow(activate: false, timing: fast, open: { activations.append($0) },
                                                              windows: { activations.contains(true) ? [self.window(5)] : [] })
        XCTAssertEqual(found?.id, 5)
        XCTAssertEqual(activations, [false, true], "先不抢前台；一直没有窗口才激活一次")
    }

    func test_wait_gives_up_without_window_and_passes_errors_on() async throws {
        // `open` 一直不返回（系统在问「确定要打开吗」）也要按时收手。
        let none = try await RemoteDesktopApps.waitForWindow(activate: true, timing: fast,
                                                             open: { _ in try await Task.sleep(for: .seconds(3)) }, windows: { [] })
        XCTAssertNil(none)
        do {
            _ = try await RemoteDesktopApps.waitForWindow(activate: true, timing: fast,
                                                          open: { _ in throw CocoaError(.executableNotLoadable) }, windows: { [] })
            XCTFail("打不开要报错")
        } catch { XCTAssertTrue(error is CocoaError) }
    }

    // MARK: - 扫盘

    func test_scan_finds_apps_one_folder_deep_and_skips_background_only() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "apps-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ path: String, _ info: [String: Any]) throws {
            let contents = root.appending(path: path).appending(path: "Contents", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appending(path: "Info.plist"))
        }
        try make("Beta.app", ["CFBundleIdentifier": "t.beta", "CFBundleName": "BetaInner"])
        try make("Vendor/Alpha.app", ["CFBundleIdentifier": "t.alpha"])
        try make("Vendor/Deep/Hidden.app", ["CFBundleIdentifier": "t.deep"])
        try make("Beta.app/Contents/Helper.app", ["CFBundleIdentifier": "t.helper"])
        try make("Daemon.app", ["CFBundleIdentifier": "t.daemon", "LSBackgroundOnly": true])
        let found = RemoteDesktopApps.scan([root])
        XCTAssertEqual(found.map(\.name), ["Alpha", "Beta"], "包里的辅助程序、两层深的、纯后台的都不列")
        XCTAssertEqual(found.last?.aliases, ["BetaInner"])
    }

    /// 真的扫这台 Mac：沙盒里的测试宿主也读得到系统自带的 App。
    func test_lists_this_macs_apps_with_icons() async throws {
        let apps = await RemoteDesktopApps.list()
        let calculator = try XCTUnwrap(apps.first { $0.id.hasSuffix("/Calculator.app") })
        XCTAssertFalse(calculator.name.hasSuffix(".app"))
        XCTAssertTrue(apps.contains(where: \.running), "测试宿主之外总有 App 开着（访达不在这些目录里，但 Xcode / 终端在）")
        XCTAssertNotNil(apps.first { $0.id.hasSuffix("/Safari.app") }, "/Applications 里的 Safari 是隐藏的符号链接，也要列出来")
        XCTAssertEqual(Set(apps.map(\.id)).count, apps.count)
        let icons = await RemoteDesktopApps.icons(for: [calculator.id, "/etc/hosts"])
        XCTAssertEqual(icons.keys.sorted(), [calculator.id], "不是 App 的路径不给图标")
    }

    /// 真的打开「计算器」并等到它的窗口（测试宿主和远控进程一样带沙盒）。会在屏幕上开一个 App、沙盒里又关不掉它，所以默认
    /// 跳过：`TEST_RUNNER_UTERM_LIVE_APP_LAUNCH=1` 打开，跑完自己关计算器。
    func test_live_launch_returns_the_real_window() async throws {
        guard ProcessInfo.processInfo.environment["UTERM_LIVE_APP_LAUNCH"] != nil else {
            throw XCTSkip("设置 TEST_RUNNER_UTERM_LIVE_APP_LAUNCH=1 才真的打开 App")
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let id = "/System/Applications/Calculator.app"
        let launched = try await RemoteDesktopApps.launch(id: id, activate: false)
        let window = try XCTUnwrap(launched, "计算器打开了但没等到窗口")
        XCTAssertNotNil(RemoteDesktopWindows.entry(id: window.id))
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front, "不该抢走当前 App")
        let apps = await RemoteDesktopApps.list()
        XCTAssertEqual(apps.first { $0.id == id }?.running, true)
    }

    // MARK: - 面板

    private func attach(_ view: NSView, _ name: String) {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - 夹具

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private func makeRig(features: [String] = RemoteConstants.localFeatures)
        async throws -> (RemoteHostServer, FakeDesktopMac, RemoteMacClient) {
        let mac = FakeDesktopMac()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      localFeatures: features, desktopEnvironment: mac.environment())
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready, "服务端没起来：\(server.status)")
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: identity)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        return (server, mac, client)
    }
}
