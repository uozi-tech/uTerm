import CoreGraphics
import XCTest
@testable import uTerm

/// 被控端的程序屏幕会话：截图、动作经程序自己的注入器、写死的拒绝（锁屏 / 验证框 / 安全输入 / 有人在用）、
/// 人插进来时让路。采集与注入是夹具（`FakeDesktopMac`），不动这台机器。
@MainActor
final class RemoteComputerUseSessionTests: XCTestCase {

    private final class IdleTransport: RemoteTransport, @unchecked Sendable {
        func start(queue: DispatchQueue, onEvent: @escaping @Sendable (RemoteTransportEvent) -> Void) {}
        func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {}
        func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {}
        func cancel() {}
    }

    private var sessions: [RemoteComputerUseSession] = []

    override func tearDown() async throws {
        for session in sessions { session.close(reason: .released, notify: false) }
        sessions = []
    }

    private func makeSession(_ mac: FakeDesktopMac, canControl: Bool = true, window: UInt32? = nil,
                             followsMainDisplay: Bool = false,
                             humanInput: RemoteHumanInputClock = RemoteHumanInputClock()) -> RemoteComputerUseSession {
        let environment = mac.environment()
        var target = mac.display
        var title: String?
        if let window, let found = environment.window(window) {
            target = found.display
            title = found.title
        }
        let session = RemoteComputerUseSession(channel: 5, agentName: "claude", deviceName: "测试 MacBook",
                                               canControl: canControl, target: target, targetTitle: title,
                                               followsMainDisplay: followsMainDisplay,
                                               link: RemoteLink(transport: IdleTransport()), environment: environment,
                                               humanInput: humanInput, gate: NSLock())
        sessions.append(session)
        return session
    }

    private func request(_ action: RemoteComputerUseAction, shot: RemoteComputerUseShot? = nil) -> RemoteComputerUseRequest {
        RemoteComputerUseRequest(action: action, settleMillis: 0, screenshotAfter: shot)
    }

    func test_screenshot_reports_target_size_cursor_and_image() async throws {
        let mac = FakeDesktopMac()
        let session = makeSession(mac)
        XCTAssertEqual(session.targetInfo.width, 1512)
        XCTAssertEqual(session.targetInfo.pixelWidth, 3024)
        let (reply, image) = await session.perform(request(.screenshot(RemoteComputerUseShot())))
        XCTAssertNil(reply.error)
        let meta = try XCTUnwrap(reply.image)
        let expected = RemoteComputerUseGeometry.imageSize(native: (3024, 1964), shot: RemoteComputerUseShot())
        XCTAssertEqual(meta.width, expected.width)
        XCTAssertEqual(meta.height, expected.height)
        XCTAssertEqual(image, FakeDesktopMac.fakeImage(width: expected.width, height: expected.height))
        XCTAssertEqual(reply.target?.displayID, 7)
        XCTAssertEqual(try XCTUnwrap(reply.cursor).x, 756.0 / 1512.0, accuracy: 1e-6, "光标按目标归一化")
        XCTAssertEqual(reply.locked, false)
        XCTAssertEqual(reply.humanActive, false)
        XCTAssertTrue(mac.injector.all.isEmpty && mac.agentInjector.all.isEmpty, "截图不注入任何输入")
    }

    func test_click_goes_through_agent_injector_not_the_human_one() async {
        let mac = FakeDesktopMac()
        let session = makeSession(mac)
        let (reply, image) = await session.perform(request(.click(x: 0.25, y: 0.5, button: .left, count: 1, modifiers: []),
                                                          shot: RemoteComputerUseShot()))
        XCTAssertNil(reply.error)
        XCTAssertEqual(mac.agentInjector.all, [
            .move(x: 0.25, y: 0.5),
            .button(.left, down: true, clickCount: 1, x: 0.25, y: 0.5, modifiers: []),
            .button(.left, down: false, clickCount: 1, x: 0.25, y: 0.5, modifiers: []),
        ])
        XCTAssertTrue(mac.injector.all.isEmpty, "人的远程桌面的注入器不碰")
        XCTAssertNotNil(image, "带 screenshotAfter 时顺带截一张")
        XCTAssertEqual(mac.captureRequests.count, 1)
    }

