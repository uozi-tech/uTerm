import CryptoKit
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 远程解锁 / 帘幕的端到端（回环）：真实的 `RemoteHostServer` / 加密链路 / 手机侧 `RemoteMacClient` +
/// `RemoteDesktopSession`，只有「屏幕控制」换成 `FakeScreenController`（不碰真实锁屏、gamma、事件）。
@MainActor
final class RemoteDesktopUnlockTests: XCTestCase {
    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func makeServer(_ mac: FakeDesktopMac) async throws -> RemoteHostServer {
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: mac.environment())
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready, "服务端没起来：\(server.status)")
        return server
    }

    private func makeClient(_ server: RemoteHostServer) async throws -> RemoteMacClient {
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: identity)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        return client
    }

    private func startSession(_ client: RemoteMacClient) async -> RemoteDesktopSession {
        let session = RemoteDesktopSession(client: client, maxWidth: 1206, maxHeight: 2622)
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        return session
    }

    // MARK: - 能力门控

    /// 能力与开关无关（能力只在握手时交换一次，随开关增减的话，开关打开后已有连接永远看不到入口）；
    /// 开关关着时状态里 `unlockAvailable` 为 false，解锁请求被拒；打开开关后立刻推新状态，无需重连。
    func test_setting_off_blocks_unlock_and_turning_on_takes_effect_without_reconnect() async throws {
        let mac = FakeDesktopMac()
        mac.unlockEnabled = false
        mac.screen.locked = true
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsUnlock, "能力应始终声明")
        let session = await startSession(client)
        defer { session.stop() }
        let lockedButOff = await waitUntil { session.screen.locked && !session.screen.unlockAvailable }
        XCTAssertTrue(lockedButOff)

        let refused = await session.unlock(password: "x")
        XCTAssertEqual(refused, .notAllowed)
        XCTAssertEqual(mac.screen.unlockCalls, 0)

        mac.unlockEnabled = true
        server.desktopSettingsChanged()
        let available = await waitUntil { session.screen.unlockAvailable }
        XCTAssertTrue(available, "打开开关后不重连也应可用")
        let outcome = await session.unlock(password: "hunter2")
        XCTAssertEqual(outcome, .unlocked)
    }

    /// 锁屏时两端显示什么（`lockPrompt`）：没开远程解锁只在底部提示一句、不挡画面；开了才盖解锁入口；
    /// 正在放时没有状态遮罩；流停了不再叠锁屏提示。
    func test_lock_prompt_follows_the_unlock_setting() async throws {
        let mac = FakeDesktopMac()
        mac.unlockEnabled = false
        mac.screen.locked = true
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        let lockedButOff = await waitUntil { session.screen.locked && !session.screen.unlockAvailable }
        XCTAssertTrue(lockedButOff)
        let firstFrame = await waitUntil { !session.awaitingFirstFrame }
        XCTAssertTrue(firstFrame)

        guard case .caption(let text) = session.lockPrompt(macName: "测试 Mac") else {
            return XCTFail("没开远程解锁：只在底部提示")
        }
        XCTAssertTrue(text.contains("允许远程解锁"))
        XCTAssertNil(session.notice(macName: "测试 Mac", showsClose: true), "正在放时不盖遮罩")
        XCTAssertFalse(session.screen.canToggleCurtain(supportsUnlock: session.supportsUnlock), "锁着不能切帘幕")

        mac.unlockEnabled = true
        server.desktopSettingsChanged()
        let available = await waitUntil { session.screen.unlockAvailable }
        XCTAssertTrue(available)
        XCTAssertEqual(session.lockPrompt(macName: "测试 Mac"), .unlock)

        session.stop()
        XCTAssertEqual(session.lockPrompt(macName: "测试 Mac"), .none, "流停了：锁屏状态是旧值，不再叠一层")
    }

    /// 锁着却没有自动解锁时要说明原因（2026-12-19 user：「为什么连接本机的时候，没有自动解锁」，其实是那台 Mac 没装
    /// 「锁屏接入」插件，手机上什么都没说）。没装、要更新各说各的；插件正常或没查到就不说。
    func test_unlock_screen_explains_why_it_did_not_unlock_by_itself() async throws {
        let cases: [(RemoteLockUnlockInstallState?, RemoteDesktopAutoUnlockIssue?)] = [
            (.notInstalled, .pluginMissing), (.outdated, .pluginOutdated), (.installed, nil), (nil, nil),
        ]
        for (plugin, issue) in cases {
            let mac = FakeDesktopMac()
            mac.screen.locked = true
            mac.screen.passwordlessState = plugin
            mac.screen.autoUnlockSucceeds = false
            let server = try await makeServer(mac)
            defer { server.stop() }
            let client = try await makeClient(server)
            defer { client.disconnect() }
            let session = await startSession(client)
            defer { session.stop() }
            let lockedAvail = await waitUntil { session.screen.locked && session.screen.unlockAvailable }
            XCTAssertTrue(lockedAvail)
            XCTAssertEqual(session.screen.autoUnlockIssue, issue, "插件 \(String(describing: plugin))")
            let hint = session.autoUnlockHint(macName: "测试 Mac")
            XCTAssertEqual(hint != nil, issue != nil)
            if let hint { XCTAssertTrue(hint.contains("测试 Mac"), hint) }
        }
    }

    /// 开流时没查过插件的两种情况（看着的时候才锁上、锁着时才打开「允许远程解锁」）：查完补推一次。
    func test_unlock_hint_arrives_when_remote_unlock_is_turned_on_while_locked() async throws {
        let mac = FakeDesktopMac()
        mac.unlockEnabled = false
        mac.screen.locked = true
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        let lockedButOff = await waitUntil { session.screen.locked && !session.screen.unlockAvailable }
        XCTAssertTrue(lockedButOff)
        XCTAssertNil(session.screen.autoUnlockIssue, "没开远程解锁时说的是另一件事")
        XCTAssertNil(session.autoUnlockHint(macName: "测试 Mac"))

        mac.unlockEnabled = true
        server.desktopSettingsChanged()
        let explained = await waitUntil { session.screen.autoUnlockIssue == .pluginMissing }
        XCTAssertTrue(explained)
        XCTAssertNotNil(session.autoUnlockHint(macName: "测试 Mac"))

        // 解开之后就不再说了。
        let outcome = await session.unlock(password: "hunter2")
        XCTAssertEqual(outcome, .unlocked)
        let cleared = await waitUntil { !session.screen.locked && session.screen.autoUnlockIssue == nil }
        XCTAssertTrue(cleared)
        XCTAssertNil(session.autoUnlockHint(macName: "测试 Mac"))
    }

    /// 老 Mac 不带这个键；以后的 Mac 说出不认识的原因时照常解码、只是不提示。
    func test_auto_unlock_issue_tolerates_old_and_newer_macs() throws {
        func decode(_ json: String) throws -> RemoteDesktopScreenState {
            try JSONDecoder().decode(RemoteDesktopScreenState.self, from: Data(json.utf8))
        }
        let base = #"{"locked":true,"curtained":false,"unlockAvailable":true"#
        XCTAssertNil(try decode(base + "}").autoUnlockIssue)
        XCTAssertEqual(try decode(base + #","autoUnlockIssue":"pluginMissing"}"#).autoUnlockIssue, .pluginMissing)
        let newer = try decode(base + #","autoUnlockIssue":"somethingNew"}"#).autoUnlockIssue
        XCTAssertEqual(newer, .other)
        XCTAssertNil(newer?.hint(macName: "测试 Mac"))
        let plain = try JSONEncoder().encode(RemoteDesktopScreenState(locked: false, curtained: false, unlockAvailable: true))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("autoUnlockIssue"), "没有原因时不占字节")
    }

    func test_unlock_feature_offered_when_setting_on() async throws {
        let mac = FakeDesktopMac()
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsUnlock)
    }

    // MARK: - 锁屏状态推送

    func test_locked_state_is_pushed_on_start() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = true
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        let lockedAvail = await waitUntil { session.screen.locked && session.screen.unlockAvailable }
        XCTAssertTrue(lockedAvail)
    }

    // MARK: - 系统快捷键

    /// 2026-12-26 user：「聚焦搜索也打不开」：那台 Mac 上 ⌘空格是切输入法、聚焦搜索是 ⌃空格。Mac 报实际绑定，主控端照着按；
    /// 看着的时候改了也跟上；老 Mac 不报就用默认键。
    func test_system_actions_use_the_shortcuts_bound_on_the_mac() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = false
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        XCTAssertEqual(session.strokes(for: .spotlight)?.first?.modifiers, .command)

        mac.systemShortcuts = [RemoteSystemAction.spotlight.rawValue: RemoteSystemShortcut(code: 49, modifiers: RemoteKeyModifiers.control.rawValue),
                               RemoteSystemAction.showDesktop.rawValue: RemoteSystemShortcut(code: 103, modifiers: 0, enabled: false)]
        let followed = await waitUntil { session.strokes(for: .spotlight)?.first?.modifiers == .control }
        XCTAssertTrue(followed)
        XCTAssertNil(session.strokes(for: .showDesktop), "关掉了")
        XCTAssertEqual(session.strokes(for: .missionControl)?.first?.code, RemoteKeyMap.Key.up, "没报的用默认键")
    }

    /// 从系统里真的读得出来：每一项都有，修饰键认得全。
    func test_reads_the_bindings_from_the_system() throws {
        let shortcuts = try XCTUnwrap(RemoteSystemHotKeys.current())
        XCTAssertEqual(Set(shortcuts.keys), Set(RemoteSystemAction.allCases.map(\.rawValue)))
        XCTAssertEqual(RemoteSystemHotKeys.modifiers(0x140000), [.control, .command])
        XCTAssertEqual(RemoteSystemHotKeys.modifiers(0x8A0000), [.shift, .option, .function])
    }

    // MARK: - 菜单栏高度

    /// 开流就报，App 进出全屏（菜单栏收走 / 回来）跟着变，锁屏上没有。
    func test_menu_bar_height_follows_the_mac() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = false
        mac.menuBarHeights = [mac.display.id: 30]
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        let shown = await waitUntil { session.menuBarHeight == 30 }
        XCTAssertTrue(shown)

        mac.menuBarHeights = [:]
        let hidden = await waitUntil { session.menuBarHeight == 0 }
        XCTAssertTrue(hidden, "App 全屏")
        mac.menuBarHeights = [mac.display.id: 37]
        let back = await waitUntil { session.menuBarHeight == 37 }
        XCTAssertTrue(back)

        mac.screen.locked = true
        let locked = await waitUntil { session.screen.locked && session.menuBarHeight == 0 }
        XCTAssertTrue(locked, "锁屏上没有菜单栏")
    }

    func test_menu_bar_height_is_optional_on_the_wire() throws {
        let old = #"{"locked":false,"curtained":false,"unlockAvailable":true}"#
        XCTAssertNil(try JSONDecoder().decode(RemoteDesktopScreenState.self, from: Data(old.utf8)).menuBarHeight)
        var state = RemoteDesktopScreenState(locked: false, curtained: false, unlockAvailable: true)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(state), as: UTF8.self).contains("menuBarHeight"))
        state.menuBarHeight = 30
        XCTAssertEqual(try JSONDecoder().decode(RemoteDesktopScreenState.self, from: JSONEncoder().encode(state)), state)
    }

    /// 认菜单栏的规则：每块屏一条、贴着顶边、和屏一样宽。
    func test_menu_bar_is_recognised_in_the_window_list() {
        func bar(_ bounds: CGRect, app: String = "Window Server", layer: Int = 24) -> RemoteDesktopWindows.Entry {
            RemoteDesktopWindows.Entry(id: 1, pid: 1, app: app, title: "Menubar", bounds: bounds, layer: layer, alpha: 1)
        }
        let main = CGRect(x: 0, y: 0, width: 1280, height: 900), second = CGRect(x: 1280, y: 0, width: 1920, height: 1080)
        let bars = [bar(CGRect(x: 1280, y: 0, width: 1920, height: 24)), bar(CGRect(x: 0, y: 0, width: 1280, height: 37))]
        XCTAssertEqual(RemoteDesktopWindows.menuBarHeight(on: main, in: bars), 37)
        XCTAssertEqual(RemoteDesktopWindows.menuBarHeight(on: second, in: bars), 24)
        XCTAssertNil(RemoteDesktopWindows.menuBarHeight(on: main, in: []), "App 全屏")
        XCTAssertNil(RemoteDesktopWindows.menuBarHeight(on: main, in: [bar(CGRect(x: 0, y: -20, width: 1280, height: 37))]),
                     "自动隐藏的正在滑出来")
        XCTAssertNil(RemoteDesktopWindows.menuBarHeight(on: main, in: [
            bar(CGRect(x: 0, y: 0, width: 1280, height: 37), app: "Notes"),
            bar(CGRect(x: 0, y: 0, width: 1280, height: 37), layer: 0),
        ]), "别的程序的窗口")
    }

    // MARK: - 解锁

    func test_unlock_with_correct_password_enters_curtain() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = true
        mac.screen.unlockSucceeds = true
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        let becameLocked = await waitUntil { session.screen.locked }
        XCTAssertTrue(becameLocked)

        let outcome = await session.unlock(password: "hunter2")
        XCTAssertEqual(outcome, .unlocked)
        XCTAssertEqual(mac.screen.unlockCalls, 1)
        XCTAssertEqual(mac.screen.curtainHistory, [true], "解锁成功后应自动进入帘幕")
        let unlockedCurtained = await waitUntil { !session.screen.locked && session.screen.curtained }
        XCTAssertTrue(unlockedCurtained)
    }

    func test_unlock_that_leaves_the_mac_locked_is_not_called_a_wrong_password() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = true
        mac.screen.unlockSucceeds = false
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        let becameLocked = await waitUntil { session.screen.locked }
        XCTAssertTrue(becameLocked)

        let outcome = await session.unlock(password: "wrong")
        XCTAssertEqual(outcome, .stillLocked, "Mac 读不到锁屏拒绝密码的信号，只能说仍锁着")
        XCTAssertFalse(mac.screen.isCurtained, "解锁失败不进帘幕")
    }

    /// 截图选区等抓着键盘：Mac 不输密码，告诉手机是键盘被占着（手机声明了 `desktopUnlockOutcomes`）。
    func test_blocked_keyboard_is_reported_as_such() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = true
        mac.screen.inputBlocked = true
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        let becameLocked = await waitUntil { session.screen.locked }
        XCTAssertTrue(becameLocked)

        let outcome = await session.unlock(password: "pw")
        XCTAssertEqual(outcome, .inputBlocked)
        XCTAssertFalse(mac.screen.isCurtained, "没解开：撤掉临时帘幕")
    }

    /// 老手机不认 `inputBlocked`（整条结果解不开会等到超时），Mac 对它退回 `stillLocked`。
    func test_old_peer_gets_still_locked_instead_of_input_blocked() {
        XCTAssertEqual(RemoteHostConnection.unlockOutcome(.inputBlocked, peerKnowsBlocked: false), .stillLocked)
        XCTAssertEqual(RemoteHostConnection.unlockOutcome(.inputBlocked, peerKnowsBlocked: true), .inputBlocked)
        XCTAssertEqual(RemoteHostConnection.unlockOutcome(.stillLocked, peerKnowsBlocked: true), .stillLocked)
        XCTAssertEqual(RemoteHostConnection.unlockOutcome(.unlocked, peerKnowsBlocked: false), .unlocked)
        XCTAssertEqual(RemoteDesktopUnlockResult.Outcome.stillLocked.rawValue, "rejected", "线上值不能变，老手机认的是它")
    }

    /// 只有铺满屏的截图遮罩才算占着键盘；截完图的小缩略图、别的程序的大窗口都不算。
    func test_keyboard_blocker_is_a_full_screen_screenshot_overlay() {
        func window(pid: pid_t, width: Double, height: Double) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid,
             kCGWindowBounds as String: CGRect(x: 0, y: 0, width: width, height: height).dictionaryRepresentation]
        }
        let names: [pid_t: String] = [1: "screencapture", 2: "screencaptureui", 3: "Terminal"]
        let area = 1512.0 * 982
        let find = { (windows: [[String: Any]]) in
            RemoteKeyboardBlocker.blocker(windows: windows, screenArea: area, processName: { names[$0] })
        }
        XCTAssertEqual(find([window(pid: 1, width: 1512, height: 982)]), "screencapture")
        XCTAssertEqual(find([window(pid: 3, width: 1512, height: 982), window(pid: 2, width: 1512, height: 982)]),
                       "screencaptureui")
        XCTAssertNil(find([window(pid: 2, width: 240, height: 160)]), "截完图的缩略图")
        XCTAssertNil(find([window(pid: 3, width: 1512, height: 982)]), "别的程序")
        XCTAssertNil(find([]))
    }

    /// 叫醒锁屏的序列里没有 Esc（锁屏上 Esc 会把刚弹出的输入框收回去），先叫醒再唤出输入框，
    /// 唤出到 ⌘A 之间留足动画时间。
    func test_unlock_preparation_wakes_then_summons_field_without_escape() {
        typealias T = RemoteUnlockTypist
        let steps = T.preparation()
        XCTAssertFalse(steps.contains(.key(T.escape)), "Esc 只在截图选区占着键盘时按")
        XCTAssertEqual(steps.first, .nudgeMouse)
        let summon = try? XCTUnwrap(steps.firstIndex(of: .key(T.delete)))
        let selectAll = try? XCTUnwrap(steps.firstIndex(of: .key(T.keyA, .maskCommand)))
        guard let summon, let selectAll else { return XCTFail("缺唤出或全选") }
        XCTAssertLessThan(summon, selectAll)
        let waited = steps[summon..<selectAll].reduce(0) { total, step in
            if case let .wait(ms) = step { return total + ms }
            return total
        }
        XCTAssertGreaterThanOrEqual(waited, 800, "输入框弹出动画要几百毫秒")
        XCTAssertEqual(steps.last(where: { if case .key = $0 { return true } else { return false } }), .key(T.delete),
                       "最后一下是清空用的 Delete，之后才打密码")
    }

    func test_unlock_rejected_when_not_locked() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = false
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }

        let outcome = await session.unlock(password: "x")
        XCTAssertEqual(outcome, .notLocked)
        XCTAssertEqual(mac.screen.unlockCalls, 0)
    }

    /// 打密码时帘幕是关的（帘幕开着时按键进不了锁屏密码框），回车前挂上：锁屏一消失物理屏已经是黑的。
    func test_curtain_goes_up_after_typing_and_before_submit() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = true
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        let becameLocked = await waitUntil { session.screen.locked }
        XCTAssertTrue(becameLocked)

        _ = await session.unlock(password: "hunter2")
        XCTAssertEqual(mac.screen.curtainedDuringUnlock, [false])
        XCTAssertEqual(mac.screen.curtainedAtSubmit, [true])
        XCTAssertTrue(mac.screen.isCurtained, "解开后进入帘幕")
    }

    /// 手机先手动开了帘幕再解锁：打字时也要临时撤掉；没解开就恢复成开着。
    func test_manual_curtain_is_lifted_while_typing_and_restored_on_failure() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = true
        mac.screen.unlockSucceeds = false
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        let becameLocked = await waitUntil { session.screen.locked }
        XCTAssertTrue(becameLocked)
        session.setCurtain(true)
        let curtained = await waitUntil { mac.screen.isCurtained }
        XCTAssertTrue(curtained)

        let outcome = await session.unlock(password: "hunter2")
        XCTAssertEqual(outcome, .stillLocked)
        XCTAssertEqual(mac.screen.curtainedDuringUnlock, [false])
        let restored = await waitUntil { mac.screen.isCurtained }
        XCTAssertTrue(restored, "没解开：帘幕恢复成解锁前的开着")
    }

    /// 远程解锁后手机手动关了帘幕，结束远控时仍要锁回去。
    func test_remote_unlock_is_locked_back_even_if_curtain_was_turned_off() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = true
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        let becameLocked = await waitUntil { session.screen.locked }
        XCTAssertTrue(becameLocked)
        _ = await session.unlock(password: "hunter2")
        session.setCurtain(false)
        let off = await waitUntil { !mac.screen.isCurtained }
        XCTAssertTrue(off)

        server.endDesktop(reason: "测试结束")
        let lockedBack = await waitUntil { mac.screen.lockScreenCalls == 1 }
        XCTAssertTrue(lockedBack, "远程解锁过就要锁回去，不管帘幕开没开")
        session.stop()
    }

    /// 开关中途被关掉：手机仍能撤掉帘幕（只有开帘幕要求开关打开）。
    func test_curtain_can_be_turned_off_after_setting_is_disabled() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = false
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        defer { session.stop() }
        let ready = await waitUntil { session.screen.unlockAvailable }
        XCTAssertTrue(ready)
        session.setCurtain(true)
        let on = await waitUntil { mac.screen.isCurtained }
        XCTAssertTrue(on)

        mac.unlockEnabled = false
        server.desktopSettingsChanged()
        session.setCurtain(true)  // 关了开关后不能再开……
        session.setCurtain(false) // ……但必须能关
        let off = await waitUntil { !mac.screen.isCurtained }
        XCTAssertTrue(off)
    }

    // MARK: - 结束时锁回去

    func test_curtain_is_locked_back_when_stream_ends() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = true
        let server = try await makeServer(mac)
        defer { server.stop() }
        let client = try await makeClient(server)
        defer { client.disconnect() }
        let session = await startSession(client)
        let becameLocked = await waitUntil { session.screen.locked }
        XCTAssertTrue(becameLocked)
        _ = await session.unlock(password: "hunter2")
        let curtained = await waitUntil { mac.screen.isCurtained }
        XCTAssertTrue(curtained)

        server.endDesktop(reason: "测试结束")
        let lockedBack = await waitUntil { mac.screen.lockScreenCalls == 1 && !mac.screen.isCurtained }
        XCTAssertTrue(lockedBack, "结束时应先锁屏再撤帘幕")
        session.stop()
    }
}
