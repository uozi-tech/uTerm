import AppKit
import CoreGraphics
import SwiftUI
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 「允许并观看」：授权面板上点它 = 允许 + 在本机开那台 Mac 的屏幕窗口旁观。旁观只看画面（本机键鼠、粘贴、剪贴板、
/// 帘幕、解锁都不发），点「接管」后才是普通的远程桌面；授权结束时还在旁观的窗口关掉，接管过的不动。
/// 别的设备正看着那台 Mac 时旁观先不开，人点「仍要旁观」才挤掉它。
///
/// 回环：真的 `RemoteHostServer` / `RemoteHostConnection` / 加密链路 / `RemoteMacClient` / `RemoteDesktopSession`，
/// 采集与注入是夹具（`FakeDesktopMac`）。窗口开关换成 `RemoteDesktopWatchRouter` 的闭包，不开真窗口。
@MainActor
final class RemoteDesktopWatchTests: XCTestCase {

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private struct Rig {
        let server: RemoteHostServer
        let mac: FakeDesktopMac
        let client: RemoteMacClient
        let endpoint: NWEndpoint
        let identity: RemoteIdentityStore
    }

    private func makeRig() async throws -> Rig {
        let mac = FakeDesktopMac()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "远程 Mac", localID: UUID(), advertises: false,
                                      localFeatures: RemoteConstants.localFeatures, desktopEnvironment: mac.environment())
        server.start()
        addTeardownBlock { @MainActor in server.stop() }
        let ready = await waitUntil { server.port != nil }
        XCTAssertTrue(ready)
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "工作室 MacBook",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date(),
                                    platform: RemoteDevicePlatform.mac.rawValue))
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: try XCTUnwrap(server.port)))
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        let client = RemoteMacClient(macName: "远程 Mac", endpoint: endpoint, identity: identity)
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        return Rig(server: server, mac: mac, client: client, endpoint: endpoint, identity: identity)
    }

    private func watchingSession(_ client: RemoteMacClient) -> RemoteDesktopSession {
        let session = RemoteDesktopSession(client: client, maxWidth: 1920, maxHeight: 1080, cursorImages: true)
        session.setWatchOnly(true)
        return session
    }

    // MARK: - 协议

    func test_watch_fields_round_trip_and_old_payloads_decode_as_not_watching() throws {
        let request = RemoteDesktopStartRequest(requestID: UUID(), maxWidth: 1920, maxHeight: 1080, codec: .hevc,
                                                watchOnly: true, displaceViewer: true)
        let decoded = try RemoteJSON.decode(RemoteDesktopStartRequest.self, from: RemoteJSON.encode(request))
        XCTAssertEqual(decoded, request)
        XCTAssertEqual(decoded.watchOnly, true)
        XCTAssertEqual(decoded.displaceViewer, true)

        let info = RemoteDesktopInfo(requestID: UUID(), failure: .occupied, message: "iPhone 正在看",
                                     occupiedBy: "iPhone")
        XCTAssertEqual(try RemoteJSON.decode(RemoteDesktopInfo.self, from: RemoteJSON.encode(info)), info)

        // 老主控端的请求、老 Mac 的回复不带这些键：照旧解得开，当作不是旁观。
        let old = #"{"requestID":"\#(UUID().uuidString)","maxWidth":1920,"maxHeight":1080,"codec":"hevc"}"#
        let oldRequest = try RemoteJSON.decode(RemoteDesktopStartRequest.self, from: Data(old.utf8))
        XCTAssertNil(oldRequest.watchOnly)
        XCTAssertNil(oldRequest.displaceViewer)
        let oldInfo = #"{"requestID":"\#(UUID().uuidString)","displayID":7,"displayWidth":1512,"displayHeight":982,"#
            + #""streamWidth":1920,"streamHeight":1246,"codec":"hevc","canControl":true}"#
        let decodedInfo = try RemoteJSON.decode(RemoteDesktopInfo.self, from: Data(oldInfo.utf8))
        XCTAssertNil(decodedInfo.watchOnly)
        XCTAssertNil(decodedInfo.occupiedBy)
    }

    /// 远控进程报给 App 的状态多了可选的 `isWatching`：新的往返不丢，老的远控进程不报时当作不是旁观。
    func test_agent_state_carries_watching_and_old_state_decodes_as_not_watching() throws {
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "远程 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: FakeDesktopMac().environment())
        var state = RemoteHostAgentState()
        state.desktopViewer = .init(connection: UUID(), channel: 3, deviceName: "工作室 MacBook", canControl: false,
                                    isControlling: false, hasAudio: false, isWatching: true)
        let data = try JSONEncoder().encode(state)
        server.applyAgentState(try JSONDecoder().decode(RemoteHostAgentState.self, from: data))
        XCTAssertEqual(server.desktopViewer?.isWatching, true)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var viewer = try XCTUnwrap(object["desktopViewer"] as? [String: Any])
        viewer.removeValue(forKey: "isWatching")
        object["desktopViewer"] = viewer
        let old = try JSONSerialization.data(withJSONObject: object)
        server.applyAgentState(try JSONDecoder().decode(RemoteHostAgentState.self, from: old))
        XCTAssertEqual(server.desktopViewer?.isWatching, false)
    }

    // MARK: - 旁观不发输入，接管后照常

    func test_watching_canvas_sends_nothing_until_take_over() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        let session = watchingSession(rig.client)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        let info = try XCTUnwrap(session.info)
        XCTAssertEqual(info.watchOnly, true, "Mac 按旁观开了这条流")
        XCTAssertFalse(info.canControl, "Mac 那边不建注入器")
        XCTAssertNil(info.controlNote, "旁观不是缺授权，不提示去授权")
        XCTAssertFalse(session.canControl)
        XCTAssertNil(session.controlCaption)
        XCTAssertEqual(session.statusText(controlling: nil), String(localized: "旁观中", comment: "远程桌面：只看画面，本机键鼠不发过去"))
        let viewer = try XCTUnwrap(rig.server.desktopViewer)
        XCTAssertTrue(viewer.isWatching)
        XCTAssertFalse(viewer.canControl)
        XCTAssertEqual(RemoteDesktopIndicator.title(viewer),
                       String(localized: "\(viewer.deviceName) 正在观看这台 Mac"), "被控端菜单栏提示写「正在观看」")
        XCTAssertTrue(rig.mac.independentInputs.isEmpty, "没建注入器")

        let canvas = RemoteDesktopCanvasNSView(session: session)
        defer { canvas.teardown() }
        let size = CGSize(width: info.displayWidth / 2, height: info.displayHeight / 2)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = canvas
        canvas.update(displaySize: CGSize(width: info.displayWidth, height: info.displayHeight))
        canvas.update(canControl: session.canControl)
        window.layoutIfNeeded()
        XCTAssertFalse(canvas.cursorLayer.isHidden, "配对 Mac 旁观时显示远端箭头光标")
        XCTAssertTrue(window.makeFirstResponder(canvas))

        let point = CGPoint(x: size.width / 4, y: size.height * 3 / 4)
        func mouse(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        func key(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: "v",
                             charactersIgnoringModifiers: "v", isARepeat: false, keyCode: code)!
        }
        let scroll = try XCTUnwrap(NSEvent(cgEvent: try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 12, wheel2: 0, wheel3: 0))))

        canvas.mouseMoved(with: mouse(.mouseMoved))
        canvas.mouseDown(with: mouse(.leftMouseDown))
        canvas.mouseUp(with: mouse(.leftMouseUp))
        canvas.rightMouseDown(with: mouse(.rightMouseDown))
        canvas.rightMouseUp(with: mouse(.rightMouseUp))
        canvas.scrollWheel(with: scroll)
        canvas.keyDown(with: key(.keyDown, 0x00, []))
        canvas.keyUp(with: key(.keyUp, 0x00, []))
        canvas.flagsChanged(with: key(.flagsChanged, 0x37, [.command]))
        XCTAssertFalse(canvas.performKeyEquivalent(with: key(.keyDown, 0x09, [.command])),
                       "⌘V 不拦下来粘贴过去，留给本机")
        session.send(.move(x: 0.5, y: 0.5))
        session.paste(.text("不该过去"))
        XCTAssertFalse(session.canPaste)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(rig.mac.injector.all.isEmpty, "\(rig.mac.injector.all)")
        XCTAssertTrue(rig.mac.injector.allPastes.isEmpty)
        XCTAssertFalse(rig.server.desktopViewer?.isControlling ?? true, "Mac 上仍写「正在观看」")
        XCTAssertNil(session.cursorImage, "旁观不要光标形状：本机指针就是普通箭头")

        // 接管：按可控制重开一次（Mac 那边的旁观流没有注入器），之后与普通远程桌面一样。
        await session.takeOver()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertFalse(session.watchOnly)
        XCTAssertTrue(session.canControl)
        XCTAssertNil(session.info?.watchOnly)
        XCTAssertEqual(rig.mac.sources.count, 2, "接管的代价：重开一次这一路画面")
        let taken = await waitUntil { rig.server.desktopViewer?.isWatching == false }
        XCTAssertTrue(taken)
        XCTAssertEqual(rig.server.desktopViewer?.canControl, true)
        canvas.update(canControl: session.canControl)
        canvas.mouseDown(with: mouse(.leftMouseDown))
        canvas.mouseUp(with: mouse(.leftMouseUp))
        let clicked = await waitUntil { rig.mac.injector.all.count == 2 }
        XCTAssertTrue(clicked, "\(rig.mac.injector.all)")
        let presses = rig.mac.injector.all.compactMap { input -> Bool? in
            if case .button(.left, let down, 1, _, _, _) = input { return down }
            return nil
        }
        XCTAssertEqual(presses, [true, false], "\(rig.mac.injector.all)")
        let controlling = await waitUntil { rig.server.desktopViewer?.isControlling == true }
        XCTAssertTrue(controlling)
        XCTAssertEqual(RemoteDesktopIndicator.title(try XCTUnwrap(rig.server.desktopViewer)),
                       String(localized: "\(viewer.deviceName) 正在控制这台 Mac"))
    }

    /// 旁观时 Mac 锁着屏、屏上有验证框：不给解锁、不给开帘幕，界面提示先「接管」。对照普通的远程桌面是给的。
    func test_watching_gets_no_unlock_curtain_or_clipboard() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        XCTAssertTrue(rig.mac.screen.isLocked)
        let session = watchingSession(rig.client)
        defer { session.stop() }
        var clipboard: [RemoteDesktopClipboard] = []
        session.onClipboard = { clipboard.append($0) }
        await session.start()
        let locked = await waitUntil { session.screen.locked }
        XCTAssertTrue(locked)
        XCTAssertFalse(session.screen.unlockAvailable, "Mac 不让旁观的这一路解锁")
        XCTAssertEqual(session.lockPrompt(macName: "远程 Mac"),
                       .caption(String(localized: "远程 Mac 已锁定。旁观时不能解锁，要解锁先点「接管」。")))
        let outcome = await session.unlock(password: "secret")
        XCTAssertEqual(outcome, .notAllowed)
        session.setCurtain(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(rig.mac.screen.curtainHistory.isEmpty)
        XCTAssertEqual(rig.mac.screen.unlockCalls, 0)
        rig.mac.clipboard.copy("Mac 上拷贝的")
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertTrue(clipboard.isEmpty, "旁观不回传剪贴板")

        await session.takeOver()
        let available = await waitUntil { session.screen.unlockAvailable }
        XCTAssertTrue(available, "接管之后照常能解锁")
        XCTAssertEqual(session.lockPrompt(macName: "远程 Mac"), .unlock)
    }

    // MARK: - 不把正在看的人挤掉

    func test_watching_asks_before_displacing_someone_already_viewing() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        // 别的设备（另一条连接）正看着这台 Mac。
        let phoneClient = RemoteMacClient(macName: "远程 Mac", endpoint: rig.endpoint, identity: rig.identity)
        await phoneClient.connect()
        defer { phoneClient.disconnect() }
        let phone = RemoteDesktopSession(client: phoneClient, maxWidth: 1206, maxHeight: 2622)
        defer { phone.stop() }
        await phone.start()
        XCTAssertEqual(phone.state, .streaming)
        let phoneName = try XCTUnwrap(rig.server.desktopViewer?.deviceName)

        let watcher = watchingSession(rig.client)
        defer { watcher.stop() }
        await watcher.start()
        guard case .failed = watcher.state else { return XCTFail("应先不开：\(watcher.state)") }
        XCTAssertEqual(watcher.occupiedBy, phoneName)
        XCTAssertEqual(rig.mac.sources.count, 1, "没开第二路采集")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(phone.state, .streaming, "正在看的设备没被挤掉")
        XCTAssertFalse(rig.server.desktopViewer?.isWatching ?? true)

        // 人选了「仍要旁观」：挤掉它。
        await watcher.watchAnyway()
        XCTAssertEqual(watcher.state, .streaming)
        XCTAssertNil(watcher.occupiedBy)
        let displaced = await waitUntil { if case .ended = phone.state { true } else { false } }
        XCTAssertTrue(displaced, "\(phone.state)")
        XCTAssertEqual(rig.server.desktopViewer?.isWatching, true)
    }

    // MARK: - 窗口开关（router）

    func test_router_opens_watching_window_and_closes_it_only_while_still_watching() {
        let router = RemoteDesktopWatchRouter()
        var opened: [RemoteDesktopWindowID] = []
        var activations = 0
        router.openWindow = { opened.append($0) }
        router.activate = { activations += 1 }

        // 授权面板上点了「允许并观看」：开窗口，窗口出现时按旁观起步。
        router.watch(macID: "mini")
        XCTAssertEqual(opened, [RemoteDesktopWindowID(macID: "mini")])
        XCTAssertEqual(activations, 1)
        var closes = 0
        let first = router.windowOpened(macID: "mini") { closes += 1 }
        XCTAssertTrue(first.watching)
        XCTAssertEqual(router.mode(of: "mini"), .watching)

        // 授权结束：还在旁观的关掉。
        router.grantEnded(macID: "mini")
        XCTAssertEqual(closes, 1)
        XCTAssertNil(router.mode(of: "mini"))
        router.windowClosed(macID: "mini", token: first.token)

        // 再来一次，这回点了「接管」：授权结束不关。
        router.watch(macID: "mini")
        let second = router.windowOpened(macID: "mini") { closes += 1 }
        XCTAssertTrue(second.watching)
        router.tookOver(macID: "mini")
        XCTAssertEqual(router.mode(of: "mini"), .controlling)
        router.grantEnded(macID: "mini")
        XCTAssertEqual(closes, 1, "接管过的是人自己的远程桌面")

        // 窗口已经开着（普通远程桌面）时点「允许并观看」：只带到前面，不改模式。
        router.watch(macID: "mini")
        XCTAssertEqual(opened.count, 3, "同一个值再开 = 带出已有的那扇")
        XCTAssertEqual(router.mode(of: "mini"), .controlling)
        router.grantEnded(macID: "mini")
        XCTAssertEqual(closes, 1)
        router.windowClosed(macID: "mini", token: second.token)
        XCTAssertNil(router.mode(of: "mini"))
        let plain = router.windowOpened(macID: "mini") {}
        XCTAssertFalse(plain.watching, "之后自己开的屏幕窗口是普通远程桌面")
    }

    func test_router_forgets_pending_watch_when_the_grant_ends_before_the_window_appears() {
        let router = RemoteDesktopWatchRouter()
        router.openWindow = { _ in }
        router.activate = {}
        router.watch(macID: "mini")
        router.grantEnded(macID: "mini")
        XCTAssertFalse(router.windowOpened(macID: "mini") {}.watching)

        // 旧窗口的令牌对不上新开的那扇：不误删。
        let other = RemoteDesktopWatchRouter()
        let old = other.windowOpened(macID: "mini") {}
        _ = other.windowOpened(macID: "mini") {}
        other.windowClosed(macID: "mini", token: old.token)
        XCTAssertEqual(other.mode(of: "mini"), .controlling)
    }

    /// 窗口模型上点「接管」：先告诉 router（之后授权结束不关窗口），再按可控制重开。
    func test_window_model_take_over_reports_to_the_router() async throws {
        let rig = try await makeRig()
        defer { rig.client.disconnect() }
        let model = RemoteDesktopWindowModel(client: rig.client, session: watchingSession(rig.client))
        defer { model.close() }
        var tookOver = 0
        model.onTakeOver = { tookOver += 1 }
        await model.start()
        XCTAssertEqual(model.session.state, .streaming)
        XCTAssertTrue(model.session.watchOnly)
        await model.takeOver()
        XCTAssertEqual(tookOver, 1)
        XCTAssertTrue(model.session.canControl)
        await model.takeOver()
        XCTAssertEqual(tookOver, 1, "已经接管了，再点不重开")
        XCTAssertEqual(rig.mac.sources.count, 2)
    }

    // MARK: - 窗口外观

    /// 2026-12-08 用户截图：App 用浅色主题时，屏幕窗口的「窗口模式」弹窗是浅底白字。窗口里的 SwiftUI 强制了深色，
    /// 弹窗跟的却是 `NSWindow.appearance`。屏幕窗口要把窗口本身固定成深色。
    func test_screen_window_pins_its_own_appearance_dark() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: 200, height: 100)
            .background { RemoteDesktopDarkWindowAppearance() })
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.appearance?.name, .darkAqua, "弹窗、菜单、悬停提示跟窗口外观走")
    }
}