    func test_hard_refusals() async {
        let mac = FakeDesktopMac()
        let session = makeSession(mac)
        let click = RemoteComputerUseAction.click(x: 0.5, y: 0.5, button: .left, count: 1, modifiers: [])

        mac.screenLocked = true
        var (reply, _) = await session.perform(request(click))
        XCTAssertEqual(reply.error?.code, "screen_locked")
        XCTAssertEqual(reply.locked, true)
        mac.screenLocked = false

        mac.authPromptShown = true
        (reply, _) = await session.perform(request(click))
        XCTAssertEqual(reply.error?.code, "auth_prompt")
        mac.authPromptShown = false

        mac.secureInput.value = true
        (reply, _) = await session.perform(request(.type(text: "hunter2")))
        XCTAssertEqual(reply.error?.code, "secure_input")
        (reply, _) = await session.perform(request(click))
        XCTAssertNil(reply.error, "安全输入只拦打字，不拦点按")
        mac.secureInput.value = false

        mac.enabled = false
        (reply, _) = await session.perform(request(.screenshot(.init())))
        XCTAssertEqual(reply.error?.code, "desktop_disabled", "Mac 上关了远程桌面：截图也不给")
        mac.enabled = true

        XCTAssertEqual(mac.agentInjector.all.count, 3, "只有那一次点按真的注入了")
    }

    /// 2026-12-08 两台真机：程序的合成点击能点到 TCC 授权框（「uTerm 想要控制 System Events」），所以也能替人点「允许」。
    /// 框在屏上时输入动作先回 `consent_prompt`、附上框那块的截图，不注入；截图、光标、窗口列表、等待照给。
    func test_consent_prompt_on_screen_asks_before_input() async throws {
        let mac = FakeDesktopMac()
        mac.consentPromptBounds = CGRect(x: 551, y: 320, width: 410, height: 342)
        let session = makeSession(mac)
        let click = RemoteComputerUseAction.click(x: 0.5, y: 0.5, button: .left, count: 1, modifiers: [])

        var (reply, image) = await session.perform(request(click))
        XCTAssertEqual(reply.error?.code, "consent_prompt")
        XCTAssertTrue(mac.agentInjector.all.isEmpty, "没确认不注入")
        let meta = try XCTUnwrap(reply.image, "附上授权框的截图")
        let region = try XCTUnwrap(meta.region)
        XCTAssertEqual(region.x, 551.0 / 1512.0, accuracy: 1e-6)
        XCTAssertEqual(region.y, 320.0 / 982.0, accuracy: 1e-6)
        XCTAssertEqual(region.width, 410.0 / 1512.0, accuracy: 1e-6)
        XCTAssertEqual(region.height, 342.0 / 982.0, accuracy: 1e-6)
        XCTAssertEqual(image, FakeDesktopMac.fakeImage(width: meta.width, height: meta.height))
        XCTAssertEqual(mac.captureRequests.last?.shot.region, region, "按框的范围截")

        for action: RemoteComputerUseAction in [.type(text: "y"), .key(combo: "return", repeatCount: 1), .focusWindow(id: 9)] {
            (reply, _) = await session.perform(request(action))
            XCTAssertEqual(reply.error?.code, "consent_prompt", action.label)
        }
        XCTAssertTrue(mac.agentInjector.all.isEmpty)
        XCTAssertTrue(mac.raisedWindows.isEmpty, "聚焦窗口也要确认")

        (reply, image) = await session.perform(request(.screenshot(.init())))
        XCTAssertNil(reply.error, "截图不受影响")
        XCTAssertNotNil(image)
        for action: RemoteComputerUseAction in [.cursor, .windows, .wait(millis: 1)] {
            (reply, _) = await session.perform(request(action))
            XCTAssertNil(reply.error, action.label)
        }

        // 截不到框也照样拒绝，只是不附图。
        mac.captureFailure = RemoteComputerUseError(code: "capture_failed", message: "截图失败：测试")
        (reply, image) = await session.perform(request(click))
        XCTAssertEqual(reply.error?.code, "consent_prompt")
        XCTAssertNil(reply.image)
        XCTAssertNil(image)
    }

