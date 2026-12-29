import CommonCrypto
import CryptoKit
import os
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 原生触摸：手指怎么分、怎么编、按什么节奏送，以及从手机到 Mac 的整条路（登录屏幕共享那一步对着假服务走）。
@MainActor
final class RemoteNativeTouchTests: XCTestCase {
    private typealias Tracker = RemoteNativeTouchTracker

    private func touch(_ id: Int, _ x: CGFloat, _ y: CGFloat) -> RemoteTrackpadTouch {
        RemoteTrackpadTouch(id: id, location: CGPoint(x: x, y: y))
    }

    private func finger(_ slot: UInt8, _ x: CGFloat, _ y: CGFloat, down: Bool = true) -> Tracker.Finger {
        Tracker.Finger(slot: slot, location: CGPoint(x: x, y: y), down: down)
    }

    // MARK: - 手指

    func test_single_finger_waits_briefly_then_follows_and_keeps_alive() {
        var tracker = Tracker()
        XCTAssertEqual(tracker.update([touch(1, 10, 10)], at: 0), [], "先等等，看是不是三指")
        XCTAssertEqual(tracker.tick(at: 0.03), [])
        XCTAssertEqual(tracker.tick(at: 0.05), [.send([finger(0, 10, 10)])])
        XCTAssertEqual(tracker.update([touch(1, 14, 10)], at: 0.06), [.send([finger(0, 14, 10)])])
        XCTAssertEqual(tracker.update([touch(1, 14, 10)], at: 0.07), [], "没动不重发")
        XCTAssertEqual(tracker.tick(at: 0.6), [.send([finger(0, 14, 10)])], "按着不动也要让 Mac 知道还在")
        XCTAssertEqual(tracker.update([], at: 0.7), [.send([finger(0, 14, 10, down: false)])])
        XCTAssertFalse(tracker.needsTick)
    }

    func test_quick_tap_sends_press_and_release_at_the_landing_point() {
        var tracker = Tracker()
        _ = tracker.update([touch(1, 10, 10)], at: 0)
        _ = tracker.update([touch(1, 13, 10)], at: 0.01)
        XCTAssertEqual(tracker.update([], at: 0.02), [.send([finger(0, 10, 10)]), .send([finger(0, 13, 10, down: false)])])
    }

    func test_fast_swipe_does_not_wait() {
        var tracker = Tracker()
        _ = tracker.update([touch(1, 10, 10)], at: 0)
        XCTAssertEqual(tracker.update([touch(1, 10, 30)], at: 0.01), [.send([finger(0, 10, 10)]), .send([finger(0, 10, 30)])],
                       "从落下的地方起，滚动不少一截")
    }

    func test_three_fingers_never_reach_the_mac() {
        var tracker = Tracker()
        XCTAssertEqual(tracker.update([touch(1, 10, 10)], at: 0), [])
        XCTAssertEqual(tracker.update([touch(1, 10, 10), touch(2, 50, 10)], at: 0.02), [])
        XCTAssertEqual(tracker.update([touch(1, 10, 10), touch(2, 50, 10), touch(3, 90, 10)], at: 0.04), [.gesture])
        XCTAssertEqual(tracker.update([touch(2, 50, 10)], at: 0.1), [.gesture], "到全部抬起为止")
        XCTAssertEqual(tracker.update([], at: 0.12), [.gesture])
        XCTAssertEqual(tracker.update([touch(4, 10, 10)], at: 1), [], "下一组重新判断")
    }

    /// 三指一起交给手势时，那边照样认得出三指点按和上扫。
    func test_gesture_recognizer_accepts_a_group_that_starts_with_three_fingers() {
        let three = [touch(1, 10, 10), touch(2, 50, 10), touch(3, 90, 10)]
        var tap = RemoteTrackpadGesture()
        tap.mode = .touch
        XCTAssertEqual(tap.update(three, at: 0) + tap.update([], at: 0.1), [.threeFingerTapped])
        var swipe = RemoteTrackpadGesture()
        swipe.mode = .touch
        let up = three.map { touch($0.id, $0.location.x, $0.location.y - 80) }
        XCTAssertEqual(swipe.update(three, at: 0) + swipe.update(up, at: 0.1), [.swiped(.up)])
    }

