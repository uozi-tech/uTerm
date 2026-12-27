import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import uTerm

/// 源 Mac（借出窗口、借出键鼠的那台）：走真连接，窗口、指针、键鼠换成假的。
@MainActor
final class RemoteScreenBridgeHostTests: XCTestCase {
    private typealias Event = RemoteScreenBridgePointerEvent
    private let home = CGRect(x: 400, y: 200, width: 600, height: 400)

    private func makeRig(_ configure: (FakeBridgeSystem) -> Void = { _ in }) async throws -> BridgeHostRig {
        let rig = try await BridgeHostRig(configure: configure)
        addTeardownBlock { @MainActor in rig.tearDown() }
        rig.system.addWindow(42, home)
        return rig
    }

    private func isParked(_ rig: BridgeHostRig, _ id: UInt32 = 42) -> Bool {
        !RemoteScreenBridgeGeometry.isReachable(rig.system.windows[id]!.bounds, on: rig.system.screens.map(\.frame))
    }

    private func lend(_ rig: BridgeHostRig) async {
        let before = rig.events(.handoffCommit).count
        rig.system.drag(42, on: rig.controller)
        let parked = await rig.until { self.isParked(rig) && rig.events(.handoffCommit).count == before + 1 }
        XCTAssertTrue(parked, "松手过界后窗口停到屏幕外")
    }

    // MARK: - 提示浮窗

    /// layer 圆角不改窗口的形状，阴影会按方形窗口挖空、四角像露出方形的白底：只能靠 `maskImage`。
    func test_notice_panel_rounds_its_corners_with_a_mask_image() throws {
        let background = try XCTUnwrap(RemoteScreenBridgeNoticePanel.shared.contentView as? NSVisualEffectView)
        let mask = try XCTUnwrap(background.maskImage)
        XCTAssertEqual(mask.resizingMode, .stretch)
        XCTAssertGreaterThan(mask.capInsets.top, 0)
        XCTAssertEqual(background.layer?.cornerRadius ?? 0, 0)
    }

    // MARK: - 权限边界

    func test_nothing_moves_while_remote_desktop_is_off() async throws {
        let rig = try await makeRig()
        await rig.sync(acceptsPointer: true)
        rig.desktop.enabled = false
        rig.server.desktopSettingsChanged()
        rig.send(.returnCommit, window: 42, frame: CGRect(x: 0, y: 40, width: 500, height: 400), sequence: 1)
        rig.send(.returnPeek, window: 42, frame: CGRect(x: 0, y: 40, width: 500, height: 400), sequence: 2)
        rig.system.drag(42, on: rig.controller)
        await rig.settle()
        XCTAssertTrue(rig.system.placed.isEmpty)
        XCTAssertTrue(rig.system.warps.isEmpty)
        XCTAssertTrue(rig.received.filter { $0.phase != .recallAll }.isEmpty, "窗口的 App 名和标题不发出去")
    }

    func test_turning_remote_desktop_off_brings_lent_windows_home_and_on_again_resumes() async throws {
        let rig = try await makeRig()
        await rig.sync()
        await lend(rig)
        rig.desktop.enabled = false
        rig.server.desktopSettingsChanged()
        let back = await rig.until { !self.isParked(rig) && !rig.events(.recallAll).isEmpty }
        XCTAssertTrue(back)
        rig.desktop.enabled = true
        rig.server.desktopSettingsChanged()
        rig.system.windows[42]?.bounds = home
        rig.system.drag(42, on: rig.controller)
        let again = await rig.until { rig.events(.handoffCommit).count == 2 }
        XCTAssertTrue(again)
    }

    func test_return_events_for_windows_never_lent_are_ignored() async throws {
        let rig = try await makeRig()
        await rig.sync()
        for phase in [RemoteScreenBridgeDragEvent.Phase.returnPeek, .returnCancel, .returnCommit] {
            rig.send(phase, window: 42, frame: CGRect(x: 0, y: 40, width: 500, height: 400), sequence: 9)
        }
        await rig.settle()
        XCTAssertEqual(rig.system.windows[42]?.bounds, home)
        XCTAssertTrue(rig.system.parked.isEmpty)
        XCTAssertTrue(rig.system.warps.isEmpty)
    }

