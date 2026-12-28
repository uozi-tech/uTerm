import CoreGraphics
import CryptoKit
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 手机横握看整块屏时，Mac 上落在手机屏幕圆角里的窗口挪开，结束后放回去（2026-12-25，照 Porthole 的做法）。
@MainActor
final class RemoteDesktopWindowCornerTests: XCTestCase {
    private typealias Room = RemoteDesktopWindowCornerRoom

    private let screen = CGRect(x: 0, y: 0, width: 1280, height: 900)
    /// 去掉 30 点菜单栏，程序坞自动隐藏。
    private let usable = CGRect(x: 0, y: 30, width: 1280, height: 870)
    private let cuts = RemoteDesktopCornerCuts(topLeft: 74, topRight: 74, bottomLeft: 74, bottomRight: 74)

    private func adjusted(_ frame: CGRect, usable: CGRect? = nil) -> CGRect? {
        Room.adjusted(frame, on: screen, usable: usable ?? self.usable, cuts: cuts)
    }

    // MARK: 规则

    func test_window_away_from_the_corners_is_left_alone() {
        XCTAssertNil(adjusted(CGRect(x: 200, y: 100, width: 800, height: 600)))
        XCTAssertNil(adjusted(CGRect(x: 0, y: 200, width: 500, height: 400)), "贴着左边、离两个角都远")
        XCTAssertNil(Room.adjusted(CGRect(x: 0, y: 300, width: 600, height: 600), on: screen, usable: usable,
                                   cuts: RemoteDesktopCornerCuts()), "没有圆角")
    }

    func test_window_in_one_corner_moves_without_resizing() throws {
        let corner = CGRect(x: 0, y: 400, width: 700, height: 500)
        let target = try XCTUnwrap(adjusted(corner))
        XCTAssertEqual(target.size, corner.size)
        XCTAssertGreaterThan(target.minX, 0)
        XCTAssertLessThan(target.maxY, 900)
        XCTAssertLessThan(target.minX, 30, "只让到刚好躲开")
        XCTAssertEqual(Room.insets(of: target, on: screen, cuts: cuts), .zero)
        XCTAssertNil(adjusted(target), "让开之后不再动")
    }

    func test_window_filling_the_screen_shrinks_just_enough() throws {
        let target = try XCTUnwrap(adjusted(usable))
        XCTAssertTrue(usable.contains(target))
        XCTAssertEqual(Room.insets(of: target, on: screen, cuts: cuts), .zero)
        XCTAssertGreaterThan(target.width, usable.width - 60)
        XCTAssertGreaterThan(target.height, usable.height - 40)
    }

    func test_half_screen_window_keeps_its_inner_edge() throws {
        let target = try XCTUnwrap(adjusted(CGRect(x: 0, y: 30, width: 640, height: 870)))
        XCTAssertEqual(target.maxX, 640, "右边挨着另一半，不伸过去")
        XCTAssertGreaterThan(target.minX, 0)
    }

    func test_dock_keeps_the_bottom_corners_clear() throws {
        let above = CGRect(x: 0, y: 30, width: 1280, height: 790)
        let target = try XCTUnwrap(adjusted(above, usable: above))
        XCTAssertEqual(target.maxY, above.maxY, "下面有程序坞，底边本来就够高")
    }

    func test_moving_does_not_push_a_window_past_the_dock() throws {
        let dock = CGRect(x: 0, y: 30, width: 1280, height: 790)
        let tall = CGRect(x: 0, y: 30, width: 600, height: 790)
        let target = try XCTUnwrap(adjusted(tall, usable: dock))
        XCTAssertLessThanOrEqual(target.maxY, dock.maxY)
    }

    func test_full_screen_and_offscreen_windows_are_left_alone() {
        XCTAssertNil(adjusted(screen), "全屏的挪不动")
        XCTAssertNil(adjusted(CGRect(x: -200, y: 500, width: 600, height: 500)), "人自己拖出去一截的")
        XCTAssertNil(adjusted(CGRect(x: 0, y: 700, width: 300, height: 200).union(CGRect(x: 0, y: 690, width: 1280, height: 210))),
                     "缩到太小就不动")
    }

