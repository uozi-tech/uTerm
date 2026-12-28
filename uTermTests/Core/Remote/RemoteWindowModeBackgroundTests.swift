import Network
import XCTest
@testable import uTerm

/// 窗口模式：窗口在后面、在别的桌面上时照样能看能用，大小总能调成手机要的（2026-12-28 user 反馈）。
@MainActor
final class RemoteWindowModeBackgroundTests: XCTestCase {
    private let original = CGRect(x: 0, y: 30, width: 2560, height: 1410)
    private let fit = CGSize(width: 1426, height: 1003)

    private final class Log { var lines: [String] = [] }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func makeMac(hasStage: Bool = false) -> FakeDesktopMac {
        let mac = FakeDesktopMac()
        mac.hasStage = hasStage
        mac.windows = [(id: 42, app: "ChatGPT", title: "ChatGPT", bounds: original),
                       (id: 43, app: "Xcode", title: "A", bounds: CGRect(x: 10, y: 40, width: 1200, height: 800))]
        return mac
    }

    func test_window_on_another_desktop_is_fitted_once_it_comes_within_reach() async throws {
        let mac = makeMac(hasStage: true)
        let (server, client, _) = try await makeRig(mac)
        defer { server.stop() }
        mac.windowsOutOfReach = [42]
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: fit)
        XCTAssertEqual(session.state, .streaming, "够不着也先出画面")
        XCTAssertEqual(mac.windows[0].bounds, original)