    func test_slots_stay_with_their_finger_and_cancel_lifts_everything() {
        var tracker = Tracker()
        _ = tracker.update([touch(1, 10, 10), touch(2, 50, 10)], at: 0)
        _ = tracker.tick(at: 0.05)
        guard case .send(let first)? = tracker.update([touch(2, 50, 10), touch(3, 90, 10)], at: 0.1).first else { return XCTFail("应当发一次") }
        XCTAssertEqual(first.filter { !$0.down }.count, 1)
        XCTAssertEqual(Set(first.map(\.slot)).count, 3, "刚抬起的编号这一次还占着")
        guard case .send(let last)? = tracker.cancel().first else { return XCTFail("应当全部抬起") }
        XCTAssertEqual(last.count, 2)
        XCTAssertTrue(last.allSatisfy { !$0.down })
        XCTAssertEqual(tracker.cancel(), [])
    }

    // MARK: - 编码

    func test_frame_round_trips_and_rejects_garbage() throws {
        let frame = RemoteTouchFrame(contacts: [.init(id: 0, x: 0x1234, y: 0xFFFF), .init(id: 4, x: 0, y: 1, down: false)])
        XCTAssertEqual(try RemoteTouchFrame(decoding: frame.encoded()), frame)
        XCTAssertThrowsError(try RemoteTouchFrame(decoding: Data([0x80, 0, 0])))
        XCTAssertThrowsError(try RemoteTouchFrame(decoding: Data([0x85, 0, 0, 0, 0])), "编号只有 0…4")
        XCTAssertThrowsError(try RemoteTouchFrame(decoding: Data([0x80, 0, 0, 0, 0, 0x80, 0, 0, 0, 0])), "同一根手指列了两次")
        XCTAssertEqual(RemoteMessage.Kind.desktopNativeTouch.rawValue, 98)
        XCTAssertEqual(RemoteMessage.Kind.desktopNativeTouchResult.rawValue, 99)
        XCTAssertEqual(RemoteMessage.Kind.desktopTouches.rawValue, 100)
        XCTAssertEqual(RemoteFeature.desktopNativeTouch, "desktop-native-touch")
    }

    func test_password_never_shows_up_in_descriptions() {
        let request = RemoteNativeTouchRequest(requestID: UUID(), password: "s3cret")
        XCTAssertFalse("\(request) \(String(reflecting: request))".contains("s3cret"))
    }

    func test_screen_sharing_message_layout() {
        let message = [UInt8](RemoteScreenSharingTouch.message([.init(id: 0, x: 0x1234, y: 0xFFFF)], display: 1))
        XCTAssertEqual(message.count, 78)
        XCTAssertEqual(Array(message[0..<6]), [0x26, 0, 0x4A, 0, 1, 0])
        XCTAssertEqual(Array(message[14..<20]), [1, 0, 0, 0, 58, 0])
        XCTAssertEqual(Array(message[20..<28]), [9, 1, 5, 0xC0, 0x34, 0x12, 0xFF, 0xFF])
    }

    // MARK: - 节奏

    func test_release_waits_until_the_press_was_long_enough() {
        var playback = RemoteTouchPlayback()
        let down = RemoteTouchContact(id: 0, x: 1, y: 1), up = RemoteTouchContact(id: 0, x: 1, y: 1, down: false)
        playback.receive(RemoteTouchFrame(contacts: [down]), at: 0)
        playback.receive(RemoteTouchFrame(contacts: [up]), at: 0)
        XCTAssertEqual(playback.next(at: 0), [down])
        XCTAssertNil(playback.next(at: 0.01), "网络把按下抬起挤到一起了：先别抬")
        XCTAssertTrue(playback.isActive)
        XCTAssertEqual(playback.next(at: 0.05), [up])
        XCTAssertFalse(playback.isActive)
    }