    func test_confirmed_request_skips_only_the_consent_refusal() async {
        let mac = FakeDesktopMac()
        mac.consentPromptBounds = CGRect(x: 551, y: 320, width: 410, height: 342)
        let session = makeSession(mac)
        let click = RemoteComputerUseAction.click(x: 0.5, y: 0.5, button: .left, count: 1, modifiers: [])
        var confirmed = request(click)
        confirmed.consentConfirmed = true

        var (reply, _) = await session.perform(confirmed)
        XCTAssertNil(reply.error, "人确认过的这一下照常做")
        XCTAssertEqual(mac.agentInjector.all.count, 3)

        (reply, _) = await session.perform(request(click))
        XCTAssertEqual(reply.error?.code, "consent_prompt", "确认只管那一条请求，下一条照样要确认")
        XCTAssertEqual(mac.agentInjector.all.count, 3)

        mac.screenLocked = true
        (reply, _) = await session.perform(confirmed)
        XCTAssertEqual(reply.error?.code, "screen_locked", "确认过也不越过锁屏")
        mac.screenLocked = false

        mac.authPromptShown = true
        (reply, _) = await session.perform(confirmed)
        XCTAssertEqual(reply.error?.code, "auth_prompt", "确认过也不越过系统验证框")
        mac.authPromptShown = false

        mac.secureInput.value = true
        var typing = request(.type(text: "y"))
        typing.consentConfirmed = true
        (reply, _) = await session.perform(typing)
        XCTAssertEqual(reply.error?.code, "secure_input", "安全输入照旧拒绝打字")
        XCTAssertEqual(mac.agentInjector.all.count, 3)
    }

