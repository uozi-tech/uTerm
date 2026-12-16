import CoreGraphics
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 同一条远控连接上的多路并发窗口流（Phase 1 单 Mac 多独立远程窗口）。
@MainActor
final class RemoteDesktopMultiStreamTests: XCTestCase {

    func test_window_id_distinguishes_fullscreen_and_standalone_windows() throws {
        let full = RemoteDesktopWindowID(macID: "mac-1")
        let win42 = RemoteDesktopWindowID(macID: "mac-1", windowID: 42)
        let win43 = RemoteDesktopWindowID(macID: "mac-1", windowID: 43)
        let virt = RemoteDesktopWindowID(macID: "mac-1", virtualDisplay: true)
        XCTAssertNil(full.windowID)
        XCTAssertFalse(full.virtualDisplay)
        XCTAssertTrue(virt.virtualDisplay)
        XCTAssertNotEqual(full, win42)
        XCTAssertNotEqual(win42, win43)
        XCTAssertNotEqual(full, virt)
        XCTAssertEqual(win42, RemoteDesktopWindowID(macID: "mac-1", windowID: 42))

        // 老版本持久化的 JSON 不含 virtualDisplay 字段，必须向后兼容解码为 false。
        let legacyJSON = Data(#"{"macID":"mac-1","windowID":42}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(RemoteDesktopWindowID.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy, win42)
        XCTAssertFalse(decodedLegacy.virtualDisplay)

        // 独立虚拟屏可完整往返编码解码。
        let encodedVirt = try JSONEncoder().encode(virt)
        XCTAssertEqual(try JSONDecoder().decode(RemoteDesktopWindowID.self, from: encodedVirt), virt)
    }

    func test_extended_virtual_display_target_size_matches_retina_controller() {
        let mbp14 = RemoteExtendedVirtualDisplay.targetSize(viewerPixels: (3024, 1964), pointScale: 2.0)
        XCTAssertEqual(mbp14.width, 1512)
        XCTAssertEqual(mbp14.height, 982)
        XCTAssertEqual(mbp14.pixelWidth, 3024)
        XCTAssertEqual(mbp14.pixelHeight, 1964)

        // 奇数点自动偶对齐且不低于下限。
        let odd = RemoteExtendedVirtualDisplay.targetSize(viewerPixels: (2562, 1602), pointScale: 2.0)
        XCTAssertEqual(odd.width % 2, 0)
        XCTAssertEqual(odd.height % 2, 0)
    }

    func test_virtual_display_stream_acquires_coexists_and_releases_owner() async throws {
        let mac = FakeDesktopMac()
        var env = mac.environment()
        let virtualID: CGDirectDisplayID = 9903
        var extraDisplays: [CGDirectDisplayID: RemoteDesktopDisplay] = [:]
        var acquiredOwners: [UUID] = []
        var releasedOwners: [UUID] = []
        env.acquireVirtualDisplay = { owner, pixels, scale, _ in
            acquiredOwners.append(owner)
            let sz = RemoteExtendedVirtualDisplay.targetSize(viewerPixels: pixels, pointScale: scale)
            extraDisplays[virtualID] = RemoteDesktopDisplay(
                id: virtualID,
                bounds: CGRect(x: 2560, y: 0, width: CGFloat(sz.width), height: CGFloat(sz.height)),
                pixelWidth: sz.pixelWidth,
                pixelHeight: sz.pixelHeight)
            return virtualID
        }
        env.releaseVirtualDisplay = { owner in
            releasedOwners.append(owner)
        }
        let baseDisplay = env.display
        env.display = { requested in
            if let requested, let extra = extraDisplays[requested] { return extra }
            return baseDisplay(requested)
        }

        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: env)
        server.start()
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)
        defer { server.stop() }

        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: phoneIdentity)
        defer { client.disconnect() }
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        XCTAssertTrue(client.supportsDesktopVirtualDisplay)

        let physical = RemoteDesktopSession(client: client, maxWidth: 1920, maxHeight: 1200)
        let virtual = RemoteDesktopSession(client: client, maxWidth: 3024, maxHeight: 1964,
                                           pointScale: 2.0, maxFrameRate: 120,
                                           virtualDisplay: true, autoRestoreAudio: false)
        defer { physical.stop(); virtual.stop() }

        await physical.start()
        await virtual.start()
        XCTAssertEqual(physical.state, .streaming)
        XCTAssertEqual(virtual.state, .streaming)
        XCTAssertFalse(physical.isVirtualDisplay)
        XCTAssertTrue(virtual.isVirtualDisplay)
        XCTAssertEqual(virtual.info?.displayID, virtualID)
        XCTAssertEqual(acquiredOwners.count, 1)

        // 关闭虚拟扩展屏窗口应释放对应 owner，且物理屏流保持不受影响。
        virtual.stop()
        let released = await waitUntil { releasedOwners.count == 1 }
        XCTAssertTrue(released)
        XCTAssertEqual(releasedOwners, acquiredOwners)
        XCTAssertEqual(physical.state, .streaming)
    }

    func test_opening_same_window_or_virtual_display_twice_notifies_old_session_instead_of_freezing() async throws {
        let (server, mac, client) = try await makeRig()
        defer { server.stop(); client.disconnect() }
        mac.windows = [
            (id: 42, app: "Xcode", title: "uTerm.xcodeproj", bounds: CGRect(x: 100, y: 80, width: 960, height: 640)),
        ]

        let first = RemoteDesktopSession(client: client, maxWidth: 1600, maxHeight: 1000,
                                         windowID: 42, windowIndependentInput: true, autoRestoreAudio: false)
        let second = RemoteDesktopSession(client: client, maxWidth: 1600, maxHeight: 1000,
                                          windowID: 42, windowIndependentInput: true, autoRestoreAudio: false)
        defer { first.stop(); second.stop() }

        await first.start()
        XCTAssertEqual(first.state, .streaming)

        // 另一扇窗口重复打开同一个 windowID=42：旧窗口必须收到 `.ended` 通知，不能静默停在 `.streaming` 假死。
        await second.start()
        XCTAssertEqual(second.state, .streaming)
        let oldNotified = await waitUntil {
            if case .ended = first.state { return true }
            return false
        }
        XCTAssertTrue(oldNotified, "重复打开同一窗口时，旧窗口应收到关闭通知而非静默假死")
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
