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
        mac.windowsOnLaunch[calculator.id] = (id: 77, app: "计算器", title: "", bounds: CGRect(x: 10, y: 40, width: 400, height: 500))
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
        XCTAssertEqual(launcher.selected, calculator)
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
        XCTAssertTrue(result.message?.contains("辅助功能") == true, result.message ?? "nil")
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

    func test_keyboard_selection_follows_query_and_stops_at_ends() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.apps = [calculator, wechat]
        let launcher = RemoteAppLauncher(client: client)
        await launcher.load()
        XCTAssertEqual(launcher.selected, calculator, "一打开就选中第一个，回车能用")
        launcher.move(by: 1)
        launcher.move(by: 1)
        XCTAssertEqual(launcher.selected, wechat)
        launcher.query = "j"
        XCTAssertEqual(launcher.selected, calculator, "换了查询回到第一个")
        launcher.query = "zzz"
        XCTAssertNil(launcher.selected)
        launcher.move(by: 1)
        XCTAssertNil(launcher.selected)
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

    /// 面板真的渲染出来：输入框拿到焦点、打字就筛选、回车打开选中的。图挂成附件给人眼验收。
    func test_panel_focuses_filters_and_submits() async throws {
        let original = NSApp.appearance
        defer { NSApp.appearance = original }
        for (name, theme) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            NSApp.appearance = NSAppearance(named: name)
            try await checkPanel(theme, expecting: name)
        }
    }

    /// 放在固定深色的窗口里（和远程桌面窗口一样）：面板照样按 App 的主题画。
    private func checkPanel(_ theme: String, expecting appearance: NSAppearance.Name) async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.apps = await RemoteDesktopApps.list()
        mac.appIcons = await RemoteDesktopApps.icons(for: mac.apps.map(\.id))
        let launcher = RemoteAppLauncher(client: client)
        var chosen: [RemoteDesktopApp] = []
        let host = NSHostingView(rootView: ZStack {
            LinearGradient(colors: [.white, .blue], startPoint: .top, endPoint: .bottom)
            RemoteAppLauncherPanel(launcher: launcher, onChoose: { chosen.append($0) }, onClose: {})
        }
        .environment(\.colorScheme, .dark)
        .background { RemoteDesktopDarkWindowAppearance() }
        .frame(width: 760, height: 520))
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                                      styleMask: [.titled], contentView: host, placement: .offScreen)
        defer { window.orderOut(nil) }
        let focused = await waitUntil { window.firstResponder is NSTextView && !launcher.results.isEmpty }
        XCTAssertTrue(focused, "打开面板就能直接打字，焦点在 \(String(describing: window.firstResponder))")
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let iconed = await waitUntil { launcher.icons.count >= 8 }
        XCTAssertTrue(iconed, "露出来的那几行要到了图标")
        attach(host, "launcher-all-\(theme)")
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua)
        XCTAssertEqual(editor.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), appearance,
                       "输入框的光标与选中底色也要跟主题，不然日间是白底白光标")

        editor.insertText("calc", replacementRange: NSRange(location: NSNotFound, length: 0))
        let filtered = await waitUntil { launcher.selected?.id == "/System/Applications/Calculator.app" }
        XCTAssertTrue(filtered, "选中的是 \(launcher.selected?.id ?? "nil")")
        try await Task.sleep(for: .milliseconds(300))
        attach(host, "launcher-query-\(theme)")
        editor.insertNewline(nil)
        let submitted = await waitUntil { !chosen.isEmpty }
        XCTAssertTrue(submitted)
        XCTAssertEqual(chosen.first?.id, "/System/Applications/Calculator.app")
    }

    /// 等窗口的时候：列表整块换成等待的样子、进度条真的在动；取消后回到列表，迟到的结果不作数。
    func test_panel_waiting_animates_and_cancels() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop() }
        mac.apps = [calculator, wechat]
        mac.appIcons = await RemoteDesktopApps.icons(for: [calculator.id])
        mac.windowsOnLaunch[calculator.id] = (id: 77, app: "计算器", title: "", bounds: CGRect(x: 0, y: 0, width: 400, height: 500))
        mac.launchDelay = .milliseconds(1500)
        let launcher = RemoteAppLauncher(client: client)
        var launched: [RemoteDesktopWindowSummary?] = []
        let host = NSHostingView(rootView: ZStack {
            Color.gray
            RemoteAppLauncherPanel(launcher: launcher, onChoose: { app in
                Task { launched.append(await launcher.launch(app, activate: false)) }
            }, onClose: {})
        }.frame(width: 760, height: 520))
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                                      styleMask: [.titled], contentView: host, placement: .offScreen)
        defer { window.orderOut(nil) }
        let ready = await waitUntil { window.firstResponder is NSTextView && launcher.icons[self.calculator.id] != nil }
        XCTAssertTrue(ready)
        func animated(_ layer: CALayer?) -> Bool {
            guard let layer else { return false }
            return layer.animationKeys()?.isEmpty == false || (layer.sublayers ?? []).contains(where: animated)
        }
        XCTAssertFalse(animated(host.layer), "没在等的时候不该有动画")
        (window.firstResponder as? NSTextView)?.insertNewline(nil)
        let waiting = await waitUntil { launcher.launching == self.calculator && animated(host.layer) }
        XCTAssertTrue(waiting, "等待时进度条要在动")
        try await Task.sleep(for: .milliseconds(300))
        attach(host, "launcher-waiting")

        launcher.cancelLaunch()
        XCTAssertNil(launcher.launching)
        let answered = await waitUntil { !launched.isEmpty }
        XCTAssertTrue(answered)
        XCTAssertEqual(launched, [nil], "取消之后 Mac 才回来的窗口不换过去")
        XCTAssertNil(launcher.note)
    }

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