        mac.windowsOutOfReach = []
        let fitted = await waitUntil(4) { mac.windows[0].bounds.size == self.fit }
        XCTAssertTrue(fitted, "没锁屏也要接着等，够得着了马上调：\(mac.windows[0].bounds)")
        let told = await waitUntil { session.info?.displayWidth == 1426 }
        XCTAssertTrue(told, "手机上的排版跟着换：\(String(describing: session.info))")
        session.stop()
        let back = await waitUntil { mac.windows[0].bounds == self.original }
        XCTAssertTrue(back, "看完放回最初的位置")
    }

    func test_size_changed_behind_our_back_is_corrected_but_not_forever() async throws {
        let mac = makeMac()
        let (server, client, _) = try await makeRig(mac)
        defer { server.stop() }
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: fit)
        XCTAssertEqual(mac.windows[0].bounds.size, fit)
        mac.windows[0].bounds = original
        let fixed = await waitUntil(4) { mac.windows[0].bounds.size == self.fit }
        XCTAssertTrue(fixed, "刚调好就被改走：补一次")
        // 之后是 Mac 前的人自己改的：不和他抢。
        try await Task.sleep(for: RemoteHostConnection.windowFitKeepInterval * 1.5)
        mac.windows[0].bounds.size = CGSize(width: 900, height: 700)
        try await Task.sleep(for: RemoteHostConnection.windowFitKeepInterval * 1.5)
        XCTAssertEqual(mac.windows[0].bounds.size, CGSize(width: 900, height: 700))
    }

    func test_app_minimum_size_is_not_retried() async throws {
        let mac = makeMac()
        mac.minimumWindowSize = CGSize(width: 1500, height: 1100)
        let (server, client, _) = try await makeRig(mac)
        defer { server.stop() }
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: fit)
        try await Task.sleep(for: RemoteHostConnection.windowFitKeepInterval * 1.5)
        XCTAssertEqual(mac.fittedWindows.count, 1, "调到了 App 的最小尺寸，再调也一样")
    }

    func test_reopening_while_the_restore_is_running_ends_at_the_new_size() async throws {
        let mac = makeMac()
        mac.restoreDelay = .milliseconds(500)
        let (server, client, _) = try await makeRig(mac)
        defer { server.stop() }
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: fit)
        session.stop()
        // 宽限期过了、放回正做到一半时又点开。
        try await Task.sleep(for: RemoteHostConnection.windowRestoreGrace + .milliseconds(150))
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(mac.windows[0].bounds.size, fit, "放回排在前面，调大小排在后面：开流时就是要的大小")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(mac.windows[0].bounds.size, fit)
    }

    func test_old_connection_closing_late_does_not_undo_the_new_one() async throws {
        let mac = makeMac()
        let (server, client, identity) = try await makeRig(mac)
        defer { server.stop() }
        let old = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006)
        await old.switchWindow(to: 42, fit: fit)
        let again = RemoteMacClient(macName: "测试 Mac", endpoint: try XCTUnwrap(client.endpoint), identity: identity)
        await again.connect()
        let session = RemoteDesktopSession(client: again, maxWidth: 2852, maxHeight: 2006)
        defer { session.stop(); again.disconnect() }
        await session.switchWindow(to: 42, fit: fit)
        XCTAssertEqual(session.state, .streaming)
        client.disconnect()
        try await Task.sleep(for: RemoteHostConnection.windowRestoreGrace + .milliseconds(400))
        XCTAssertEqual(mac.windows[0].bounds.size, fit, "旧连接收尾时窗口还有人看着")
        XCTAssertTrue(mac.restoredWindows.isEmpty)
        session.stop()
        let back = await waitUntil { mac.windows[0].bounds == self.original }
        XCTAssertTrue(back, "位置交给了新连接，看完照样放回：\(mac.windows[0].bounds)")
    }

    func test_window_goes_to_the_stage_only_for_a_single_fitted_window() async throws {
        let mac = makeMac(hasStage: true)
        let (server, client, _) = try await makeRig(mac)
        defer { server.stop() }
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006, autoRestoreAudio: false)
        let other = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006, autoRestoreAudio: false)
        defer { session.stop(); other.stop() }
        await session.switchWindow(to: 42, fit: fit)
        XCTAssertEqual(mac.stagedWindows, [42])
        XCTAssertTrue(mac.raisedWindows.isEmpty, "不抢前台")
        // 换一扇：前一扇的流已经停了，照样搬。
        await session.switchWindow(to: 43, fit: fit)
        XCTAssertEqual(mac.stagedWindows, [42, 43])
        // 同时再看一扇：留在原处，免得在同一块屏上互相盖住。
        await other.switchWindow(to: 42, fit: CGSize(width: 1000, height: 700))
        XCTAssertEqual(other.state, .streaming)
        XCTAssertEqual(mac.stagedWindows, [42, 43])
    }

    func test_without_independent_input_or_a_size_the_window_stays_put() async throws {
        let mac = makeMac(hasStage: true)
        let (server, client, _) = try await makeRig(mac)
        defer { server.stop() }
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006)
        defer { session.stop() }
        await session.switchWindow(to: 42)
        await session.switchWindow(to: 43, fit: fit, independentInput: false)
        XCTAssertEqual(session.state, .streaming)
        XCTAssertTrue(mac.stagedWindows.isEmpty)
    }

    func test_locked_mac_fits_in_place_then_moves_to_the_stage_after_unlock() async throws {
        let mac = makeMac(hasStage: true)
        let (server, client, _) = try await makeRig(mac)
        defer { server.stop() }
        mac.screenLocked = true
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2006)
        defer { session.stop() }
        await session.switchWindow(to: 42, fit: fit)
        XCTAssertTrue(mac.stagedWindows.isEmpty)
        mac.screenLocked = false
        let staged = await waitUntil(4) { mac.stagedWindows == [42] }
        XCTAssertTrue(staged, "解锁后补搬")
    }

    func test_moves_of_one_window_run_in_order_and_others_do_not_wait() async {
        let queue = RemoteWindowMoveQueue()
        let log = Log()
        let slow = Task { await queue.run(1) { try? await Task.sleep(for: .milliseconds(200)); log.lines.append("放回") } }
        try? await Task.sleep(for: .milliseconds(20))
        let next = Task { await queue.run(1) { log.lines.append("调大小") } }
        let other = Task { await queue.run(2) { log.lines.append("另一扇") } }
        await slow.value
        await next.value
        await other.value
        XCTAssertEqual(log.lines, ["另一扇", "放回", "调大小"])
    }

    private func makeRig(_ mac: FakeDesktopMac)
        async throws -> (RemoteHostServer, RemoteMacClient, RemoteIdentityStore) {
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: mac.environment())
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready, "服务端没起来：\(server.status)")
        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: phoneIdentity)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        return (server, client, phoneIdentity)
    }
}