    func test_malformed_numbers_from_the_peer_do_not_take_the_host_down() async throws {
        let rig = try await makeRig()
        await rig.sync()
        await lend(rig)
        rig.sendRaw(.screenBridgeDrag, #"{"windowID":42,"phase":"returnPeek","projectedFrame":[[1e300,-1e300],[1e300,1e300]],"sequence":1,"cursorOnPeer":[1e300,5]}"#)
        rig.sendRaw(.screenBridgeSync, #"{"enabled":true,"peerEdge":"left","alignmentOffset":1e300,"seamScreenWidth":1e300,"seamScreenHeight":-4,"seamVisibleRect":[[0,0],[1e300,1]],"updatedAtMillis":9223372036854775807,"isGeometryReply":false}"#)
        await rig.settle()
        let config = try XCTUnwrap(rig.controller.configs[rig.peerID.uuidString])
        XCTAssertLessThanOrEqual(abs(config.alignmentOffset), 20_000)
        XCTAssertLessThan(config.updatedAtMillis, Int64.max, "对端时钟走快了也不能一直说了算")
        rig.send(.returnCommit, window: 42, sequence: 2)
        let back = await rig.until { !self.isParked(rig) }
        XCTAssertTrue(back, "服务还活着，窗口还得回来")
    }

    // MARK: - 窗口不丢

    func test_a_second_connection_closing_does_not_recall_lent_windows() async throws {
        let rig = try await makeRig()
        await rig.sync(acceptsPointer: true)
        let probe = await rig.connectProbe()
        XCTAssertEqual(probe.state, .connected)
        await lend(rig)
        probe.disconnect()
        let dropped = await rig.until { rig.server.connections.count == 1 }
        XCTAssertTrue(dropped)
        await rig.settle()
        XCTAssertTrue(isParked(rig), "主连接还在，借出的窗口不动")
        rig.client.disconnect()
        let back = await rig.until { !self.isParked(rig) }
        XCTAssertTrue(back, "全断了才收回")
        XCTAssertTrue(rig.system.ledger.records.isEmpty)
    }

    func test_a_window_the_peer_never_opens_comes_back_by_itself() async throws {
        let rig = try await makeRig { $0.handoffDeadline = .milliseconds(200) }
        await rig.sync()
        await lend(rig)
        let back = await rig.until { !self.isParked(rig) }
        XCTAssertTrue(back)
        let told = await rig.until { rig.events(.recallAll).contains { $0.windowID == 42 } }
        XCTAssertTrue(told, "也让对端收掉它那扇")
        XCTAssertEqual(rig.system.notices.count, 2, "说明为什么：鼠标没过去、窗口回来了")
    }

    func test_after_a_cancelled_return_the_next_drag_home_shows_at_once() async throws {
        let rig = try await makeRig()
        await rig.sync()
        await lend(rig)
        rig.send(.returnPeek, window: 42, frame: CGRect(x: 1400, y: 100, width: 600, height: 400), sequence: 200)
        _ = await rig.until { rig.system.placed.count == 1 }
        rig.send(.returnCancel, window: 42, sequence: 201)
        let reparked = await rig.until { self.isParked(rig) }
        XCTAssertTrue(reparked)
        rig.send(.returnPeek, window: 42, frame: CGRect(x: 1300, y: 100, width: 600, height: 400), sequence: 1)
        let shown = await rig.until { rig.system.placed.count == 2 }
        XCTAssertTrue(shown, "代理那头每次拖动从头计数")
    }

    func test_stopping_puts_windows_back_before_returning_and_a_crash_is_recovered_on_the_next_start() async throws {
        let rig = try await makeRig()
        await rig.sync()
        await lend(rig)
        XCTAssertEqual(rig.system.ledger.records.map(\.windowID), [42])
        rig.server.stop()
        XCTAssertNotNil(rig.system.placedNow[42], "`stop()` 返回时窗口已经放回去了")
        XCTAssertFalse(isParked(rig))

        // 上次没来得及放回去就没了：盘上有记录，窗口还停在外面。
        let crashed = FakeBridgeSystem()
        crashed.addWindow(7)
        let home = crashed.windows[7]!.bounds
        crashed.ledger.note(.init(windowID: 7, pid: 900_000, app: "备忘录", home: home))
        crashed.ledger.note(.init(windowID: 8, pid: 1, app: "别的 App", home: home))
        crashed.addWindow(8)
        for id in [UInt32(7), 8] { crashed.windows[id]?.bounds.origin.x = 1511 }
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "源 Mac", localID: UUID(), advertises: false)
        server.screenBridgeSystem = crashed.system()
        server.start()
        defer { server.stop() }
        let recovered = await rig.until { crashed.windows[7]?.bounds == home }
        XCTAssertTrue(recovered)
        XCTAssertEqual(crashed.windows[8]?.bounds.minX, 1511, "窗口号被别的 App 重用了，不碰")
        XCTAssertTrue(crashed.ledger.records.isEmpty)
    }

    /// 归还排在停泊后面、还没轮到，用户点了「收回全部窗口」：这扇窗之后还得能再借出去。
    func test_a_return_overtaken_by_recall_all_leaves_the_window_usable() async throws {
        let rig = try await makeRig()
        await rig.sync()
        await lend(rig)
        rig.system.parkDelay = .milliseconds(200)
        rig.send(.returnCancel, window: 42, sequence: 1)
        let parking = await rig.until { rig.system.parksStarted == 2 }
        XCTAssertTrue(parking)
        rig.send(.returnCommit, window: 42, sequence: 2)
        let queued = await rig.until { rig.controller.homeFrame(for: 42, peerID: rig.peerID) == nil }
        XCTAssertTrue(queued)
        rig.server.recallBridgedWindows(for: nil)
        let home = await rig.until { !self.isParked(rig) && rig.system.parked.count == 2 }
        XCTAssertTrue(home, "窗口还是回来了")
        let idle = await rig.until { rig.controller.returningWindows.isEmpty }
        XCTAssertTrue(idle, "不能一直当它在归还")
        rig.system.parkDelay = .zero
        rig.system.windows[42]?.bounds = self.home
        await lend(rig)
    }

    /// 改尺寸和归还撞在一起：谁先谁后都不能把还回来的窗口又推到屏幕外。
    func test_a_resize_in_flight_never_pushes_a_returned_window_off_screen_again() async throws {
        let rig = try await makeRig()
        rig.desktop.windows = [(id: 42, app: "备忘录", title: "清单", bounds: home)]
        await rig.sync()
        await lend(rig)
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 1600, maxHeight: 1000, windowID: 42,
                                           windowIndependentInput: true, autoRestoreAudio: false)
        defer { session.stop() }
        await session.start()
        _ = rig.desktop.latestSource?.emit()
        XCTAssertEqual(session.state, .streaming)
        rig.system.resizeDelay = .milliseconds(200)
        let connection = try XCTUnwrap(rig.server.connections.values.first)
        let channel = try XCTUnwrap(connection.desktops.first { $0.value.windowID == 42 }?.key)
        connection.refitDesktopWindow(RemoteDesktopFit(width: 700, height: 500), channel: channel)
        let resizing = await rig.until { rig.system.resizes == 1 }
        XCTAssertTrue(resizing)
        connection.refitDesktopWindow(RemoteDesktopFit(width: 800, height: 500), channel: channel)
        rig.send(.returnCommit, window: 42, sequence: 1)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(isParked(rig))
        XCTAssertTrue(rig.system.ledger.records.isEmpty)
        XCTAssertEqual(rig.system.resizes, 1, "还回去之后不再按停泊窗改")
        XCTAssertTrue(rig.desktop.fittedWindows.isEmpty, "也不去改用户拿回去的窗口")
    }