    func test_held_finger_repeats_and_lifts_when_the_phone_goes_silent() {
        var playback = RemoteTouchPlayback()
        let down = RemoteTouchContact(id: 2, x: 5, y: 6)
        playback.receive(RemoteTouchFrame(contacts: [down]), at: 0)
        XCTAssertEqual(playback.next(at: 0), [down])
        XCTAssertNil(playback.next(at: 0.001))
        XCTAssertEqual(playback.next(at: 0.017), [down], "按着时一直重发")
        XCTAssertEqual(playback.next(at: 2.1), [RemoteTouchContact(id: 2, x: 5, y: 6, down: false)], "断网了不能一直按着")
        XCTAssertFalse(playback.isActive)
    }

    func test_finger_missing_from_a_later_frame_is_lifted_and_stray_releases_are_dropped() {
        var playback = RemoteTouchPlayback()
        let a = RemoteTouchContact(id: 0, x: 1, y: 1), b = RemoteTouchContact(id: 1, x: 2, y: 2)
        playback.receive(RemoteTouchFrame(contacts: [a, b]), at: 0)
        XCTAssertEqual(playback.next(at: 0), [a, b])
        playback.receive(RemoteTouchFrame(contacts: [b]), at: 0.1)
        XCTAssertEqual(playback.next(at: 0.1), [RemoteTouchContact(id: 0, x: 1, y: 1, down: false), b])
        playback.releaseAll()
        XCTAssertEqual(playback.next(at: 0.1), [RemoteTouchContact(id: 1, x: 2, y: 2, down: false)])
        playback.receive(RemoteTouchFrame(contacts: [RemoteTouchContact(id: 3, x: 0, y: 0, down: false)]), at: 0.2)
        XCTAssertNil(playback.next(at: 0.2))
        XCTAssertFalse(playback.isActive)
    }

    // MARK: - 登录