    func test_cuts_from_the_wire_are_cleaned() throws {
        let wild = RemoteDesktopCornerCuts(topLeft: -5, topRight: .infinity, bottomLeft: 9_999, bottomRight: 60).sanitized()
        XCTAssertEqual(wild, RemoteDesktopCornerCuts(bottomLeft: RemoteDesktopCornerCuts.limit, bottomRight: 60))
        XCTAssertEqual(try RemoteJSON.decode(RemoteDesktopCornerCuts.self, from: RemoteJSON.encode(cuts)), cuts)
        XCTAssertEqual(RemoteMessage.Kind.desktopCorners.rawValue, 97)
        XCTAssertEqual(RemoteFeature.desktopWindowCorners, "desktop-window-corners")
        XCTAssertTrue(RemoteConstants.localFeatures.contains(RemoteFeature.desktopWindowCorners))
    }

    // MARK: 手机上哪几个角被切掉

    func test_only_a_picture_that_fills_the_screen_is_cut() {
        let duo = CGSize(width: 951, height: 669), corners = RemoteDesktopCornerRadii(all: 55)
        var v = RemoteDesktopViewport(contentSize: CGSize(width: 1280, height: 900), viewSize: duo, corners: corners,
                                      bleedsIntoCorners: true)
        XCTAssertEqual(v.cornerCuts, cuts, "55 点的圆角换成 Mac 的点")
        v.zoom(by: 3, anchor: CGPoint(x: 100, y: 100))
        XCTAssertEqual(v.cornerCuts, cuts, "放大不改")
        v = RemoteDesktopViewport(contentSize: CGSize(width: 1920, height: 1080), viewSize: duo, corners: corners,
                                  bleedsIntoCorners: true)
        XCTAssertTrue(v.cornerCuts.isEmpty, "真显示器有黑边，角躲开了")
        v = RemoteDesktopViewport(contentSize: CGSize(width: 1280, height: 900), viewSize: duo, corners: .square,
                                  bleedsIntoCorners: true)
        XCTAssertTrue(v.cornerCuts.isEmpty)
    }

    // MARK: 端到端

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private struct Rig {
        let server: RemoteHostServer
        let client: RemoteMacClient
        let session: RemoteDesktopSession
    }