    func test_consent_prompt_detector_matches_the_process_not_the_title() {
        func window(pid: Int32, layer: Int, bounds: CGRect, owner: String = "通知中心") -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: UInt32(pid) * 10,
             kCGWindowLayer as String: layer, kCGWindowOwnerName as String: owner,
             kCGWindowBounds as String: bounds.dictionaryRepresentation]
        }
        let names: [Int32: String] = [1: "Finder", 2: "UserNotificationCenter", 3: "UserNotificationCenter"]
        let box = CGRect(x: 551, y: 320, width: 410, height: 342)
        let windows = [
            window(pid: 1, layer: 26, bounds: box, owner: "UserNotificationCenter"),
            window(pid: 3, layer: 0, bounds: box),
            window(pid: 2, layer: 26, bounds: CGRect(x: 0, y: 0, width: 40, height: 40)),
            window(pid: 2, layer: 26, bounds: box),
        ]
        XCTAssertEqual(RemoteConsentPromptDetector.find(windows: windows) { names[$0] }, box,
                       "按进程名认（属主名会被本地化），只认 layer > 0、够大的窗口")
        XCTAssertNil(RemoteConsentPromptDetector.find(windows: Array(windows.prefix(3))) { names[$0] })
    }

    /// 回归（2026-12-08 两台真机）：没接显示器的 mini 锁着屏时开的会话记的是占位屏；人开远程桌面解锁，远控进程把它
    /// 换成 2 倍的虚拟屏，之后截图一直报「找不到 Mac 的显示器」。没指定显示器的会话要跟着主显示器走；换了屏时
    /// 先拒绝输入（手里的坐标是照旧屏算的），截图照给。
    func test_session_follows_the_main_display_when_it_is_replaced() async throws {
        let mac = FakeDesktopMac()
        mac.displayAfterWake = RemoteDesktopDisplay(id: 31, bounds: CGRect(x: 0, y: 0, width: 2304, height: 1296),
                                                    pixelWidth: 4608, pixelHeight: 2592)
        let session = makeSession(mac, followsMainDisplay: true)
        var (reply, _) = await session.perform(request(.screenshot(.init())))
        XCTAssertNil(reply.error)
        XCTAssertEqual(reply.target?.displayID, 7)

        mac.replaceMainDisplay()
        let click = RemoteComputerUseAction.click(x: 0.5, y: 0.5, button: .left, count: 1, modifiers: [])
        (reply, _) = await session.perform(request(click))
        XCTAssertEqual(reply.error?.code, "display_changed", "照旧屏的坐标点下去会点到别处")
        XCTAssertEqual(reply.target?.displayID, 31, "回复里带上新屏，程序据此重新截图")
        XCTAssertTrue(mac.agentInjector.all.isEmpty)

        let (shot, image) = await session.perform(request(.screenshot(.init())))
        XCTAssertNil(shot.error, "换了屏截图照给，不再报找不到显示器")
        XCTAssertNotNil(image)
        XCTAssertEqual(mac.captureRequests.last?.0.id, 31)
        (reply, _) = await session.perform(request(click))
        XCTAssertNil(reply.error, "之后照常操作")
        XCTAssertEqual(mac.agentInjector.all.count, 3)
    }

    func test_session_on_an_explicit_display_does_not_jump_to_another() async {
        let mac = FakeDesktopMac()
        mac.displayAfterWake = RemoteDesktopDisplay(id: 31, bounds: CGRect(x: 0, y: 0, width: 2304, height: 1296),
                                                    pixelWidth: 4608, pixelHeight: 2592)
        let session = makeSession(mac, followsMainDisplay: false)
        mac.replaceMainDisplay()
        let (reply, _) = await session.perform(request(.screenshot(.init())))
        XCTAssertEqual(reply.error?.code, "capture_failed", "指定了的那块屏没了就是没了，不悄悄换到别的屏")
    }

    func test_screenshot_only_session_refuses_actions_with_no_control() async {
        let mac = FakeDesktopMac()
        let session = makeSession(mac, canControl: false)
        let (shot, _) = await session.perform(request(.screenshot(.init())))
        XCTAssertNil(shot.error)
        let (reply, _) = await session.perform(request(.move(x: 0.5, y: 0.5)))
        XCTAssertEqual(reply.error?.code, "no_control")
        XCTAssertTrue(mac.agentInjector.all.isEmpty)
    }

    func test_recent_human_input_wins() async {
        let mac = FakeDesktopMac()
        let human = RemoteHumanInputClock()
        let session = makeSession(mac, humanInput: human)
        human.touch()
        let (reply, _) = await session.perform(request(.move(x: 0.1, y: 0.1)))
        XCTAssertEqual(reply.error?.code, "user_active")
        XCTAssertEqual(reply.humanActive, true)
        XCTAssertTrue(mac.agentInjector.all.isEmpty)
        let (shot, _) = await session.perform(request(.screenshot(.init())))
        XCTAssertNil(shot.error, "截图不受影响")
    }

    func test_local_mouse_moved_between_actions_counts_as_human() async {
        let mac = FakeDesktopMac()
        let human = RemoteHumanInputClock()
        let session = makeSession(mac, humanInput: human)
        var (reply, _) = await session.perform(request(.click(x: 0.5, y: 0.5, button: .left, count: 1, modifiers: [])))
        XCTAssertNil(reply.error)
        // 夹具的光标不跟着注入走：停在原处不算有人动。
        (reply, _) = await session.perform(request(.move(x: 0.2, y: 0.2)))
        XCTAssertNil(reply.error)
        mac.moveCursor(to: CGPoint(x: 1300, y: 900))
        (reply, _) = await session.perform(request(.move(x: 0.3, y: 0.3)))
        XCTAssertEqual(reply.error?.code, "user_active", "回复之后本机鼠标被挪开了：有人在 Mac 前")
        XCTAssertTrue(human.isActive(within: RemoteComputerUseSession.humanPriorityNanos), "记成人的输入，3 秒内都让着")
    }

    func test_window_target_follows_the_window_and_reports_it_gone() async {
        let mac = FakeDesktopMac()
        mac.windows = [(id: 42, app: "TextEdit", title: "未命名", bounds: CGRect(x: 100, y: 100, width: 800, height: 600))]
        let session = makeSession(mac, window: 42)
        XCTAssertEqual(session.targetInfo.windowID, 42)
        XCTAssertEqual(session.targetInfo.windowTitle, "未命名")
        mac.windows[0].bounds = CGRect(x: 200, y: 150, width: 800, height: 600)
        var (reply, _) = await session.perform(request(.screenshot(.init())))
        XCTAssertNil(reply.error)
        XCTAssertEqual(mac.captureRequests.last?.target.bounds.origin, CGPoint(x: 200, y: 150), "截的是窗口此刻的位置")
        mac.windows.append((id: 43, app: "Safari", title: "", bounds: mac.windows[0].bounds))
        mac.windowsOnOtherSpaces = [43]
        (reply, _) = await session.perform(request(.windows))
        XCTAssertEqual(reply.windows?.map(\.id), [42], "程序屏幕会话仍只列当前桌面上的窗口")
        mac.windows = []
        (reply, _) = await session.perform(request(.move(x: 0.5, y: 0.5)))
        XCTAssertEqual(reply.error?.code, "window_gone")
    }

    func test_focus_raises_and_invalid_key_is_reported() async {
        let mac = FakeDesktopMac()
        mac.windows = [(id: 9, app: "Safari", title: "", bounds: CGRect(x: 0, y: 0, width: 400, height: 300))]
        let session = makeSession(mac)
        var (reply, _) = await session.perform(request(.focusWindow(id: 9)))
        XCTAssertNil(reply.error)
        XCTAssertEqual(mac.raisedWindows, [9])
        (reply, _) = await session.perform(request(.key(combo: "cmd+bogus", repeatCount: 1)))
        XCTAssertEqual(reply.error?.code, "invalid_key")
    }

    func test_capture_failure_is_reported() async {
        let mac = FakeDesktopMac()
        mac.captureFailure = RemoteComputerUseError(code: "capture_failed", message: "截图失败：测试")
        let session = makeSession(mac)
        let (reply, image) = await session.perform(request(.screenshot(.init())))
        XCTAssertEqual(reply.error?.code, "capture_failed")
        XCTAssertNil(image)
    }

    func test_close_releases_buttons_and_reports_once() async {
        let mac = FakeDesktopMac()
        let session = makeSession(mac)
        var reasons: [RemoteComputerUseClose.Reason] = []
        session.onClose = { reasons.append($0) }
        session.close(reason: .stoppedOnMac, notify: true)
        session.close(reason: .released, notify: false)
        XCTAssertEqual(reasons, [.stoppedOnMac])
        XCTAssertTrue(session.isClosed)
        let released = await waitUntil { mac.agentInjector.releaseCount == 1 }
        XCTAssertTrue(released, "结束时松开程序按着的键")
    }

    func test_idle_session_closes_itself() async {
        let mac = FakeDesktopMac()
        let session = RemoteComputerUseSession(channel: 1, agentName: "claude", deviceName: "x", canControl: true,
                                               target: mac.display, targetTitle: nil,
                                               link: RemoteLink(transport: IdleTransport()), environment: mac.environment(),
                                               humanInput: RemoteHumanInputClock(), gate: NSLock(),
                                               idleLimit: .milliseconds(80))
        sessions.append(session)
        var reasons: [RemoteComputerUseClose.Reason] = []
        session.onClose = { reasons.append($0) }
        let closed = await waitUntil { !reasons.isEmpty }
        XCTAssertTrue(closed)
        XCTAssertEqual(reasons, [.idle])
    }

    func test_log_detail_never_contains_typed_text() {
        XCTAssertEqual(RemoteComputerUseSession.describe(.type(text: "my password")), "11 字")
    }

    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}
