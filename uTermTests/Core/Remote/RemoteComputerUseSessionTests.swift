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
        (reply, _) = await session.perform(request(.windows))
        XCTAssertEqual(reply.windows?.map(\.id), [42])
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