    private static func bytes(_ hex: String) -> [UInt8] {
        let digits = Array(hex)
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! }
    }

    /// 期望值由 Python 的 `pow` 算出。
    private static let prime = bytes("a85c2cce39263059f28c105d1fb17c2390c192cfd3ac94af0f21ddb66cad4a268d116ece1738f7d93d9c172411e20b8f6b0d549b6f03675a1600a35a099950d836f675cc81e74ef5e8e25d940ed904759531985d5d9dc9f81818e811892f902bd23f0824128b2f330c5c7fd0a6a3a4506513270e269e0d37f2a74de452e6b439")

    func test_modular_power_matches_known_value() throws {
        let base = Self.bytes("000000185f557203301850c5a38fd547923a736994e3bf911a61dbe22e44158bae97ba94d0eda82f8f6d05584ef8aa38922766581e27a1c08a6a63ec24ede6a46b4cb2424a23d5962217beaddbc496cb8e81973e0becd7b03898d190f9ebdacc0cb1e29c658cda1495e60af593bd04cf0fd630f1f29d0da9953f48f1a09f76b5")
        let exponent = Self.bytes("7f15052434b9b5df9e7769b10f4205b4907a70c31012f037b64ce4228c38fb29")
        let expected = Self.bytes("20eb93e94309277bd81711e2fd6ec5f9af5699e0e4b010b4293e3265e5902734eca2b1fe7fec9bc5e39420152124f0c9a809ead8fdfbaeab292f9cdeee2e2e4c96a5ce5eb59f4cdcab16df52279bc5511122a8e8d246eaa2ab4b21a0b86fc98369d3ffcb27e5ce574eb33373777ef09dbafa04319786f3ae17c396150155eac7")
        XCTAssertEqual(try XCTUnwrap(RemoteModularPower(modulus: Self.prime)).power(base, exponent), expected)
        XCTAssertEqual(try XCTUnwrap(RemoteModularPower(modulus: [0, 97])).power([5], [96]), [0, 1], "费马小定理")
        XCTAssertNil(RemoteModularPower(modulus: [4]))
    }

    private func open(_ server: FakeScreenSharing, password: String?, onClosed: @escaping @Sendable () -> Void = {}) async throws
        -> RemoteNativeTouchOpening {
        await RemoteScreenSharingTouch.open(user: "tester", password: password, port: try await server.start(), warmUp: .zero,
                                            onClosed: onClosed)
    }

    func test_login_and_touch_reach_a_screen_sharing_server() async throws {
        let server = FakeScreenSharing(prime: Self.prime, user: "tester", password: "right")
        defer { server.stop() }
        let closed = expectation(description: "断了要告诉外面")
        guard case .opened(let sink) = try await open(server, password: "right", onClosed: { closed.fulfill() }) else {
            return XCTFail("应当登录成功")
        }
        sink.send(RemoteTouchFrame(contacts: [.init(id: 0, x: 0x1234, y: 7)]), display: 3)
        sink.send(RemoteTouchFrame(contacts: [.init(id: 0, x: 0x1234, y: 7, down: false)]), display: 3)
        let arrived = await waitUntil { server.touches.last?[23] == 0 && server.touches.count >= 2 }
        XCTAssertTrue(arrived, "按下和抬起都要到")
        XCTAssertEqual(server.controlRequest, [0x0A, 0, 0, 1], "先要控制权")
        XCTAssertEqual(server.touches.first.map { Array($0[14..<18]) }, [3, 0, 0, 0])
        XCTAssertEqual(server.touches.first?[23], 0xC0)
        server.stop()
        await fulfillment(of: [closed], timeout: 5)
    }

    func test_login_failures_are_told_apart() async throws {
        let server = FakeScreenSharing(prime: Self.prime, user: "tester", password: "right")
        defer { server.stop() }
        func outcome(_ opening: RemoteNativeTouchOpening) -> RemoteNativeTouchResult.Outcome {
            if case .failed(let outcome) = opening { outcome } else { .ready }
        }
        let asked = outcome(try await open(server, password: nil)), wrong = outcome(try await open(server, password: "wrong"))
        XCTAssertEqual(asked, .needsPassword)
        XCTAssertEqual(wrong, .rejected)
        server.takesTouches = false
        let old = outcome(try await open(server, password: "right"))
        XCTAssertEqual(old, .unsupported)
        let port = try await server.start()
        server.stop()
        let off = await waitUntil {
            outcome(await RemoteScreenSharingTouch.open(user: "tester", password: nil, port: port, warmUp: .zero, onClosed: {})) == .sharingOff
        }
        XCTAssertTrue(off, "没人听这个端口就是没开屏幕共享")
    }

    // MARK: - 整条路

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func makeRig(_ mac: FakeDesktopMac, features: [String] = RemoteConstants.localFeatures) async throws
        -> (server: RemoteHostServer, client: RemoteMacClient, session: RemoteDesktopSession) {
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: mac.environment())
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: identity)
        await client.connect()
        let session = RemoteDesktopSession(client: client, maxWidth: 1206, maxHeight: 2622)
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        return (server, client, session)
    }

    func test_touches_travel_from_the_session_to_the_mac_and_survive_a_reopen_without_asking_again() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = false
        let rig = try await makeRig(mac)
        defer {
            rig.client.disconnect()
            rig.server.stop()
        }
        let frame = RemoteTouchFrame(contacts: [.init(id: 0, x: 9, y: 9)])
        rig.session.sendTouches(frame)
        XCTAssertFalse(rig.session.usesNativeTouch, "还没打开")
        let first = await rig.session.openNativeTouch(password: nil)
        XCTAssertEqual(first, .needsPassword)
        let wrong = await rig.session.openNativeTouch(password: "nope")
        XCTAssertEqual(wrong, .rejected)
        let right = await rig.session.openNativeTouch(password: FakeDesktopMac.loginPassword)
        XCTAssertEqual(right, .ready)
        XCTAssertTrue(rig.session.usesNativeTouch)
        let sink = try XCTUnwrap(mac.touchSinks.first)
        rig.session.sendTouches(frame)
        let arrived = await waitUntil { sink.state.withLock { $0.frames == [frame] && $0.displays == [7] } }
        XCTAssertTrue(arrived)

        rig.session.stop()
        let released = await waitUntil { sink.state.withLock { $0.releases > 0 } }
        XCTAssertTrue(released, "流停了，按着的手指要抬起来")
        await rig.session.start()
        XCTAssertFalse(rig.session.usesNativeTouch, "新的流要重新请求")
        let again = await rig.session.openNativeTouch(password: nil)
        XCTAssertEqual(again, .ready, "刚断开又接上，不再要密码")
        XCTAssertEqual(mac.touchSinks.count, 1)

        sink.onClosed()
        let lost = await waitUntil { !rig.session.nativeTouchReady }
        XCTAssertTrue(lost, "Mac 那边断了，手机要退回原来的方式")
    }

    func test_locked_or_curtained_mac_goes_back_to_mouse_emulation() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = false
        let rig = try await makeRig(mac)
        defer {
            rig.client.disconnect()
            rig.server.stop()
        }
        let ready = await rig.session.openNativeTouch(password: FakeDesktopMac.loginPassword)
        XCTAssertEqual(ready, .ready)
        XCTAssertTrue(rig.session.usesNativeTouch)
        rig.session.setCurtain(true)
        let curtained = await waitUntil { rig.session.screen.curtained }
        XCTAssertTrue(curtained)
        XCTAssertFalse(rig.session.usesNativeTouch)
        rig.session.setCurtain(false)
        let back = await waitUntil { rig.session.usesNativeTouch }
        XCTAssertTrue(back)
    }

    /// 没接显示器的 Mac 开着帘幕也照常收触摸；中途接上显示器、盖上黑窗口，手机要马上知道。
    func test_curtain_without_a_physical_screen_keeps_native_touch() async throws {
        let mac = FakeDesktopMac()
        mac.screen.locked = false
        mac.screen.hasPhysicalScreen = false
        let rig = try await makeRig(mac)
        defer {
            rig.client.disconnect()
            rig.server.stop()
        }
        rig.session.setCurtain(true)
        let curtained = await waitUntil { rig.session.screen.curtained }
        XCTAssertTrue(curtained)
        let ready = await rig.session.openNativeTouch(password: FakeDesktopMac.loginPassword)
        XCTAssertEqual(ready, .ready)
        XCTAssertTrue(rig.session.usesNativeTouch)
        let frame = RemoteTouchFrame(contacts: [.init(id: 0, x: 9, y: 9)])
        rig.session.sendTouches(frame)
        let sink = try XCTUnwrap(mac.touchSinks.first)
        let arrived = await waitUntil { sink.state.withLock { $0.frames == [frame] } }
        XCTAssertTrue(arrived)

        mac.screen.hasPhysicalScreen = true
        let covered = await waitUntil { !rig.session.usesNativeTouch }
        XCTAssertTrue(covered)
    }

    /// 老 Mac 不报盖没盖着，开着帘幕时它一律不收触摸。
    func test_curtain_on_an_older_mac_still_blocks_touch() {
        var state = RemoteDesktopScreenState(locked: false, curtained: true, unlockAvailable: true)
        XCTAssertTrue(state.curtainBlocksTouch)
        state.curtainCovers = false
        XCTAssertFalse(state.curtainBlocksTouch)
        state.curtainCovers = true
        XCTAssertTrue(state.curtainBlocksTouch)
        state.curtained = false
        XCTAssertFalse(state.curtainBlocksTouch)
    }

    func test_view_only_and_sharing_off_are_refused() async throws {
        let mac = FakeDesktopMac()
        mac.screenSharing = false
        let rig = try await makeRig(mac)
        let off = await rig.session.openNativeTouch(password: nil)
        XCTAssertEqual(off, .sharingOff)
        rig.client.disconnect()
        rig.server.stop()

        let watched = FakeDesktopMac()
        watched.canControl = false
        let second = try await makeRig(watched)
        let refused = await second.session.openNativeTouch(password: FakeDesktopMac.loginPassword)
        XCTAssertEqual(refused, .notAllowed)
        second.client.disconnect()
        second.server.stop()
    }

    func test_repeated_wrong_passwords_are_cut_off_and_idle_channel_closes() async {
        let host = RemoteNativeTouchHost(), peer = UUID()
        var attempts = 0
        for _ in 0..<(RemoteNativeTouchHost.maxFailures + 3) {
            _ = await host.open(peer: peer, password: "x") { _, _ in
                attempts += 1
                return .failed(.rejected)
            }
        }
        XCTAssertEqual(attempts, RemoteNativeTouchHost.maxFailures)
        let other = UUID(), sink = FakeTouchSink(onClosed: {})
        let opened = await host.open(peer: other, password: "x") { _, _ in .opened(sink) }
        XCTAssertEqual(opened, .ready)
        host.idle(peer: other, linger: .milliseconds(30))
        let closed = await waitUntil { sink.state.withLock { $0.closed } }
        XCTAssertTrue(closed, "一直没人用就断开")
        XCTAssertNil(host.sink(for: other))
    }
}