    /// `1e300` 转整数会让被控进程当场退出。
    func test_absurd_window_sizes_from_the_peer_do_not_take_the_host_down() async throws {
        let rig = try await makeRig()
        rig.desktop.windows = [(id: 7, app: "备忘录", title: "清单", bounds: home)]
        rig.desktop.fitRefusedWhileLocked = true
        rig.desktop.screenLocked = true
        rig.sendRaw(.desktopStart, """
        {"requestID":"\(UUID().uuidString)","maxWidth":9223372036854775807,"maxHeight":1000,"codec":"hevc","pointScale":1,\
        "maxFrameRate":-9223372036854775808,"windowID":7,"windowFit":{"width":1e300,"height":-1e300}}
        """)
        let opened = await rig.until { rig.server.connections.values.first?.desktops.values.contains { $0.windowID == 7 } == true }
        XCTAssertTrue(opened)
        let channel = try XCTUnwrap(rig.server.connections.values.first?.desktops.first?.key)
        rig.client.link?.send(RemoteMessage(.desktopWindowRefit, channel: channel, payload: Data(#"{"width":1e300,"height":1e300}"#.utf8)))
        await rig.settle()
        XCTAssertTrue(rig.desktop.refusedFits.allSatisfy { $0.size.width <= 20_000 && $0.size.height >= 1 && $0.size.height <= 20_000 })
        XCTAssertFalse(rig.desktop.refusedFits.isEmpty)
        // 没有显示器的 Mac 按它定虚拟屏多大。
        let request = RemoteDesktopStartRequest(requestID: UUID(), maxWidth: .max, maxHeight: 1, codec: .hevc).sanitized()
        let size = RemoteHeadlessDisplay.virtualSize(viewerPixels: (request.maxWidth, request.maxHeight), pointScale: 1)
        XCTAssertLessThanOrEqual(size.width, RemoteHeadlessDisplay.maximumPoints.width)
    }

    // MARK: - 键鼠握手

    /// 空手推右边。
    private func pushEdge(_ rig: BridgeHostRig) {
        rig.system.pointer = CGPoint(x: 1511.5, y: 400)
        rig.controller.pointerMoved(to: rig.system.pointer, delta: CGPoint(x: 6, y: 0))
    }

    func test_local_input_is_captured_only_after_the_peer_accepts() async throws {
        let rig = try await makeRig()
        await rig.sync(acceptsPointer: true)
        pushEdge(rig)
        let asked = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
        XCTAssertTrue(asked)
        XCTAssertTrue(rig.system.taps.isEmpty, "对端答应之前键鼠还是本机的")
        XCTAssertFalse(rig.system.isCursorHidden)
        let session = try XCTUnwrap(rig.events(.pointerRelayStart).first?.relaySession)
        rig.send(.pointerRelayAccept, session: session &+ 1)
        await rig.settle()
        XCTAssertTrue(rig.system.taps.isEmpty, "别次的回话不算")
        rig.send(.pointerRelayAccept, session: session)
        let captured = await rig.until { rig.system.tap?.isCapturing == true && rig.system.isCursorHidden }
        XCTAssertTrue(captured)
        rig.send(.pointerRelayStop, session: session)
        let released = await rig.until { rig.system.tap?.isCapturing == false && !rig.system.isCursorHidden && rig.system.followsMouse }
        XCTAssertTrue(released)
    }

    func test_refused_unanswered_and_silent_peers_leave_input_with_the_user_and_say_why() async throws {
        let rig = try await makeRig { $0.relayReplyDeadline = .milliseconds(150); $0.relayAckDeadline = .milliseconds(150) }
        // 对端没允许：推边上不打扰，也不去问。
        await rig.sync(acceptsPointer: false)
        pushEdge(rig)
        await rig.settle()
        XCTAssertTrue(rig.events(.pointerRelayStart).isEmpty)
        XCTAssertTrue(rig.system.notices.isEmpty)

        // 没回话。
        await rig.sync(acceptsPointer: true)
        _ = await rig.until { rig.server.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        pushEdge(rig)
        let noted = await rig.until { rig.system.notices.count == 1 }
        XCTAssertTrue(noted)
        XCTAssertTrue(rig.system.taps.isEmpty)
        XCTAssertTrue(rig.system.warps.isEmpty)
    }

    func test_a_peer_that_goes_quiet_mid_way_gives_input_back() async throws {
        let rig = try await makeRig { $0.relayAckDeadline = .milliseconds(150) }
        await rig.sync(acceptsPointer: true)
        pushEdge(rig)
        _ = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
        rig.send(.pointerRelayAccept, session: rig.events(.pointerRelayStart).first?.relaySession)
        _ = await rig.until { rig.system.tap?.isCapturing == true }
        rig.system.tap?.emit(Event(kind: .move, deltaX: 3))
        let released = await rig.until { rig.system.tap?.isCapturing == false && !rig.system.isCursorHidden && rig.system.followsMouse }
        XCTAssertTrue(released)
        XCTAssertEqual(rig.system.notices.count, 1)
        let told = await rig.until { !rig.events(.pointerRelayStop).isEmpty }
        XCTAssertTrue(told)
    }

    func test_a_failed_tap_never_hides_the_pointer() async throws {
        let rig = try await makeRig { $0.tapStarts = false }
        await rig.sync(acceptsPointer: true)
        pushEdge(rig)
        _ = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
        rig.send(.pointerRelayAccept, session: rig.events(.pointerRelayStart).first?.relaySession)
        let stopped = await rig.until { !rig.events(.pointerRelayStop).isEmpty }
        XCTAssertTrue(stopped)
        XCTAssertFalse(rig.system.isCursorHidden)
        XCTAssertTrue(rig.system.followsMouse)
        XCTAssertEqual(rig.system.notices.count, 1)
    }

    /// 接管失败过一次（对端忙、拦截没装上），用户还在往边上推：马上再试，不能闷着不动好几十秒。
    func test_pushing_again_after_a_failed_takeover_tries_again_right_away() async throws {
        let rig = try await makeRig { $0.relayReplyDeadline = .milliseconds(150); $0.tapStarts = false }
        await rig.sync(acceptsPointer: true)
        _ = await rig.until { rig.server.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        // 没回话。
        pushEdge(rig)
        _ = await rig.until { !rig.events(.pointerRelayStop).isEmpty }
        let askedAgain = await rig.until { self.pushEdge(rig); return rig.events(.pointerRelayStart).count >= 2 }
        XCTAssertTrue(askedAgain)
        // 答应了，但本机的拦截没装上。
        rig.send(.pointerRelayAccept, session: rig.events(.pointerRelayStart).last?.relaySession)
        _ = await rig.until { !rig.system.taps.isEmpty || rig.events(.pointerRelayStop).count >= 2 }
        rig.system.tapStarts = true
        let captured = await rig.until {
            self.pushEdge(rig)
            if let session = rig.events(.pointerRelayStart).last?.relaySession { rig.send(.pointerRelayAccept, session: session) }
            return rig.system.tap?.isCapturing == true
        }
        XCTAssertTrue(captured)
    }

    /// 对面那台上还开着一个同身份的 uTerm（开发构建、半死的旧连接），键鼠请求先落到它那里被拒：换另一条连接再问。
    func test_a_refusing_connection_does_not_block_another_one_to_the_same_mac() async throws {
        let rig = try await makeRig()
        await rig.sync(acceptsPointer: true)
        let other = await rig.connectProbe()
        defer { other.disconnect() }
        var asked: [RemoteScreenBridgeDragEvent] = []
        other.onScreenBridgeDrag = { if $0.phase == .pointerRelayStart { asked.append($0) } }
        other.sendScreenBridgeSync(RemoteScreenBridgeSync(
            enabled: true, peerEdge: .left, alignmentOffset: 0, seamScreenWidth: 1512, seamScreenHeight: 982,
            seamVisibleRect: CGRect(x: 0, y: 32, width: 1512, height: 900), updatedAtMillis: 1000, acceptsPointer: true))
        _ = await rig.until { rig.server.connections.values.filter(\.screenBridgeAcceptsPointer).count == 2 }
        pushEdge(rig)
        let askedMain = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
        XCTAssertTrue(askedMain)
        XCTAssertTrue(asked.isEmpty)
        rig.send(.pointerRelayStop, session: rig.events(.pointerRelayStart).first?.relaySession, refusal: .noAccessibility)
        let askedOther = await rig.until { self.pushEdge(rig); return !asked.isEmpty }
        XCTAssertTrue(askedOther)
        XCTAssertTrue(rig.system.notices.isEmpty)
        // 两条都接不了才告诉用户，不来回倒。
        other.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: 0, phase: .pointerRelayStop, projectedFrame: .zero, sequence: 0, relaySession: asked.last?.relaySession,
            relayRefusal: RemoteScreenBridgeRelayRefusal.unavailable.rawValue))
        let noted = await rig.until { rig.system.notices.count == 1 }
        XCTAssertTrue(noted)
        let captured = await rig.until {
            self.pushEdge(rig)
            if let session = rig.events(.pointerRelayStart).last?.relaySession { rig.send(.pointerRelayAccept, session: session) }
            return rig.system.tap?.isCapturing == true
        }
        XCTAssertTrue(captured)
    }

    /// 窗口交过去了，对端正忙着开窗，回话晚了一点：键鼠照样跟过去。人已经在本机走开了就不再拽走。
    func test_a_late_answer_after_dropping_a_window_still_takes_the_pointer_over() async throws {
        for walksAway in [false, true] {
            let rig = try await makeRig { $0.relayReplyDeadline = .milliseconds(300) }
            await rig.sync(acceptsPointer: true)
            _ = await rig.until { rig.server.connections.values.contains { $0.screenBridgeAcceptsPointer } }
            rig.system.addWindow(7)
            rig.system.drag(7, on: rig.server.screenBridge)
            _ = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
            try await Task.sleep(for: .milliseconds(500))
            if walksAway { rig.system.pointer = CGPoint(x: 600, y: 400) }
            rig.send(.pointerRelayAccept, session: rig.events(.pointerRelayStart).last?.relaySession)
            if walksAway {
                let stopped = await rig.until { !rig.events(.pointerRelayStop).isEmpty }
                XCTAssertTrue(stopped)
                XCTAssertTrue(rig.system.taps.isEmpty)
            } else {
                let captured = await rig.until { rig.system.tap?.isCapturing == true }
                XCTAssertTrue(captured)
            }
        }
    }

    /// 接管上了的中继。
    private func startRelay(_ rig: BridgeHostRig) async throws {
        await rig.sync(acceptsPointer: true)
        _ = await rig.until { rig.server.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        pushEdge(rig)
        _ = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
        rig.send(.pointerRelayAccept, session: rig.events(.pointerRelayStart).last?.relaySession)
        let captured = await rig.until { rig.system.tap?.isCapturing == true && rig.system.isCursorHidden }
        XCTAssertTrue(captured)
    }

    /// 锁屏后 tap 收不到事件，「没有回音就放开」永远等不到：不主动停，登录界面上没有指针，解锁后输入还往对端去。
    func test_locking_or_sleeping_gives_keyboard_mouse_and_pointer_back_at_once() async throws {
        let rig = try await makeRig()
        try await startRelay(rig)
        rig.system.goAway()
        XCTAssertEqual(rig.system.tap?.isCapturing, false)
        XCTAssertTrue(rig.system.followsMouse)
        XCTAssertFalse(rig.system.isCursorHidden)
        let told = await rig.until { !rig.events(.pointerRelayStop).isEmpty }
        XCTAssertTrue(told)

        let asked = rig.events(.pointerRelayStart).count
        pushEdge(rig)
        await rig.settle()
        XCTAssertEqual(rig.events(.pointerRelayStart).count, asked, "锁着的时候不发起")
        rig.system.isSessionAway = false
        pushEdge(rig)
        let again = await rig.until { rig.events(.pointerRelayStart).count == asked + 1 }
        XCTAssertTrue(again, "解锁后照常")
    }

    func test_locking_between_the_question_and_the_answer_or_mid_drag_captures_nothing() async throws {
        let rig = try await makeRig()
        await rig.sync(acceptsPointer: true)
        _ = await rig.until { rig.server.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        pushEdge(rig)
        _ = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
        rig.system.goAway()
        rig.send(.pointerRelayAccept, session: rig.events(.pointerRelayStart).first?.relaySession)
        await rig.settle()
        XCTAssertTrue(rig.system.taps.isEmpty)

        rig.system.isSessionAway = false
        rig.system.drag(42, on: rig.controller, release: false)
        XCTAssertTrue(rig.system.isCursorHidden)
        rig.system.goAway()
        XCTAssertFalse(rig.system.isCursorHidden)
        XCTAssertTrue(rig.system.followsMouse)
    }

    /// 等回话的工夫里按下了鼠标键：这一下已经给了本机 App，它的松开不能被吞掉。
    func test_a_mouse_button_pressed_while_waiting_for_the_answer_keeps_input_here() async throws {
        let rig = try await makeRig()
        await rig.sync(acceptsPointer: true)
        _ = await rig.until { rig.server.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        pushEdge(rig)
        _ = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
        rig.system.leftButtonDown = true
        rig.send(.pointerRelayAccept, session: rig.events(.pointerRelayStart).first?.relaySession)
        let declined = await rig.until { !rig.events(.pointerRelayStop).isEmpty }
        XCTAssertTrue(declined)
        XCTAssertTrue(rig.system.taps.isEmpty)
        XCTAssertFalse(rig.system.isCursorHidden)
    }

    // MARK: - 本机被对端操作

    func test_locking_the_target_releases_held_keys_and_refuses_new_takeovers() async throws {
        let rig = try await makeRig()
        await rig.sync()
        var takeovers = 0
        rig.controller.onLocalTakeover = { takeovers += 1 }
        rig.controller.replacePointerBlocked([])
        let drive = RemoteScreenBridgeRemoteDrive(peerID: rig.peerID, point: CGPoint(x: 50, y: 60))
        XCTAssertNil(rig.controller.beginRemoteDrive(drive))
        rig.controller.injector.deliver(RemoteScreenBridgeRelayWire.encodeInjection(point: .zero, event: Event(kind: .button, down: true)))
        rig.system.goAway()
        XCTAssertEqual(rig.injections.types, [.leftMouseDown, .leftMouseUp])
        XCTAssertEqual(takeovers, 1, "告诉对端停下")
        XCTAssertEqual(rig.controller.beginRemoteDrive(drive), .locked)
    }

    func test_remote_drive_needs_permission_and_ends_when_someone_uses_this_mac() async throws {
        let rig = try await makeRig()
        await rig.sync()
        var takeovers = 0
        rig.controller.onLocalTakeover = { takeovers += 1 }
        let drive = RemoteScreenBridgeRemoteDrive(peerID: rig.peerID, point: CGPoint(x: 50, y: 60))
        XCTAssertEqual(rig.controller.beginRemoteDrive(drive), .notAllowed, "名单还没送到，里面可能正好有它")
        rig.controller.replacePointerBlocked([rig.peerID])
        XCTAssertEqual(rig.controller.beginRemoteDrive(drive), .notAllowed)
        XCTAssertTrue(rig.injections.warps.isEmpty)
        rig.controller.replacePointerBlocked([])
        rig.injections.allowed = false
        XCTAssertEqual(rig.controller.beginRemoteDrive(drive), .noAccessibility)
        rig.injections.allowed = true
        XCTAssertNil(rig.controller.beginRemoteDrive(drive))

        func moved(_ dx: Double, tag: Int64? = nil) throws -> NSEvent {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left))
            event.setDoubleValueField(.mouseEventDeltaX, value: dx)
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
            if let tag { event.setIntegerValueField(.eventSourceUserData, value: tag) }
            return try XCTUnwrap(NSEvent(cgEvent: event))
        }
        for _ in 0..<20 { rig.controller.localInput(try moved(5, tag: RemoteInjectedEvent.userDataTag)) }
        for _ in 0..<20 { rig.controller.localInput(try moved(5, tag: RemoteInjectedEvent.screenBridgeUserDataTag)) }
        XCTAssertEqual(takeovers, 0, "自己注入的不算本机有人动")
        // 触控板慢慢挪：每次不到 3 点，攒够一段就把指针拿回来。
        for _ in 0..<3 { rig.controller.localInput(try moved(2)) }
        XCTAssertEqual(takeovers, 0, "碰一下桌子不算")
        for _ in 0..<5 { rig.controller.localInput(try moved(2)) }
        XCTAssertEqual(takeovers, 1)
        XCTAssertFalse(rig.system.isCursorHidden)

        XCTAssertNil(rig.controller.beginRemoteDrive(drive))
        rig.controller.replacePointerBlocked([rig.peerID])
        XCTAssertEqual(takeovers, 2, "关掉当场停下")
    }

    // MARK: - 归还与光标

    func test_returned_window_lands_clear_of_the_seam_and_stays_on_top_until_the_user_clicks_elsewhere() async throws {
        let rig = try await makeRig()
        await rig.sync()
        rig.controller.replacePointerBlocked([])
        await lend(rig)
        rig.system.isTopmost.withLock { $0 = false }
        rig.client.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: 42, phase: .returnCommit, projectedFrame: CGRect(x: 1300, y: 100, width: 600, height: 400), sequence: 1,
            cursorOnPeer: CGPoint(x: 1511, y: 112)))
        let settled = await rig.until { !self.isParked(rig) && rig.system.raises.withLock { $0 } >= 3 }
        XCTAssertTrue(settled, "别的 App 抢到前面时再提两次")
        XCTAssertLessThanOrEqual(rig.system.windows[42]!.bounds.maxX, 1512 - RemoteScreenBridgeGeometry.landingInset)
        XCTAssertLessThanOrEqual(try XCTUnwrap(rig.system.warps.last).x, 1508, "指针离接缝至少 4 点，不触发通用控制的热区")

        // 置顶守护还没收尾时不接受再次拖出去：等它收尾，别只看提了几次。
        let idle = await rig.until { rig.controller.returningWindows.isEmpty }
        XCTAssertTrue(idle)
        rig.system.windows[42]?.bounds = home
        await lend(rig)
        rig.system.raises.withLock { $0 = 0 }
        rig.send(.returnCommit, window: 42, sequence: 1)
        _ = await rig.until { rig.system.raises.withLock { $0 } == 1 }
        rig.controller.pointerPressed(at: CGPoint(x: 5, y: 970))
        rig.controller.pointerReleased()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(rig.system.raises.withLock { $0 }, 1, "用户点了别处就不再抢")
        XCTAssertEqual(rig.system.windows[42]?.bounds, home, "没给落点就回到拖出来之前的位置，一点不差")
    }

    /// 前台 App 一换，系统就把藏着的指针放出来（2026-12-22 实测：拖窗口松手后两块屏各有一个指针）。
    func test_a_pointer_the_system_reveals_is_hidden_again_until_it_comes_back() async throws {
        var hides = 0, isVisible = true
        let hider = RemoteScreenBridgeGlobalCursorHider(setHidden: { hidden in
            hides += hidden ? 1 : 0
            isVisible = !hidden
        }, isVisible: { isVisible })
        hider.setPointerRelaying(true)
        hider.keepHidden()
        XCTAssertEqual(hides, 1, "藏得好好的不能再藏：多藏一次就放不出来了")
        isVisible = true
        let deadline = Date().addingTimeInterval(3)
        while isVisible, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(isVisible)
        XCTAssertEqual(hides, 2)
        hider.setPointerRelaying(false)
        XCTAssertTrue(isVisible)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(isVisible, "回来以后不再碰它")
    }

    func test_pointer_hides_only_while_it_is_really_on_the_other_screen() async throws {
        let rig = try await makeRig()
        await rig.sync()
        XCTAssertFalse(rig.system.isCursorHidden)
        rig.system.drag(42, on: rig.controller, release: false)
        XCTAssertTrue(rig.system.isCursorHidden)
        XCTAssertFalse(rig.system.followsMouse)
        // 拉回本机。
        rig.controller.pointerDragged(to: rig.system.pointer, delta: CGPoint(x: -2000, y: 0))
        XCTAssertFalse(rig.system.isCursorHidden)
        XCTAssertTrue(rig.system.followsMouse)
        XCTAssertEqual(rig.system.warps.last?.x, 1506)

        // 再过去，松手的事件没收到。
        rig.system.windows[42]?.bounds = home
        rig.controller.pointerReleased()
        XCTAssertTrue(rig.events(.handoffCommit).isEmpty)
        rig.system.drag(42, on: rig.controller, release: false)
        XCTAssertTrue(rig.system.isCursorHidden)
        rig.system.leftButtonDown = false
        let recovered = await rig.until { !rig.system.isCursorHidden && rig.system.followsMouse }
        XCTAssertTrue(recovered)
    }

    /// 在后台进程里让指针「不跟鼠标」不起作用，它会被推回边上（2026-12-23 录屏）：要截住移动才停得住。
    func test_moves_are_held_back_only_while_the_window_is_on_the_other_screen() async throws {
        let rig = try await makeRig()
        await rig.sync()
        rig.system.drag(42, on: rig.controller, release: false)
        let hold = try XCTUnwrap(rig.system.holds.last)
        XCTAssertTrue(hold.isCapturing)
        _ = await rig.until { !rig.events(.peek).isEmpty }
        await rig.settle()
        let before = try XCTUnwrap(rig.events(.peek).last?.projectedFrame.minX)
        hold.emit(RemoteScreenBridgePointerEvent(kind: .move, deltaX: 60, deltaY: 0))
        let moved = await rig.until { rig.events(.peek).last!.projectedFrame.minX > before }
        XCTAssertTrue(moved, "截下来的移动要接着推对端的窗口")
        // 拉回本机。
        hold.emit(RemoteScreenBridgePointerEvent(kind: .move, deltaX: -3000, deltaY: 0))
        let released = await rig.until { !hold.isCapturing && rig.system.followsMouse }
        XCTAssertTrue(released)

        // 再过去，松手。
        rig.controller.pointerDragged(to: CGPoint(x: 1511.5, y: rig.system.pointer.y), delta: CGPoint(x: 300, y: 0))
        XCTAssertEqual(rig.system.holds.count, 2)
        XCTAssertTrue(rig.system.holds[1].isCapturing)
        rig.system.leftButtonDown = false
        rig.controller.pointerReleased()
        XCTAssertFalse(rig.system.holds[1].isCapturing, "松了手还截着，鼠标就拖不动东西了")
    }

    func test_turning_the_bridge_off_mid_drag_lets_the_mouse_go() async throws {
        let rig = try await makeRig()
        await rig.sync()
        rig.system.drag(42, on: rig.controller, release: false)
        XCTAssertEqual(rig.system.holds.last?.isCapturing, true)
        rig.controller.stop()
        XCTAssertEqual(rig.system.holds.last?.isCapturing, false)
        XCTAssertTrue(rig.system.followsMouse)
    }

    /// 真指针按着窗口顶在边上不动，系统会当成「拖到下一个桌面」，把本机桌面切走（2026-12-23 用户录像）。
    func test_a_window_pushed_across_does_not_leave_the_pointer_pressed_against_the_edge() async throws {
        let rig = try await makeRig()
        await rig.sync()
        rig.system.drag(42, on: rig.controller, release: false)
        XCTAssertLessThanOrEqual(try XCTUnwrap(rig.system.warps.last).x, 1512 - 20)
        XCTAssertFalse(rig.system.followsMouse, "退开之后要停住，不然又被推回边上")
        let warps = rig.system.warps.count
        _ = await rig.until { !rig.events(.peek).isEmpty }
        await rig.settle()
        let before = try XCTUnwrap(rig.events(.peek).last?.projectedFrame.minX)
        rig.controller.pointerDragged(to: rig.system.warps.last!, delta: CGPoint(x: 30, y: 4))
        XCTAssertEqual(rig.system.warps.count, warps, "只在过去那一下挪，不逐事件挪")
        let peeked = await rig.until { rig.events(.peek).last!.projectedFrame.minX > before }
        XCTAssertTrue(peeked, "指针停住了，窗口在对端照样跟着鼠标走")
    }

    func test_corner_guard_blocks_bare_pointer_relay_at_screen_corners() async throws {
        let rig = try await makeRig()
        await rig.sync(acceptsPointer: true)
        _ = await rig.until { rig.server.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        for corner in [CGPoint(x: 1511.5, y: 6), CGPoint(x: 1511.5, y: 976)] {
            rig.system.pointer = corner
            rig.controller.pointerMoved(to: corner, delta: CGPoint(x: 6, y: 0))
        }
        await rig.settle()
        XCTAssertTrue(rig.events(.pointerRelayStart).isEmpty, "屏幕顶角 20 pt 死区内空手推边不触发切屏")

        rig.system.pointer = CGPoint(x: 1511.5, y: 400)
        rig.controller.pointerMoved(to: rig.system.pointer, delta: CGPoint(x: 6, y: 0))
        let asked = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
        XCTAssertTrue(asked, "远离顶角的接缝段应正常触发切屏")
    }

    func test_magic_edge_debounce_and_timeout_on_host_controller() async throws {
        let rig = try await makeRig()
        await rig.sync(acceptsPointer: true)
        _ = await rig.until { rig.server.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        let t0 = ContinuousClock.now
        let edge = CGPoint(x: 1511.5, y: 400)
        rig.system.pointer = edge
        rig.controller.pointerMoved(to: edge, delta: CGPoint(x: 1.5, y: 0), now: t0)
        await rig.settle()
        XCTAssertTrue(rig.events(.pointerRelayStart).isEmpty, "轻微 1.5 pt 轻蹭应先留在防抖期，不立刻切屏")

        rig.controller.pointerMoved(to: edge, delta: CGPoint(x: 1.5, y: 0), now: t0 + .milliseconds(110))
        let asked = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
        XCTAssertTrue(asked, "超过 100 ms 防抖窗后再轻推 1.5 pt 应触发切屏")

        // 停在边上超过 1 秒后的抖动应被拒绝，直到离开边缘后才恢复。
        let rig2 = try await makeRig()
        await rig2.sync(acceptsPointer: true)
        _ = await rig2.until { rig2.server.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        let t1 = ContinuousClock.now
        rig2.system.pointer = edge
        rig2.controller.pointerMoved(to: edge, delta: CGPoint(x: 1.5, y: 0), now: t1)
        rig2.controller.pointerMoved(to: edge, delta: CGPoint(x: 1.5, y: 0), now: t1 + .milliseconds(1150))
        rig2.controller.pointerMoved(to: edge, delta: CGPoint(x: 1.5, y: 0), now: t1 + .milliseconds(1260))
        await rig2.settle()
        XCTAssertTrue(rig2.events(.pointerRelayStart).isEmpty, "在边上滞留超过 1100 ms 后拒绝 1.5 pt 抖动")

        rig2.system.pointer = CGPoint(x: 1495, y: 400)
        rig2.controller.pointerMoved(to: rig2.system.pointer, delta: CGPoint(x: -16.5, y: 0), now: t1 + .milliseconds(1300))
        rig2.system.pointer = edge
        rig2.controller.pointerMoved(to: edge, delta: CGPoint(x: 1.5, y: 0), now: t1 + .milliseconds(1350))
        rig2.controller.pointerMoved(to: edge, delta: CGPoint(x: 1.5, y: 0), now: t1 + .milliseconds(1460))
        let recovered = await rig2.until { !rig2.events(.pointerRelayStart).isEmpty }
        XCTAssertTrue(recovered, "离开边缘后重新靠边推动应恢复触发切屏")
    }

    func test_window_drag_hold_clears_window_manager_60pt_fling_zone() async throws {
        let rig = try await makeRig()
        await rig.sync()
        rig.system.drag(42, on: rig.controller, release: false, mouseEventNumber: 77_889)
        let held = try XCTUnwrap(rig.system.warps.last)
        XCTAssertLessThanOrEqual(held.x, 1512 - 64, "拖窗口过边时真指针应退到 1448 及以内，避开 WindowManager 60 pt 快速甩窗分屏区")
        XCTAssertEqual(rig.system.heldLocations.last, held, "leftDrag tap 应绑定同一停泊点以防光标漂移和松手偏回边沿")
        XCTAssertEqual(rig.system.dragRetreats.count, 1, "过边时应向 WindowServer / WindowManager 补发内缩回撤帧")
        let retreat = try XCTUnwrap(rig.system.dragRetreats.first)
        XCTAssertGreaterThanOrEqual(retreat.from.x, 1511)
        XCTAssertEqual(retreat.to, held)
        XCTAssertEqual(retreat.mouseEventNumber, 77_889)

        let retreatCG = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: held, mouseButton: .left))
        retreatCG.setIntegerValueField(.eventSourceUserData, value: RemoteInjectedEvent.screenBridgeDragRetreatTag)
        XCTAssertTrue(RemoteScreenBridgeHostController.isDragRetreatEvent(try XCTUnwrap(NSEvent(cgEvent: retreatCG))))

        let peerCG = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: held, mouseButton: .left))
        peerCG.setIntegerValueField(.eventSourceUserData, value: RemoteInjectedEvent.screenBridgeUserDataTag)
        XCTAssertFalse(RemoteScreenBridgeHostController.isDragRetreatEvent(try XCTUnwrap(NSEvent(cgEvent: peerCG))))

        let physicalCG = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: held, mouseButton: .left))
        XCTAssertFalse(RemoteScreenBridgeHostController.isDragRetreatEvent(try XCTUnwrap(NSEvent(cgEvent: physicalCG))))
    }

    func test_idle_keepalive_releases_input_without_user_motion_when_peer_goes_silent() async throws {
        let rig = try await makeRig {
            $0.relayKeepaliveInterval = .milliseconds(60)
            $0.relayAckDeadline = .milliseconds(120)
        }
        try await startRelay(rig)
        let released = await rig.until {
            rig.system.tap?.isCapturing == false && !rig.system.isCursorHidden && rig.system.followsMouse
        }
        XCTAssertTrue(released, "用户零操作时，空闲心跳探测到对端静默应自动归还本机键鼠")
        let told = await rig.until { !rig.events(.pointerRelayStop).isEmpty }
        XCTAssertTrue(told)
    }

    // MARK: - 空闲开销

    func test_clicks_and_drags_far_from_the_seam_do_not_query_windows() async throws {
        let rig = try await makeRig()
        await rig.sync(acceptsPointer: true)
        let controller = rig.controller
        rig.system.resetCounts()
        for _ in 0..<50 {
            controller.pointerPressed(at: CGPoint(x: 700, y: 300))
            controller.pointerReleased()
        }
        XCTAssertEqual(rig.system.listQueries + rig.system.windowQueries, 0, "点一下不查窗口表")
        controller.pointerPressed(at: CGPoint(x: 700, y: 300))
        for step in 1...100 { controller.pointerDragged(to: CGPoint(x: 700 + Double(step), y: 300), delta: CGPoint(x: 1, y: 0)) }
        controller.pointerReleased()
        XCTAssertEqual(rig.system.listQueries, 1, "认一次拖的是哪扇窗")
        XCTAssertEqual(rig.system.windowQueries, 0, "离接缝还远时位置靠算")
    }

    func test_return_peek_raises_without_activating_and_outbound_approach_prewarms() async throws {
        let rig = try await makeRig()
        await rig.sync()
        await lend(rig)
        XCTAssertTrue(rig.system.prewarmedWindows.withLock { $0.contains(42) }, "靠近接缝发送 approach 时应预热 AX 移动缓存")

        rig.system.raises.withLock { $0 = 0 }
        rig.system.peekRaises.withLock { $0 = 0 }
        rig.send(.returnPeek, window: 42, frame: CGRect(x: 1320, y: 180, width: 600, height: 400), sequence: 1)
        let peeked = await rig.until { rig.system.peekRaises.withLock { $0 } == 1 }
        XCTAssertTrue(peeked, "归还露头应走不激活源 App 的 raiseWithoutActivating")
        XCTAssertEqual(rig.system.raises.withLock { $0 }, 0, "归还露头期间绝不激活源 App")
    }
}