    private func makeRig(_ mac: FakeDesktopMac, features: [String]? = nil) async throws -> Rig {
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      localFeatures: features ?? RemoteConstants.localFeatures,
                                      desktopEnvironment: mac.environment())
        server.windowCorners.restoreGrace = .milliseconds(200)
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
        let session = RemoteDesktopSession(client: client, maxWidth: 1800, maxHeight: 1200)
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        return Rig(server: server, client: client, session: session)
    }

    private func makeMac(_ bounds: CGRect) -> FakeDesktopMac {
        let mac = FakeDesktopMac()
        mac.screen.locked = false
        mac.windows = [(id: 42, app: "Safari", title: "Demo", bounds: bounds)]
        return mac
    }

    /// 贴在左下角的窗口（假显示器 1512×982）。
    private let cornered = CGRect(x: 0, y: 482, width: 800, height: 500)

    func test_window_moves_out_of_the_corner_and_back_when_viewing_ends() async throws {
        let mac = makeMac(cornered)
        mac.windows.append((id: 43, app: "Notes", title: "Middle", bounds: CGRect(x: 300, y: 200, width: 500, height: 400)))
        let rig = try await makeRig(mac)
        defer { rig.server.stop() }
        rig.session.reportCorners(cuts)
        let moved = await waitUntil { mac.windows[0].bounds != self.cornered }
        XCTAssertTrue(moved)
        XCTAssertEqual(mac.windows[0].bounds.size, cornered.size)
        XCTAssertEqual(mac.windows[1].bounds, CGRect(x: 300, y: 200, width: 500, height: 400), "没被切到的不动")
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(mac.placedWindows.count, 1, "让开一次就够，不反复挪")

        rig.session.stop()
        let back = await waitUntil { mac.windows[0].bounds == self.cornered }
        XCTAssertTrue(back, "结束后放回原处")
    }

    func test_window_the_user_moved_afterwards_stays_there() async throws {
        let mac = makeMac(cornered)
        let rig = try await makeRig(mac)
        defer { rig.server.stop() }
        rig.session.reportCorners(cuts)
        let moved = await waitUntil { mac.placedWindows.count == 1 }
        XCTAssertTrue(moved)
        let chosen = CGRect(x: 400, y: 200, width: 800, height: 500)
        mac.windows[0].bounds = chosen
        rig.session.stop()
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(mac.windows[0].bounds, chosen)
    }

    func test_a_window_being_dragged_waits_until_the_button_is_up() async throws {
        let mac = makeMac(CGRect(x: 300, y: 200, width: 800, height: 500))
        let rig = try await makeRig(mac)
        defer { rig.server.stop() }
        rig.session.reportCorners(cuts)
        try await Task.sleep(for: .milliseconds(700))
        mac.mouseDown = true
        mac.windows[0].bounds = cornered
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(mac.windows[0].bounds, cornered, "拖着的时候不抢")
        mac.mouseDown = false
        let moved = await waitUntil { mac.windows[0].bounds != self.cornered }
        XCTAssertTrue(moved)
    }

    func test_window_that_refuses_to_move_is_tried_once() async throws {
        let mac = makeMac(cornered)
        mac.fitRefused = true
        let rig = try await makeRig(mac)
        defer { rig.server.stop() }
        rig.session.reportCorners(cuts)
        let tried = await waitUntil { mac.placedWindows.count == 1 }
        XCTAssertTrue(tried)
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(mac.placedWindows.count, 1)
        XCTAssertEqual(mac.windows[0].bounds, cornered)
    }

    func test_locked_mac_puts_the_window_back_after_unlocking() async throws {
        let mac = makeMac(cornered)
        mac.fitRefusedWhileLocked = true
        let rig = try await makeRig(mac)
        defer { rig.server.stop() }
        rig.session.reportCorners(cuts)
        let moved = await waitUntil { mac.placedWindows.count == 1 }
        XCTAssertTrue(moved)
        mac.screenLocked = true
        rig.session.stop()
        let refused = await waitUntil { !mac.refusedRestores.isEmpty }
        XCTAssertTrue(refused)
        XCTAssertNotEqual(mac.windows[0].bounds, cornered)
        mac.screenLocked = false
        let back = await waitUntil(10) { mac.windows[0].bounds == self.cornered }
        XCTAssertTrue(back)
    }

    func test_view_only_device_moves_nothing() async throws {
        let mac = makeMac(cornered)
        mac.canControl = false
        let rig = try await makeRig(mac)
        defer { rig.server.stop() }
        rig.session.reportCorners(cuts)
        try await Task.sleep(for: .milliseconds(1000))
        XCTAssertTrue(mac.placedWindows.isEmpty)
    }

    /// 老 Mac 收到不认识的消息会断开整条连接：没声明就不发。
    func test_old_mac_is_not_sent_the_message() async throws {
        let mac = makeMac(cornered)
        let rig = try await makeRig(mac, features: RemoteConstants.localFeatures.filter { $0 != RemoteFeature.desktopWindowCorners })
        defer { rig.server.stop() }
        XCTAssertFalse(rig.client.supportsDesktopWindowCorners)
        rig.session.reportCorners(cuts)
        try await Task.sleep(for: .milliseconds(1000))
        XCTAssertEqual(rig.client.state, .connected)
        XCTAssertTrue(mac.placedWindows.isEmpty)
    }
}