/// 只会登录和收消息的假「屏幕共享」。
private nonisolated final class FakeScreenSharing: @unchecked Sendable {
    private struct State {
        var touches: [[UInt8]] = []
        var control: [UInt8] = []
        var takesTouches = true
        var connections: [NWConnection] = []
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let prime: [UInt8], user: String, password: String
    private let queue = DispatchQueue(label: "test.screen-sharing")
    private var listener: NWListener?

    init(prime: [UInt8], user: String, password: String) {
        self.prime = prime
        self.user = user
        self.password = password
    }

    var touches: [[UInt8]] { state.withLock { $0.touches } }
    var controlRequest: [UInt8] { state.withLock { $0.control } }
    var takesTouches: Bool {
        get { state.withLock { $0.takesTouches } }
        set { state.withLock { $0.takesTouches = newValue } }
    }

    func start() async throws -> NWEndpoint.Port {
        if let port = listener?.port { return port }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            state.withLock { $0.connections.append(connection) }
            connection.start(queue: queue)
            Task { try? await self.serve(connection) }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { continuation.resume() } }
            listener.start(queue: queue)
        }
        return try XCTUnwrap(listener.port)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for connection in state.withLock({ $0.connections }) { connection.cancel() }
    }

    private func serve(_ connection: NWConnection) async throws {
        func write(_ bytes: [UInt8]) { connection.send(content: Data(bytes), completion: .idempotent) }
        func read(_ count: Int) async throws -> [UInt8] {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                    if let data, data.count == count { continuation.resume(returning: [UInt8](data)) } else {
                        continuation.resume(throwing: error ?? URLError(.networkConnectionLost))
                    }
                }
            }
        }
        write(Array("RFB 003.889\n".utf8))
        _ = try await read(12)
        write([4, 30, 33, 36, 35])
        guard try await read(1) == [30] else { return }
        let power = RemoteModularPower(modulus: prime)!
        let secret = [UInt8](repeating: 0x5A, count: 32), generator: [UInt8] = [0, 2]
        write(generator + [0, UInt8(prime.count)] + prime + power.power(generator, secret))
        let sealed = try await read(128), peer = try await read(prime.count)
        let key = Array(Insecure.MD5.hash(data: power.power(peer, secret)))
        var block = [UInt8](repeating: 0, count: 128), moved = 0
        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key, 16, nil,
                sealed, 128, &block, 128, &moved)
        func text(_ slice: ArraySlice<UInt8>) -> String { String(decoding: slice.prefix { $0 != 0 }, as: UTF8.self) }
        guard text(block[0..<64]) == user, text(block[64..<128]) == password else { return write([0, 0, 0, 1]) }
        write([0, 0, 0, 0])
        _ = try await read(1)
        var name = [UInt8](repeating: 0, count: 40)
        if takesTouches { name[6 + 0x26 / 8] = 1 << (7 - 0x26 % 8) }
        write([UInt8](repeating: 0, count: 20) + [0, 0, 0, UInt8(name.count)] + name)
        let control = try await read(4)
        state.withLock { $0.control = control }
        while true {
            let message = try await read(78)
            state.withLock { $0.touches.append(message) }
        }
    }
}
