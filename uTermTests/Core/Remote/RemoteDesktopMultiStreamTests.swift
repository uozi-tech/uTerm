import CoreGraphics
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 同一条远控连接上的多路并发窗口流（Phase 1 单 Mac 多独立远程窗口）。
@MainActor
final class RemoteDesktopMultiStreamTests: XCTestCase {

    func test_window_id_distinguishes_fullscreen_and_standalone_windows() {
        let full = RemoteDesktopWindowID(macID: "mac-1")
        let win42 = RemoteDesktopWindowID(macID: "mac-1", windowID: 42)
        let win43 = RemoteDesktopWindowID(macID: "mac-1", windowID: 43)
        XCTAssertNil(full.windowID)
        XCTAssertNotEqual(full, win42)
        XCTAssertNotEqual(win42, win43)
        XCTAssertEqual(win42, RemoteDesktopWindowID(macID: "mac-1", windowID: 42))
    }

    func test_streams_two_independent_windows_concurrently_on_same_connection() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop(); client.disconnect() }
        mac.windows = [
            (id: 42, app: "Xcode", title: "uTerm.xcodeproj", bounds: CGRect(x: 100, y: 80, width: 960, height: 640)),
            (id: 43, app: "Terminal", title: "zsh — build", bounds: CGRect(x: 300, y: 120, width: 800, height: 500)),
        ]
        XCTAssertTrue(client.supportsDesktopMultiStream)
        XCTAssertNotNil(client.activeInterfaceName)

        let win1 = RemoteDesktopSession(client: client, maxWidth: 1920, maxHeight: 1280,
                                        windowID: 42, windowIndependentInput: true, autoRestoreAudio: false)
        let win2 = RemoteDesktopSession(client: client, maxWidth: 1600, maxHeight: 1000,
                                        windowID: 43, windowIndependentInput: true, autoRestoreAudio: false)
        defer { win1.stop(); win2.stop() }

        await win1.start()
        XCTAssertEqual(win1.state, .streaming)
        XCTAssertEqual(win1.info?.windowID, 42)
        XCTAssertEqual(win1.info?.windowTitle, "uTerm.xcodeproj")

        await win2.start()
        XCTAssertEqual(win2.state, .streaming)
        XCTAssertEqual(win2.info?.windowID, 43)
        XCTAssertEqual(win2.info?.windowTitle, "zsh — build")
        // 开启第二个独立窗口不能挤掉第一个窗口。
        XCTAssertEqual(win1.state, .streaming)
        XCTAssertNotNil(server.desktopViewer)

        // 关掉第一个窗口后，第二个窗口照常推流，且服务端仍保持 desktopViewer（不提前撤虚拟屏）。
        win1.stop()
        let settled = await waitUntil { win1.state == .idle }
        XCTAssertTrue(settled)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(win2.state, .streaming)
        XCTAssertNotNil(server.desktopViewer)

        // 关掉最后一个窗口后，服务端释放 desktopViewer。
        win2.stop()
        let released = await waitUntil { server.desktopViewer == nil }
        XCTAssertTrue(released)
    }

    func test_fullscreen_and_standalone_window_coexist_and_end_desktop_stops_both() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop(); client.disconnect() }
        mac.windows = [
            (id: 77, app: "Safari", title: "Apple", bounds: CGRect(x: 50, y: 50, width: 1000, height: 700)),
        ]

        let full = RemoteDesktopSession(client: client, maxWidth: 1920, maxHeight: 1200)
        let win = RemoteDesktopSession(client: client, maxWidth: 1600, maxHeight: 1000,
                                       windowID: 77, windowIndependentInput: true, autoRestoreAudio: false)
        defer { full.stop(); win.stop() }

        await full.start()
        await win.start()
        XCTAssertEqual(full.state, .streaming)
        XCTAssertEqual(win.state, .streaming)

        // Mac 侧点击「断开」应同时结束同一连接上的全部桌面流。
        server.endDesktop(reason: "已在 Mac 上断开")
        let bothEnded = await waitUntil {
            if case .ended = full.state, case .ended = win.state { return true }
            return false
        }
        XCTAssertTrue(bothEnded)
        XCTAssertNil(server.desktopViewer)
    }

    func test_second_controller_connection_evicts_all_streams_of_first_connection() async throws {
        let (server, mac, client1) = try await makeRig()
        defer { server.stop(); client1.disconnect() }
        mac.windows = [
            (id: 42, app: "Xcode", title: "A", bounds: CGRect(x: 0, y: 0, width: 900, height: 600)),
            (id: 43, app: "Terminal", title: "B", bounds: CGRect(x: 100, y: 100, width: 800, height: 500)),
        ]

        let win1 = RemoteDesktopSession(client: client1, maxWidth: 1600, maxHeight: 1000,
                                        windowID: 42, autoRestoreAudio: false)
        let win2 = RemoteDesktopSession(client: client1, maxWidth: 1600, maxHeight: 1000,
                                        windowID: 43, autoRestoreAudio: false)
        defer { win1.stop(); win2.stop() }
        await win1.start()
        await win2.start()
        XCTAssertEqual(win1.state, .streaming)
        XCTAssertEqual(win2.state, .streaming)

        // 第二台已配对设备接入并开桌面流，应把第一台设备的两路窗口全部接管结束。
        let secondID = UUID()
        let secondIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: secondID, name: "第二台 Mac",
                                    publicKey: try secondIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client2 = RemoteMacClient(
            macName: "测试 Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: secondIdentity)
        client2.localDeviceOverride = (secondID, "第二台 Mac")
        defer { client2.disconnect() }
        await client2.connect()
        XCTAssertEqual(client2.state, .connected)

        let takeOver = RemoteDesktopSession(client: client2, maxWidth: 1600, maxHeight: 1000)
        defer { takeOver.stop() }
        await takeOver.start()
        XCTAssertEqual(takeOver.state, .streaming)

        let evicted = await waitUntil {
            if case .ended = win1.state, case .ended = win2.state { return true }
            return false
        }
        XCTAssertTrue(evicted)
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

    private func makeRig() async throws -> (RemoteHostServer, FakeDesktopMac, RemoteMacClient) {
        let mac = FakeDesktopMac()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: mac.environment())
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready, "服务端没起来：\(server.status)")
        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: phoneIdentity)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        return (server, mac, client)
    }
}
